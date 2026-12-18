# overlays/ack-sz-cn — the mainland execution region (task J7BN P1)

People's pods for **DeepSeek sessions** in the Shenzhen ACK cluster, registered
with the AWS hub (`core.tokenman.io`, [`../aws-k3s`](../aws-k3s)) as its second
cluster, **`ack-sz`**. This overlay is only the WORKER side of that cluster. The
hub stays on the EC2 box. A person applies it by hand. hub-deploy and the
release train never read it.

The hub rules are in `tokenledger/hub/api/fleet_region.go` (docs/dev/FLEET-HUB.md
«Mainland region»). A `cn` cluster takes only provider `deepseek`.
While a `cn` cluster is listed in `fleet.clusters`, a global machine refuses
`deepseek`. Only principals on `fleet.region_cn.people` may start one. A pod here
also carries `FLEET_EXEC_REGION=cn`, so its `fleet-claude.sh` starts only a
DeepSeek profile and its `fleet-codex.sh` refuses to start.

**Codex-only pods (the template's `exec_region: cn-codex`).** The template now
makes a mainland pod whose Codex goes out through the central route
(`/v1/proxy/codex`, egress outside the mainland) and which never starts Claude:
`fleet-claude.sh` refuses on `FLEET_EXEC_REGION=cn-codex`, the spawners open no
Claude window there (`fleet_agent_refused_here` — a Claude start is placed on
another of the person's machines, or refused), and the hub signs no Claude pass
for the pod (`fleet.cred_pod_providers.ack-sz=codex` → `403 pod_provider`). The hub
side for such a cluster: `fleet.cluster_region.ack-sz` unset (global, so placement
lets Codex in) and `fleet.cred_pod_providers.ack-sz=codex`. With no `cn` cluster
listed, the DeepSeek region rules below are off (P0: DeepSeek through the central
proxy anywhere). The DeepSeek setup below is kept for a cluster that wants it.
BREAK-IT `pod-claude-opened`.

| Piece | What |
|---|---|
| `kustomization.yaml` | `serviceaccounts.yaml` + [`../../provisioner`](../../provisioner); the provisioner on the mainland pool, pulling from ACR |
| `serviceaccounts.yaml` | `fleet-user` · `fleet-job` (no token) · `fleet-ops` + its read-only Role (the same specs fleet-workers already holds) |
| `storageclass.yaml` | `fleet-workers-essd-pl0-retain`: the people's home disks (encrypted ESSD PL0, `WaitForFirstConsumer`, `Retain`) |
| `template.json.tmpl` | the provisioner's template for `ack-sz`. It is not a kustomize resource: step 3 fills it and makes ConfigMap `fleet-provisioner` from it |

What the template asks for: the managed-node image by digest, the hub, the
StorageClass `fleet-workers-essd-pl0-retain` (encrypted ESSD PL0, `WaitForFirstConsumer`
so the disk lands in the pool node's zone, `Retain`; «Release downloads and the
home disk class» below), the release mirror its updater sidecar takes releases
from (`pod_update_hub`, the same edge host as the central route), the central route (the
hub's central credential proxy, «The central route» below), and the CN package mirrors (`cn_mirrors`: npmmirror · node dist ·
goproxy.cn · the tuna PyPI), and the GitHub relay (`github_proxy`,
[`extras/gh-relay`](../../../../extras/gh-relay), «GitHub through the relay» below). Pulls use the ACR plugin's Secret. Each pod requests
0.5 vCPU / 3 GiB and is capped by default at `cpu=4,memory=8Gi,disk=30Gi`. It
carries `node_selector {fleet/region: cn}` and a toleration for
`fleet/region=cn:NoSchedule`, plus `exec_region: cn`. These three keys are new
in `extras/managed-node/render.py` (`pod_placement`). When the template leaves
them out, the pod renders byte for byte as before. `runtime_owner: sidecar`
lets a pod follow stable in place (docs/dev/MANAGED-LINUX.md «The runtime moved
in place»).

**Not here**, on purpose:
- No hub, Ingress or certificate.
- No fleet-egress, run egress or package caches. Pods go out directly, through
  their own egress guard.
- No NetworkPolicy, because ACK's flannel enforces none. The wall is each pod's
  egress guard: render.py's `EGRESS` defaults are this cluster's DNS, pod and
  Service ranges plus Alibaba's metadata address. No allow line: nothing the pod
  needs lives in the cluster (the central route is a public https address, which
  the guard leaves open).
- No credential proxy. The cluster's own `fleet-credproxy` was retired
  («Retired: the cluster credential proxy» below).
- No throwaway Jobs or service runs: the template has no `job` or `svc` section.
- No door (see «Open» below).

## What fleet-workers already holds

The namespace is shared with the old ACK hub's layer:

| Object | Status | Effect of this overlay |
|---|---|---|
| Deployment `fleet-door` (2 pods) + Service `fleet-door` (LoadBalancer :22022) + Secrets `fleet-door`, `fleet-door-pub` | the old door, its `FLEET_HUB_URL` the old hub name | not touched |
| StatefulSet `fleet-linux` (0/0) | the retired shared node | not touched |
| ConfigMaps `fleet-private-mirrors`, `fleet-us-egress` + Secret `fleet-us-egress` | leftovers | not touched |
| ServiceAccounts `fleet-door` · `fleet-linux` · `fleet-egress` · `fleet-npm` · `fleet-pypi` · `fleet-goproxy` | leftovers | not touched |
| ServiceAccounts `fleet-user` · `fleet-job` · `fleet-ops`, Role/RoleBinding `fleet-ops` | same spec as here | `unchanged` (server dry-run confirmed) |
| ServiceAccount `fleet-credproxy` | left by the retired credential proxy | not touched (no apply uses `--prune`) |
| `acr-credential-<md5 of the ACR host>` ×5 | the ACR password-free plugin's Secrets, refreshed by it | the VPC endpoint's is used, by name |

New objects: the provisioner (SA, Role, Binding, nonce book, Service,
Deployment, PDB), the cluster-wide `ValidatingAdmissionPolicy`
`fleet-provisioner-template` and its binding. No other ValidatingAdmissionPolicy in the cluster has
that name. No apply ever uses `--prune`.

## Apply (a person, once)

Use a checkout of a commit whose **stable release contains this PR and #5511**.
The provisioner runs the render.py inside its image, and an older image rejects
the template's new keys (`cannot render the user pod: … unexpected keyword`). The
pod runs its own image's runtime, so the region check in fleet-claude.sh and the
`FLEET_EXEC_REGION` line in `/etc/fleet-devnet.env` both come from the image as well.

```sh
NS=fleet-workers
HUB=https://core.tokenman.io
gh() { command gh "$@" -R verkyyi/claude-fleet; }
NODE_REPO=$(gh variable get NODE_IMAGE_BUILD_REPO)   # ACR's VPC endpoint, …/fleet-managed-node
PULL=acr-credential-$(python3 -c 'import hashlib,sys; print(hashlib.md5(sys.argv[1].encode()).hexdigest())' "${NODE_REPO%%/*}")
kubectl -n $NS get secret "$PULL" -o name    # must exist; it is what the overlay names
```

**1. Images.** The managed-node image is already in ACR: the release train's
`node image` job pushes `<NODE_REPO>:<TRAIN_SHA>`. Pin it by digest:

```sh
STABLE=$(curl -fsS $HUB/version | python3 -c 'import json,sys; print(json.load(sys.stdin)["stable"])')
NODE_IMAGE=$NODE_REPO@$(docker buildx imagetools inspect "$NODE_REPO:$STABLE" --format '{{json .Manifest}}' \
  | python3 -c 'import json,sys; print(json.load(sys.stdin)["digest"])')
```

**2. The layer**, with the image placeholder filled:

```sh
kubectl kustomize deploy/k8s/overlays/ack-sz-cn \
  | sed -e "s#acr.invalid/fleet/fleet-managed-node:set-by-person\$#$NODE_IMAGE#" > /tmp/ack-sz-cn.yaml
grep -n 'set-by-person\|acr.invalid' /tmp/ack-sz-cn.yaml && echo 'a placeholder is left' >&2
kubectl apply --dry-run=server -f /tmp/ack-sz-cn.yaml
kubectl apply -f /tmp/ack-sz-cn.yaml
```

The provisioner stays `ContainerCreating` until step 3 makes its ConfigMap.

**3. The provisioner's template** (+ the hub's account key) and its restart:

```sh
CENTRAL=<the central route's host>   # «The central route» below
RELAY=<the gh-relay box's public IP>  # extras/gh-relay
sed -e "s#@MANAGED_NODE_IMAGE@#$NODE_IMAGE#" -e "s#@CRED_CENTRAL_HOST@#$CENTRAL#" -e "s#@GITHUB_RELAY@#$RELAY#" \
  deploy/k8s/overlays/ack-sz-cn/template.json.tmpl > /tmp/template.json
python3 -m json.tool /tmp/template.json >/dev/null
curl -fsS $HUB/v1/fleet/account-key > /tmp/account.pub
kubectl -n $NS create configmap fleet-provisioner --from-file=template.json=/tmp/template.json \
  --from-file=account.pub=/tmp/account.pub --dry-run=client -o yaml | kubectl apply -f -
kubectl -n $NS rollout restart deploy/fleet-provisioner
kubectl -n $NS rollout status deploy/fleet-provisioner
```

**4. fleet-ops, the cluster's link to the hub** (docs/dev/MANAGED-LINUX.md
«fleet-ops»). Take a join code from the hub's admin page, then redeem it with the
cluster's name as the hostname. The hub finds this link by `opsFor`, which is the
pod's hostname (`ack-sz`):

