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

## The k3s datastore off the workload disk

**Why** (#5813, 2026-12-03): k3s keeps its datastore in kine/sqlite at
`/var/lib/rancher/k3s/server/db` on the box's one gp3 volume (3000 IOPS ·
125 MB/s), the same volume that holds every image, every person's home
(`local-path`) and every pod's runtime. A cold boot of ~30 user pods pinned that
volume at its cap; kine's commits slowed until k3s exited
(`Transaction commit failed`) and restarted, starting another round. The
datastore is small (≈190 MB with its WAL) but every API write is an fsync on it.

**The way chosen: its own gp3 volume.** A 20 GiB gp3 gets its own 3000 IOPS /
125 MB/s baseline, so no pod's reads can starve kine; sqlite, k3s flags and the
backups stay as they are; the cutover is a copy while k3s is stopped (running
pods keep running: `systemctl stop k3s` leaves the containerd shims up — only
the API is away for a minute or two). Not chosen:

- `--datastore-endpoint` on the existing RDS Postgres: k3s has no sqlite →
  external-datastore migration, so it means rebuilding the cluster's state from
  manifests and re-registering the node (every PV's node affinity, every Secret)
  — a far riskier step for the same isolation, and it ties the API server to the
  database the hub already leans on.
- embedded etcd (`--cluster-init`): k3s can migrate sqlite to it, but etcd is
  *more* fsync-sensitive than kine/sqlite; it only makes sense together with a
  separate volume, and then the volume alone is the fix.

Costs money (≈ USD 1.6 a month for 20 GiB gp3 at baseline): **the operator's
go first.** Run at a quiet time.

**1. Make and attach the volume** (a machine with the `admin` AWS profile):

```sh
export AWS_PROFILE=admin AWS_REGION=us-west-2
VOL=$(aws ec2 create-volume --availability-zone us-west-2a --volume-type gp3 --size 20 \
  --iops 3000 --throughput 125 --encrypted \
  --tag-specifications 'ResourceType=volume,Tags=[{Key=Name,Value=tokenman-core-1-k3sdb}]' \
  --query VolumeId --output text); echo "$VOL"
aws ec2 wait volume-available --volume-ids "$VOL"
aws ec2 attach-volume --volume-id "$VOL" --instance-id i-044a7c4cf759512e3 --device /dev/sdf
aws ec2 wait volume-in-use --volume-ids "$VOL"
# so a terminated box takes it along, like its root volume:
aws ec2 modify-instance-attribute --instance-id i-044a7c4cf759512e3 \
  --block-device-mappings "[{\"DeviceName\":\"/dev/sdf\",\"Ebs\":{\"DeleteOnTermination\":false}}]"
```

**2. On the box, as root** (`VOL` = the id above; the NVMe serial is the id
without its dash):

```sh
VOL=vol-xxxxxxxxxxxxxxxxx
DEV=/dev/$(lsblk -dno NAME,SERIAL | awk -v s="${VOL/-/}" '$2==s{print $1}'); echo "$DEV"
[ -b "$DEV" ] && ! blkid "$DEV"            # a block device with no filesystem yet — else stop
mkfs.ext4 -L k3sdb "$DEV"
DB=/var/lib/rancher/k3s/server/db
systemctl stop k3s                         # the API goes away; pods keep running
mkdir -p /mnt/k3sdb && mount "$DEV" /mnt/k3sdb
cp -a "$DB"/. /mnt/k3sdb/ && sync
sqlite3 /mnt/k3sdb/state.db 'PRAGMA integrity_check;'   # ok (apt install sqlite3 if missing)
umount /mnt/k3sdb
mv "$DB" "$DB.root-$(date +%F)" && mkdir -m 700 "$DB"
echo "LABEL=k3sdb $DB ext4 defaults,noatime,nofail 0 2" >> /etc/fstab
# k3s never starts on an empty db dir (a missing volume would make a NEW cluster):
mkdir -p /etc/systemd/system/k3s.service.d
printf '[Unit]\nRequiresMountsFor=%s\n' "$DB" > /etc/systemd/system/k3s.service.d/k3sdb.conf
systemctl daemon-reload && mount "$DB" && findmnt "$DB"
systemctl start k3s
```

**3. Read back:** `findmnt /var/lib/rancher/k3s/server/db` (on the new device),
`k3s kubectl get nodes` (Ready), `k3s kubectl get pods -A | grep -vc Running`
(no new failures), `journalctl -u k3s --since -10min | grep -c fatal` (0),
`iostat -x 5 2` (the new device's `w/s` is kine's alone). Keep
`db.root-<date>` for a week, then remove it.

**Rollback** (k3s back on the root volume, with what it wrote meanwhile):

```sh
DB=/var/lib/rancher/k3s/server/db
systemctl stop k3s
OLD=$(ls -d "$DB".root-* | tail -n 1)
cp -a "$DB"/. "$OLD"/ && sync              # carry the new writes back
umount "$DB" && rmdir "$DB" && mv "$OLD" "$DB"
sed -i '\#LABEL=k3sdb #d' /etc/fstab
rm -f /etc/systemd/system/k3s.service.d/k3sdb.conf && systemctl daemon-reload
systemctl start k3s
```

A box rebuilt from a snapshot («A lost box») must snapshot and attach this
volume too, or the restore user data stops at `RequiresMountsFor`.

The same move for `local-path` (people's homes) onto a volume of their own is
the next step if the root volume stays the bottleneck — it needs the homes
copied, so it is a separate, longer window.