```sh
TOKEN=$(curl -fsS -X POST "$HUB/v1/node/join" -H 'Content-Type: application/json' \
  -d '{"code":"<码>","hostname":"ack-sz","os_user":"fleet-ops"}' \
  | python3 -c 'import json,sys; print(json.load(sys.stdin)["token"])')
kubectl -n $NS create secret generic fleet-ops --from-literal=token="$TOKEN"; unset TOKEN
python3 extras/managed-node/render.py --ops ack-sz --image "$NODE_IMAGE" --hub $HUB --pull-secret "$PULL" \
  | kubectl apply -f -
# optional: keep it on the mainland pool too (render.py --ops has no placement flags)
kubectl -n $NS patch deploy fleet-ops --type merge -p \
  '{"spec":{"template":{"spec":{"nodeSelector":{"fleet/region":"cn"},"tolerations":[{"key":"fleet/region","operator":"Equal","value":"cn","effect":"NoSchedule"}]}}}}'
kubectl -n $NS logs deploy/fleet-ops | tail     # the agent's hello to the hub
```

**5. The hub's settings**, on the operator's seat (`fleet hub set`, audited).
Turn the region on before you list the cluster. Listing a `cn` cluster is the
switch that makes every global machine refuse DeepSeek, so do it last:

```sh
fleet hub get fleet.clusters                         # today's list, e.g. aws-k3s
fleet hub set fleet.spare_max.ack-sz 0               # no spare pods: a pod is made on assign
fleet hub set fleet.cluster_region.ack-sz cn
fleet hub set fleet.cred_pod_providers.ack-sz deepseek
fleet hub set fleet.region_cn.people <principal>     # comma-separated, or *
fleet hub set fleet.clusters aws-k3s,ack-sz          # the old list + ack-sz
```

**6. A person's pod.** No automatic road places anyone on a `cn` cluster. The
operator's assign names it, and with no spare ready that starts a pod of the
person's own (`placeOnCluster`):

```sh
fleet hub accounts assign <principal> --host ack-sz
kubectl -n $NS get deploy,pod,pvc -l fleet/role=user -o wide     # on the fleet/region=cn node
```

## Verify

- `kubectl -n $NS get pods -o wide`: `fleet-provisioner` ×2,
  `fleet-ops` and each `u-<nonce>` are on the `fleet/region=cn` node; the PVC is `Bound`.
- In a pod: `kubectl -n $NS exec deploy/u-<nonce> -c fleet -- sh -c 'echo $FLEET_EXEC_REGION; grep -E "EXEC_REGION|GOPROXY|PIP_INDEX" /etc/fleet-devnet.env'`
  prints `cn`, then the region and mirror lines.
- `kubectl -n $NS exec deploy/u-<nonce> -c fleet -- sh -c 'curl -sS -m 10 -o /dev/null -w "%{http_code}\n" -X POST $FLEET_CRED_CENTRAL_URL/v1/proxy/deepseek/v1/messages'`
  prints `403` (the central proxy's «takes a hub session pass only») — not a connection or TLS error. A request
  to any Service's ClusterIP is refused (`Connection refused`, the guard's REJECT).
- The person opens a DeepSeek session there (`--model deepseek`): it answers. A
  Claude / Codex start there is refused with one line (`fleet_launch_refused region`).
- `fleet hub get fleet.clusters` lists `ack-sz`, and the hub's `/nodes` page shows `ack-sz`'s ops link up.

## Release downloads and the home disk class (2026-12-16)

Aliyun cost plan 3.7 / 3.2. Two template keys, each only for what is made after
the live ConfigMap carries them:

- **`pod_update_hub: https://<edge host>`.** A pod's updater sidecar used to ask
  `core.tokenman.io` for every release, and in the mainland that name is the TCP
  Global Accelerator (¥3/GB): a pod moving to a new stable pulled ~330 MB (the
  Codex binary, ccquota, the tree) across it, and on 12-02 / 12-03 the pods here
  did that 200 and 435 times (13 GB and 50 GB that day). The sidecar now asks the
  Shenzhen edge, whose Ingress sends `/v1/fleet/release/` to the release cache
  (`fleet-release-cache`, kept in the deployment's own config repo): each artifact crosses
  once. Everything else the pod does still goes to its hub. The bytes are checked
  against the image's pinned key either way (docs/dev/MANAGED-LINUX.md
  `--pod-update-hub`). It needs a provisioner image whose render.py knows the key:
  an older one refuses the template (`unexpected keyword`), so swap the image
  (step 1–2) before the ConfigMap (step 3). A pod made before keeps asking the hub
  until it is laid out again (`roll-user-pod`).
- **`storage_class: fleet-workers-essd-pl0-retain`** (`storageclass.yaml`, applied
  with the layer at step 2). A StorageClass's parameters cannot be edited, and
  Alibaba Cloud lowers no disk's performance level in place, so the PL1 class
  `fleet-workers-essd-retain` (made by hand, not in this tree) stays for the disks
  already made from it; a claim keeps its class, and the provisioner never touches
  an existing claim (`create` answers «exists»).

Rollback, either key alone: put the old value back in the ConfigMap (step 3 with
the previous template) and restart the provisioner — `pod_update_hub` removed =
the sidecar asks the hub again, `storage_class: fleet-workers-essd-retain` = new
disks are PL1 again. A disk made PL0 stays PL0 (it can be raised in place:
`aliyun ecs ModifyDiskSpec --DiskId <d-…> --PerformanceLevel PL1`). If the edge's
cache misbehaves, its own one-command rollback (`NGINX_CONF=passthrough.conf`)
keeps the path and drops the cache.

## GitHub through the relay (2026-12-18)

Direct to github.com from a pod here, about one clone in three failed (2026-12-18:
5 private clones, 2 hung 90 s; 6 + 6 public clones over HTTP/2 and HTTP/1.1, 4 of
6 each; `GnuTLS recv error (-110)`, `Error in the HTTP2 framing layer`). Through
the relay: 10/10 clones in 1.1–1.8 s, 10/10 `git ls-remote --heads` in 0.8–1.6 s.
So the template sets `github_proxy` (`@GITHUB_RELAY@`, filled at step 3).

- **A pod made before** keeps going direct until it is laid out again
  (`roll-user-pod`). A hand patch must set `FLEET_GITHUB_PROXY` on **both** the
  `fleet` container and the `pod-etc` init container: pod-etc writes
  `/etc/gitconfig` and `/etc/fleet-devnet.env`, so the `fleet` env alone changes nothing.
- **Check** with a clone or `git ls-remote --heads <repo>`. A bare `git ls-remote`
  on a repo with many pull requests (octocat/Spoon-Knife) lists every
  `refs/pull/*` and looks like a hang.
- Rollback: drop `github_proxy` from the ConfigMap (step 3) and restart the provisioner.

## The central route

A pod's local credential proxy sends DeepSeek to `<cred_central>/v1/proxy/deepseek`
with the session's hub pass. `cred_central` is the hub's central credential proxy
over a public https address: the mainland edge entry (an Ingress in this same
cluster that forwards the whole hub site, path unchanged, to the hub and verifies
its certificate), or the hub's own public name when the edge is not wanted — both
route `/v1/proxy/` to the central proxy. It resolves to a public address, which the
egress guard leaves open, so the template carries no allow line. **Inside the pod the
name must resolve to a public IP** — not an internal SLB / VPC address, and no
in-cluster DNS rewrite onto a ClusterIP: the guard rejects every private and
in-cluster range, so such an answer refuses every request (a connection error, not
the 403 the Verify step expects). The address is a
placeholder (`@CRED_CENTRAL_HOST@`), filled at step 3; nothing is committed.
`fleet.cred_pod_providers.ack-sz=deepseek` stays: the central proxy answers DeepSeek.

## Retired: the cluster credential proxy

This cluster used to run its own `fleet-credproxy` (`ccquota credproxy --direct`,
asking the hub, later the credential gateway core over the core's public entry
as caller `credproxy-sz`). It served only the people's pods here, and none were
running when it was retired. Taking it down, by hand (the overlay no longer renders
it, and no apply uses `--prune`): disable the core caller `credproxy-sz` and watch
the core's log for a day; apply the new ConfigMap (step 3) and restart the
provisioner; delete `deploy/fleet-credproxy svc/fleet-credproxy`; a week later
delete the Secrets `ccquota-credgate-credproxy` and `fleet-credproxy`, revoke the
caller's keys on the core, and rotate the hub's credential-proxy token
(`CCQUOTA_FLEET_CREDPROXY_TOKEN`): `fleet-credproxy` held a copy of it. Until the
Secrets go, the way back is the previous commit's render of this overlay plus the
old ConfigMap.

**Until the live ConfigMap is swapped** (`cred_central` still the in-cluster
`fleet-credproxy`), this cluster's pods still depend on that proxy — and through
it on the core's public entry: any switch window of the hub or the core in that
time fails the first DeepSeek request of a pod started here. Swap the ConfigMap
before such a window, or start no pod here during it.

## Rollback

Reverse order, and the hub goes first, so nothing is placed on a cluster being taken down:

```sh
fleet hub set fleet.clusters aws-k3s                 # global machines take DeepSeek again at once
fleet hub accounts remove <principal> --host u-<nonce>   # each pod here: the hub's destroy-user-pod
fleet hub unset fleet.cluster_region.ack-sz; fleet hub unset fleet.cred_pod_providers.ack-sz
fleet hub unset fleet.spare_max.ack-sz; fleet hub unset fleet.region_cn.people
kubectl -n $NS delete deploy fleet-ops secret fleet-ops
kubectl delete -f /tmp/ack-sz-cn.yaml --ignore-not-found   # also deletes the shared SAs/Role: see below
kubectl -n $NS delete configmap fleet-provisioner
```

`kubectl delete -f` also deletes `fleet-user`, `fleet-job`,
`fleet-ops` and the `fleet-ops` Role, which predate this overlay. To keep them,
delete only the new objects: `deploy/fleet-provisioner
svc/fleet-provisioner sa/fleet-provisioner role/fleet-provisioner
rolebinding/fleet-provisioner cm/fleet-provisioner-nonces pdb/fleet-provisioner` and
`validatingadmissionpolicy,validatingadmissionpolicybinding fleet-provisioner-template`.
`kubectl delete -f` also deletes the StorageClass `fleet-workers-essd-pl0-retain`; a
disk made from it is kept either way. The StorageClass keeps (`Retain`) every home disk a destroyed pod leaves behind:
`kubectl get pv | grep fleet-workers` lists them, and they are deleted by hand.

## Open

- **Login road.** There is no door here, so a person reaches the pod over the
  hub's relay (`CapPodRelay`, BREAK-IT `pod-relay-loopback`). A door for `ack-sz`
  would be `render.py --door --hub $HUB …` and a new LoadBalancer. The old
  `fleet-door` still points at the old hub name and is left as it is.
- **Pool size.** One 4c16g node. Each pod requests 0.5 vCPU / 3 GiB, so after
  the provisioner and fleet-ops, about three to four pods fit.
