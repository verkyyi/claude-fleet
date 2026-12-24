# Managed Linux nodes and Aliyun ACK

A managed Linux machine hosts several non-sudo logins on one persistent volume
(EPIC #3208). The existing hub issues the machine and each login's identity;
the existing Singapore relay forwards Anthropic requests. macOS continues to
use its existing installer and launchd services.

An ACK node has **no primary login** (issue #3526): every login on it is a
person's, assigned on the hub and rebuilt from the volume at each start
(«No primary login» below). A native install may still open a first login with
`--login`. Every login is opened and removed on the machine by ONE road, `fleet-node-linux.py login` (root) — the
Linux twin of `fleet-login-new.sh` / `fleet-login-remove.sh`, with the same
steps, exit codes and last line; nothing else on the machine runs `useradd` /
`userdel`:

```sh
sudo /opt/claude-fleet/current/bin/fleet-node-linux.py login open acme \
  --full-name 'Alice' --join-file /private/login-code
sudo /opt/claude-fleet/current/bin/fleet-node-linux.py login list
sudo /opt/claude-fleet/current/bin/fleet-node-linux.py login remove drill2 --keep-home
```

(Inside the ACK container the runtime is on the volume:
`/var/db/fleet-node/runtime/current/bin/…` — see «Upgrade and recovery».)

- `open`: OS user → home (0700) → install → the login's own node identity
  (join code) → credential separation as a tenant of the shared proxy →
  `account adopt` → its fleet started. A name is 2–16 of `a-z0-9` with at least
  one letter (`control.ValidCreateLogin`); a digit may lead (`acme` — only
  here is `useradd` given its bad-name flag).
- `remove`: stop its fleet → `node leave` on the hub → `account forget` →
  `fleet-credsep.py purge` → kill its processes → archive the home to
  `/home/.attic/<login>-<UTC>.tar.gz` (root 600, dropped after 30 days;
  `--delete-home` skips it) → `userdel` / `groupdel`.
- `list`: one line per login, `<login> <uid> <home> <state>` (`ok` · `missing`
  · `mismatch` · `no-home`).

Exit 0 done · 2 bad argument · 3 the login exists already (made outside this
road, or by another hub op) · 4 no such login (remove) · 5 the name is already
an administrator / has sudo — `fleet-login-new.sh` / `fleet-login-remove.sh`'s
codes, so the node program reads one answer from either system; open's last
line is `credsep: separated|pending — …|not separated`, remove's
`credsep: purged`.

**Numbers never move and are never reused.** Each login is declared on the
volume, `/var/db/fleet-node/linux-tenants/<login>.json` (`{login, uid, gid,
home, since}`, root 0600). UIDs start at 10002 and only grow (`.next-uid`); a
removed login's number goes to `.retired` and is never handed out again — the
same name opened again is a new person with a new number. `/etc/passwd` lives
in the image layer and is gone on every container start, so the entrypoint's
first step is `fleet-node-linux.py boot`: every declared group and user back
with its number, home and shell, before the supervisor starts. A home owned by
any other number stops the boot with an error; it is never chowned.

## Opening and closing a login from the hub

On a Mac the hub's account ops go to the admin login's agent (it has sudo).
A managed Linux machine has no such login, so **the machine's own node program
opens and closes its logins** (issue #3210, EPIC #3208 C2): the same assign /
remove on the hub, the same `fleet_accounts` row going `pending → creating →
active` (or `remove_pending → removing → removed`), the same result and last
`credsep:` line.

```sh
fleet hub accounts assign gh:2987262 --host linux-a --login acme
fleet hub accounts                      # … linux-a:active:separated
fleet hub accounts remove gh:2987262 --host linux-a
```

- `fleet node install` on Linux writes `FLEET_NODE_ACCOUNT_OPS=1` into
  `machine.env` (`FLEET_NODE_ACCOUNT_OPS=0` on the command takes it out; the
  daemon reloads the node program when it changes). Only then does
  `ccquota agent --machine` list `CapLoginJoin` in its machine hello and take
  an `account_op` on the machine's own half of the link. A Mac's node program
  never does — its hello is byte for byte as before and an account op sent to
  it is refused `NOT_ADMIN`.
- The hub treats that link as the account-op node for **its own hostname
  only**, and as nothing more: it is not an admin (no SSH CA, no refresh relay,
  no spare logins).
- The node program runs exactly two argvs, as root:
  `python3 -I <current>/bin/fleet-node-linux.py login open <login> [--full-name N]`
  and `… login remove <login> --keep-home|--delete-home`. The join code
  (`FLEET_LOGIN_JOIN_CODE`) and the op (`FLEET_LOGIN_OP_ID`) travel in its
  environment. Anything else — another op, `root`, `fleet` (the hub reserves it;
  the old primary login's name, refused with or without one),
  `fleetcred` or a reserved name, an all-digit or flag-shaped name, a full name
  with a control character, a malformed join code — is refused `BAD_ARGS` with
  one log line and nothing runs (BREAK-IT `linux-hub-other-root-op`). A digit
  may lead only for a name the person already holds on another machine
  (`acme`). `:` and `,` in a full name become spaces (passwd's separators).
- The op is written into the login's declaration (`"op"`): the same op again
  (a re-ask, a resume after the node program restarted) goes on where it
  stopped; a login another op or a person made answers 3 (exists — adopt it
  only if it is theirs). A create that fails after its own run declared the
  login is rolled back with `login remove --delete-home`.
- Its book is `/var/db/fleet-node/agent/_machine/account-ops.json`; the daemon
  holds a node-program reload while an op in it runs, and an answer the hub has
  not acked goes out again on the next connection.

## No primary login

(issue #3526) The image used to open its own login, `fleet` (UID 10002), at
every start (`FLEET_NODE_LOGIN=fleet`). Nothing dispatched to it — the hub
reserves the name and never assigns it (#3417) — yet it ran a full fleet of its
own (~54 processes on linux-a) beside the people's logins.

Now `FLEET_NODE_LOGIN` empty or `none` means the machine has none, and both the
image (`Dockerfile`) and the manifest (`render.py`) say `none`. A container start
is machine-level work only — `boot` (every login `linux-tenants/` declares, with
its number), `lib_owner_heal`, `route_heal`, `fleet node install` with no
`--login` (machine join, the shared credential proxy, the entry sshd, the
supervisor) — then each declared login's `bootstrap`, one person's failure never
the machine's. Nothing is opened: a login exists only because the hub's account
op (or `login open`) declared it. The machine's own identity is root's
`machine.env` token, never a login's; readiness reads the machine's children
(node agent, shared proxy, sshd), never a login. BREAK-IT `linux-no-primary-regrows`.

Taking an old node's `fleet` login away, once it runs a release with this:

```sh
R=/var/db/fleet-node/runtime/current/bin
sudo python3 -I $R/fleet-node-linux.py login remove fleet --keep-home   # home → /home/.attic/fleet-<UTC>.tar.gz
sudo python3 -I $R/fleet-node-linux.py login list                       # fleet gone; the others ok
```

`login remove` takes it off the hub (`node leave`) too. Then recreate the pod
once (`kubectl -n fleet-workers delete pod linux-a` — about a minute
offline for everyone on it, so pick a time nobody is) and check `id fleet` fails
and `ps -u 10002` is empty: nothing brings it back.

## Native Linux

Use Debian 12 or Ubuntu with systemd, Python 3.9+, curl, git, zsh, openssh-server,
sudo, useradd/groupadd, and the runtime tools' shared libraries. The hub must
publish signed artifacts for this Linux architecture matching `release.json`.
An absent artifact is an installation failure, never permission to download a
different CLI version.
The entry port (`FLEET_ENTRY=1`) also needs OpenSSH 9.8+ (`PerSourcePenalties`):
Debian 12's 9.2 runs everything else, but its entry never listens — use Debian 13.

One trusted, managed join code is enough (issue #4010): the machine joins with
it and its node program — up with no login while `FLEET_NODE_ACCOUNT_OPS=1`,
the installer's default — takes the hub's first create (an invitation, or
`fleet hub accounts assign … --host <machine>`), as above. Keep the code in a
private temporary file, not shell history or source control.

```sh
sudo bash bin/fleet-node-install.sh --hub https://YOUR-HUB \
  --join-file /private/machine-code --service systemd
sudo systemctl status claude-fleet-node.service
sudo /opt/claude-fleet/current/bin/fleet-node-supervisor.py status --check
```

With no login yet the installer does not say 「已收敛」: its last lines say the
machine waits for the hub's first login and how to give it one. With account ops
off (`FLEET_NODE_ACCOUNT_OPS=0`) nothing would ever arrive, so it fails `账号`
and names the old road: a second trusted join code for the first login,
`--login <login> --login-join-file <file>` (that login registers as itself; the
two tokens must stay different because the hub verifies each machine lane's login
identity). `login open`'s UID/GID comes from the allocator (10002 on a fresh
volume); `FLEET_NODE_UID` pins it on the first install, and its declaration
refuses a different UID on subsequent runs. No login receives a sudo rule.
Root and the dedicated `fleetcred` account retain credentials outside HOME.

The relay (issue #4010): a hub with `CCQUOTA_FLEET_CRED_RELAY_URL` hands it down
in the machine's `GET /v1/node/desired` as `cred_relay_url`; the installer keeps
it in `expected.json`, every `login open` without `--relay` writes it as the
login's `FLEET_CRED_RELAY_URL` in root's `credsep/<login>.conf`, and a rerun of
the installer (its `中转` step, `fleet-node-linux.py route`) brings the logins
already here up to a relay the hub got later. A hub without one hands nothing
down. The installer runs under `umask 022` whatever `sudo` passed in, and the
credential proxy's directories are made 0755 explicitly (BREAK-IT
`installer-umask-077`).

The supervisor owns the shared credential proxy and machine agent. It reads
the existing Fleet task templates and runs each account's jobs as that account.
Its systemd service starts at boot. Native runtime upgrades still use the
signed hub release updater.
After installing the hub SSH CA, native installs reload the active SSH service.

## The ACK image

**The release train builds it** (issue #3855): every release it ships, its
`node image` job builds that release's image in the cluster and pushes
`<NODE_IMAGE_REPO>:<release commit>` — nobody builds one by hand. Read the
digest off the train run's summary (「节点镜像」), or ask the registry:

```sh
docker buildx imagetools inspect registry.example.com/acme/fleet-managed-node:RELEASE_COMMIT
```

How: the job runs on `fleet-ack`, an Actions Runner Controller scale set for
this repo in the cluster's runner namespace (`deploy/k8s/runners/`), beside the
cluster's BuildKit daemon — native amd64, the hub and the registry's VPC
endpoint a hop away. `extras/managed-node/train-build.sh` checks the release's
manifest against the checkout's `conf/release-keys/root.pub`, takes its
`ccquota-linux-amd64` by the signed sha256, runs `prepare-image.sh` with it and
builds with `buildctl` (CN package mirrors; the registry's layer cache
`:buildcache`). It asks a list of hubs in order: the hub's in-cluster Service
while the hub runs in that cluster (repo variable `HUB_INTERNAL_URL`, e.g.
`http://<service>.<namespace>.svc.cluster.local`; ignored with
`FLEET_HUB_TARGET=aws-k3s`), the hub the train released to (`FLEET_HUB_URL`),
then every name in `HUB_URLS`. Which hub carries the bytes does not matter —
the manifest verifies against the pinned root and each artifact against its
signed sha256 — so every download is bounded instead: 10 s to connect, at least
200 KB/s over every 60 s, 12 minutes for the whole fetch; each download prints
its hub, size, time and rate, a hub too slow or down is passed over (a half
fetched artifact resumes on the next one), and all of them failing is a red
`::error::` naming each hub and its rate (BREAK-IT `train-hub-slow` — two trains
once sat out a 45-minute job timeout on a 50 KB/s hub and held the lane; the job
is bounded at 20 minutes now). GitHub's release assets and dl.k8s.io crawl from there, so the
Dockerfile's `tools` stage (the sha256-pinned toolchain) is pushed separately by
the train's `node tools` job from a GitHub-hosted runner, tagged
`tools-<hash of the stage's text>` (`tools-tag.sh`) — once per pin change — and
the cluster build takes it as `TOOLS=<repo>@<digest>`. The same job copies the image's base
(`debian:trixie-slim`, linux/amd64 only) to `<repo>:base-debian-trixie-slim`,
and the cluster build takes it as `BASE=<repo>@<digest>` — Docker Hub's mirror
from there answered 502 for a whole train (issue #4159); a registry that answers
5xx or does not resolve is tried three times. Push credentials are the
job's GitHub OIDC token traded for a short ACR login as a RAM role that may push
this one repository (`.github/actions/hub-acr`, role
`gha-claudefleet-node-image`, environment `node-image`, master only). The
deployment names the repository in the repo variables `NODE_IMAGE_REPO` (public
name) and `NODE_IMAGE_BUILD_REPO` (the VPC name the cluster pushes to); unset =
the two jobs are skipped. A red `node image` never holds a release back — stable
has already moved; the next train builds again, or build by hand (below).

**Most releases only re-tag** (issue #4818). The image's runtime is a seed the
updater replaces on a pod's first tick, so a release that changed nothing a
fresh pod runs before that update needs no new image: `node tools` computes
TRAIN_SHA's key beside the tests (`bin/fleet-node-image-key.sh` — the recipe
`extras/managed-node/`, `conf/release-keys/`, `release.json`'s pins, the node
source digest and the node's root-run programs `bin/fleet-node-*` ·
`bin/fleet_node_*` · credsep · release-verify · ed25519, selftests left out)
and compares it with stable's; equal, and stable's own `<repo>:<stable commit>` is still in the registry ⇒ after
the release `node image` runs on a GitHub-hosted runner and only tags that
digest `<repo>:<release commit>` (seconds, not the 2+ minute build). Anything else, or
anything unreadable ⇒ the cluster build above.

### By hand

The same build anywhere outside CN, from a **published signed release
containing the Linux implementation**. Obtain the release public key through
the established trusted distribution channel (`conf/release-keys/root.pub` is
the root every release chains to). `ccquota release fetch` verifies the
signature and artifact digests; the image staging step checks the pinned
artifact digests again.

```sh
bash extras/managed-node/prepare-image.sh \
  https://YOUR-HUB /private/release.pub RELEASE_COMMIT /tmp/fleet-node-image linux-amd64
docker buildx build --platform linux/amd64 --load \
  -t registry.example.com/acme/fleet-managed-node:RELEASE_COMMIT \
  /tmp/fleet-node-image
docker push registry.example.com/acme/fleet-managed-node:RELEASE_COMMIT
```

`buildx`, not the classic builder: on Apple Silicon the classic one takes a
cached arm64 base for `--platform linux/amd64`, which Rosetta cannot run. The
context holds every artifact the image's `stage` takes — each tool and its
helpers (`image-stage.py need <dir> amd64` is the list); prepare-image.sh checks
it and, when the caller's ccquota's `--pinned` left one out (a ccquota older than
#3017 drops helpers), fetches the release whole and keeps only those (issue #3554).

The image is Debian 13 (trixie, OpenSSH 10.0); its build fails unless
`sshd -T` shows `persourcepenalties`, so an image whose entry port could not
listen is never pushed.

The build context contains the verified release and public key, no join codes
or node credentials. Select the resulting image **digest** for deployment.
The image provides a fixed UID/GID 499 for `fleetcred`; every login's UID/GID
is recreated at each start from its declaration on the volume (`boot`).

## ACK resources

Suggested first deployment: the existing ACK cluster hosting the hub, a separate
`fleet-workers` namespace, `linux-a`, 1 CPU / 4 GiB requested and 2 CPU /
8 GiB limits (what the live node runs), and 100 GiB encrypted ESSD storage. Select an existing ACK CSI
StorageClass configured for encryption and supporting `ReadWriteOncePod`.
The renderer deliberately does not guess a StorageClass or downgrade access
mode. The headless Service (the system sshd's 22) stays internal; the one public
Service is the door, `fleet-linux-entry`, carrying only the entry port 22022
(«Hub, relay, and access»).

```sh
python3 extras/managed-node/render.py \
  --image registry.example.com/acme/fleet-managed-node@sha256:IMAGE_DIGEST \
  --hub https://YOUR-HUB --storage-class YOUR_ENCRYPTED_ESSD_CLASS \
  --pull-secret PULL_SECRET_NAME \
  [--entry-host LB_ADDRESS] > /tmp/fleet-linux.json
kubectl apply --dry-run=server -f /tmp/fleet-linux.json
```

Name the namespace's image-pull Secret with `--pull-secret` (repeatable; the
default `acr-pull` is only right where you created one by that name). On ACK
with the password-free ACR plugin the Secret is the plugin's own,
`acr-credential-<hash>` — find it with
`kubectl -n fleet-workers get secret | grep acr-credential`; a wrong name leaves
the pod in `ImagePullBackOff` (issue #3290). Elsewhere, provision it through your
normal registry credential workflow. Put the newly issued machine join code into a Secret
from a private file (no login code: the pod opens no login of its own — «No
primary login»), then apply the reviewed resources:

```sh
kubectl create namespace fleet-workers
kubectl -n fleet-workers create secret generic fleet-linux-join \
  --from-file=machine=/private/machine-code
kubectl apply -f /tmp/fleet-linux.json
kubectl -n fleet-workers rollout status statefulset/fleet-linux --timeout=15m
```

After the machine's identity is registered and the pod is ready, delete the join-code
Secret and private code files. The volume holds the issued identities, so a
replacement pod does not need a fresh join code. A failed verification of a
persisted identity stops bootstrap; it never silently registers another node.

The PVC retains `/var/db/fleet-node`, `/var/db/fleet-cred`, `/home`, and supervisor
logs. Temporary sockets and process state in `/run` are recreated. The machine
state also retains the SSH host key. Enrollment/runtime startup holds an
exclusive volume lock; a second process cannot concurrently operate this node.
Do not force-delete a pod while its old instance could still access its volume.

The container has no Kubernetes service-account token, privileged mode, host
mounts, host PID namespace, or host network. Its root bootstrap uses a limited
capability set to manage in-container users and drop to the worker/credential
accounts. Confirm this workload fits the namespace's admission policy.

### Egress guard

(issue #3281) The hub's ACK cluster runs flannel, which enforces no
NetworkPolicy, so without a guard any process in the pod — an ordinary login
included — could fetch the worker node's RAM-role credentials from the cloud
metadata address and open connections to every other namespace's pods and
Services. The guard lives in the pod's own network namespace: the init
container `egress-guard` (the same image, which carries `iptables`; capabilities
`NET_ADMIN` + `NET_RAW` only, read-only root) loads one `iptables-restore`
OUTPUT table and exits. The `fleet` container never holds `NET_ADMIN` or
`NET_RAW`, so nothing in it — root included — can flush or change the rules.

In order:

| Rule | Default | Flag |
|---|---|---|
| accept loopback, and replies (`ESTABLISHED,RELATED`) | — | — |
| accept DNS (udp + tcp 53) to kube-dns | `172.21.0.10` | `--egress-dns` |
| reject the cloud metadata address | `100.100.100.200/32` | `--egress-metadata` |
| reject the pod range | `172.20.0.0/16` | `--egress-pod-cidr` |
| reject the service range (`kubernetes` is `172.21.0.1`) | `172.21.0.0/20` | `--egress-service-cidr` |
| reject the VPC / private ranges (the node's own included) | `10.0.0.0/8,172.16.0.0/12,192.168.0.0/16,100.64.0.0/10,169.254.0.0/16` | `--egress-private` |
| everything else — the public internet — is allowed | | |

IPv6 gets the same loopback / reply rules and rejects `fc00::/7` (the pod has no
global IPv6 today; a node without IPv6 skips it with a note). `REJECT` answers at
once, so a blocked connection fails fast instead of hanging. The guard tries
the nft backend, then legacy, and checks the metadata rule is really listed; if
neither backend takes the table, the init container exits 1 and the pod never
starts — closed, never open. Inbound is untouched: the door's 22022 (through the
load balancer, `externalTrafficPolicy: Local`) and the in-cluster 22 are answered
on established connections. The hub, the relay, GitHub, npm and Anthropic are
all public addresses.

Read the cluster's real ranges before rendering for another cluster: the
service range is in the error `kubectl create service clusterip x --tcp=80
--clusterip=1.1.1.1 --dry-run=server` prints, the pod range in each node's
`spec.podCIDR`, kube-dns in `kubectl -n kube-system get svc kube-dns`. Check it
from inside the pod, as root in the `fleet` container and as a login:

```sh
curl -m3 http://100.100.100.200/            # refused
curl -m3 -k https://kubernetes.default.svc  # refused
iptables -F                                 # Permission denied (no NET_ADMIN)
curl -m3 https://YOUR-HUB/version           # works
```

BREAK-IT `linux-egress-metadata`.

### Dev network

(issue #3348) From the cluster's CN egress `https://github.com` times out, so
git cannot clone, fetch or push, while `api.github.com`, npmmirror and
goproxy.cn answer. Three render flags fix it for every login on the machine,
with no hand step per login:

| Flag | What the node does at each start (`fleet-node-linux.py`) |
|---|---|
| `--github-proxy http://203.0.113.211:3128` | `/etc/gitconfig`: `http.https://github.com/.proxy` — git's github.com traffic through the Singapore relay (`extras/gh-relay`, CONNECT to GitHub hosts :443 from the cluster egress only). The image's `gh` wrapper reads the same address from `/etc/fleet-devnet.env` and sets `HTTPS_PROXY` for gh alone. |
| `--git-mirror git://git-mirror.arc-runners.svc.cluster.local/acme-monorepo.git=https://github.com/acme-org/acme-monorepo.git` (repeatable) | `/etc/gitconfig`: `url.<mirror>.insteadOf <upstream>` — fetches come from the in-cluster CI mirror, for every pod alike (an internal repo goes in `--private-mirrors` instead) — and an identity `url.<upstream>.pushInsteadOf <upstream>`, so pushes still go to GitHub through the relay. |
| `--cluster-caches` | in place of `--cn-mirrors` in the cluster layout (#3548): `/etc/fleet-devnet.env` points npm / pnpm / yarn / corepack at `fleet-npm`, pip and uv at `fleet-pypi`, Go at `fleet-goproxy` then goproxy.cn — the namespace's package caches, «Package caches» below. render.py refuses both flags together |
| `--cn-mirrors` | `/etc/fleet-devnet.env`: npmmirror (npm · pnpm · yarn · corepack), the node dist mirror (nvm · fnm), goproxy.cn + `sum.golang.google.cn`. Every shell exports it (`/etc/profile.d/fleet-devnet.sh`, read by zshenv and bash.bashrc); a value the login already has wins. |
| `--private-mirrors FILE` (a user pod only) | a mirror only some people may read (#4002): the egress guard's allow line, the `insteadOf` and the label `fleet/mirror-<repo>` go into the pod **only** when its `--login` is on that mirror's list; anyone else's pod gets none of them and fetches GitHub with their own credentials. A private mirror's address in `--egress-allow` (open to all) is refused. The list lives in the cluster (ConfigMap `fleet-private-mirrors`); `--mirror-grant FILE` patches a running pod to it — deploy/k8s/provisioner/README.md «Private mirrors». |
| `--egress-allow 172.21.x.y:9418` | the egress guard lets that one in-cluster tcp destination through (before the Service-range cut) — the git-mirror Service's ClusterIP. Nothing else in-cluster. |

A remote must name the upstream as `https://github.com/OWNER/REPO.git` with **no
explicit `pushurl`**: git rewrites an explicit pushurl with `insteadOf` too, so it
would push to the read-only mirror. `git remote -v` shows the mirror for fetch and
GitHub for push. `gh` uses its own auth; git's credential helper is the login's
(`gh auth setup-git`).

The image carries node 24 (+ corepack's pnpm / yarn), fnm (reads `.nvmrc` on cd
in an interactive shell; a login with its own `~/.nvm` keeps nvm), go, kubectl and
the aliyun CLI, each fetched at build time and checked by sha256.

## Hub, relay, and access

Use the hub HTTPS URL reachable from ACK. Allow egress to the hub and
`https://relay.example.com`, as well as the Git/package services your work
needs. Node control connects outward to the hub.

**The door** (issue #3213, EPIC #3208 C6). People reach this machine from
outside through ONE public port, the entry port 22022 — the same second sshd a
Mac home runs (#3070, docs/MANAGED-NODE.md §16): keys only, and only the keys
the hub lists for a login whose home this machine is (root's
`/var/db/fleet-node/entry/keys/<login>`, never `~/.ssh`); no password, no
keyboard-interactive, no root, no admin login. `render.py` makes it a second
Service, `fleet-linux-entry`: `type: LoadBalancer`, TCP 22022 only,
`externalTrafficPolicy: Local` (the entry sshd sees the client's own address,
which the key-revoke cut relies on), and ACK annotations for a public CLB of the
smallest spec paid by traffic (`--entry-lb-spec slb.s1.small`; `clcu` for an
account that can only buy pay-by-use instances). The container's system sshd
(22, PAM, the hub SSH CA) stays on the headless Service — inside the cluster,
never on the load balancer. The installer still disables its password and root
login.

The pod runs with `FLEET_ENTRY=1` / `FLEET_ENTRY_PORT=22022`, and — once the
load balancer has an address — `CCQUOTA_FLEET_NODE_ROUTES=entry=<LB address>:22022`.
That route is not optional on ACK: the hub knocks on the address a reach report
comes from, which here is the cluster's NAT egress, so without it the door is
reported unreachable. The route rides the supervisor's environment into the
node program's `entry reach`, which hands it to the hub as `entry_host`. The
door's address is only the load balancer's: a `<name>.cf.example.com` record is
written by the hub only for a person whose home this machine is (#3067's rule).

The address does not exist until the CLB does, so the door goes up in two
passes (OnDelete: nothing restarts until the pod is deleted):

```sh
# 1. the Service alone, to obtain the load balancer's address
python3 extras/managed-node/render.py --image …@sha256:IMAGE_DIGEST --hub https://YOUR-HUB \
  --storage-class YOUR_ENCRYPTED_ESSD_CLASS > /tmp/fleet-linux.json
python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); \
  d["items"]=[i for i in d["items"] if i["metadata"]["name"]=="fleet-linux-entry"]; \
  json.dump(d,open(sys.argv[2],"w"))' /tmp/fleet-linux.json /tmp/fleet-linux-door.json
kubectl apply --dry-run=server -f /tmp/fleet-linux-door.json
kubectl apply -f /tmp/fleet-linux-door.json
kubectl -n fleet-workers get svc fleet-linux-entry -w      # until EXTERNAL-IP is set
# 2. everything, naming that address; then replace the pod (its volume stays)
python3 extras/managed-node/render.py … --entry-host LB_ADDRESS > /tmp/fleet-linux.json
kubectl apply --dry-run=server -f /tmp/fleet-linux.json
kubectl apply -f /tmp/fleet-linux.json
kubectl -n fleet-workers delete pod linux-a          # never --force
kubectl -n fleet-workers wait pod/linux-a --for=condition=Ready --timeout=15m
```

Check it: the machine's `fleet-node-supervisor.py entry reach` (or the node page)
says the hub reached the door at the load balancer, with the host key it
expects; from a computer outside ACK, `ssh -p 22022 -o
PreferredAuthentications=password <login>@LB_ADDRESS` is refused and the login's
registered key lands on its 看台 (BREAK-IT `linux-entry-weak-door`, plus the
`entry-*` rows run against the address). When the door cannot be reached — a
firewall, a CLB outage — the `fleet` client falls through its routes (entry <
tailnet < another direct line < relay, #3067 共同约定 8) to the hub's relay, which
needs nothing from ACK but the node's outward connection.

The login's proxy settings live in root's
`/usr/local/lib/claude-fleet/credsep/fleet.conf`. The default relay is the existing
Singapore endpoint. Bootstrap requests a relay pass using the login's node
token and stores it under its isolated credential store. Reachability probing
selects `relay` when direct provider access is unavailable; configuring a relay
URL alone does not force the route. Use the existing proxy route diagnostics to
verify the actual path before accepting the node.

Claude accounts come from the hub as on a Mac login: the login's settings
(`logins/<login>.env` and the store's `node.env`) carry `CCQUOTA_FLEET_CREDS=1`,
so the machine's node program leases the pool ∩ allowlists for it, files each
token in the shared proxy and writes only the `hub:<label>` marker into the
login's `accounts/` (issue #3211). Every container start re-runs `prepare`,
which adds the line to a store written before it, token untouched. Check it with
`fleet-control-read.sh ready` as the login: `creds` reads `true`.

## Shared services: credential proxy and egress

(issue #3547, EPIC #3500 C2) The cluster runs ONE credential proxy and ONE way
out for every user pod, beside them in `fleet-workers`; upgrading either never
rebuilds a user pod.

| Service | What | Manifests |
|---|---|---|
| `fleet-credproxy:80` | the cluster credential proxy (`ccquota credproxy`): takes a session's hub pass (`fcp-h1.`), asks the hub which account it is bound to, puts that account's short-lived token on the request and forwards it through the Singapore relay. 2 replicas, PDB, rolling `maxUnavailable: 0`, no Ingress | `deploy/k8s/credproxy/fleet-workers` |
| `fleet-egress:3128` | a CONNECT proxy: pod range only, CONNECT only, any public host on any port (#4311) — every resolved address must be public (never the VPC, metadata, loopback, a private range); the LLM endpoints and GitHub through a parent (`FLEET_EGRESS_VIA`), the LLM endpoints never direct (`FLEET_EGRESS_REQUIRE_VIA`). 2 replicas, PDB | `deploy/k8s/egress` |
| network rules | default deny; `fleet/role=user` → kube-dns, the two services, the hub's address | `deploy/k8s/fleet-workers/networkpolicy.yaml` |

`kubectl kustomize deploy/k8s/fleet-workers` renders all three
(`deploy/k8s/credproxy/README.md` «fleet-workers» for the token Secret and the
image pins). flannel enforces no NetworkPolicy, so on this cluster the walls that
hold are the pod's own guard and the egress's source check; the policies are the
same contract for a CNI that enforces them.

A user pod uses them through three render flags:

| Flag | What the node does |
|---|---|
| `--cred-central http://fleet-credproxy.fleet-workers.svc.cluster.local` | every login's root route settings carry `FLEET_CRED_CENTRAL_URL` (its host on `FLEET_CRED_ALLOW_HOSTS`); every login's store and node agent settings say `CCQUOTA_FLEET_CREDS=0`, so the node program leases nothing into the pod; and each start deletes every subscription credential file the volume still holds — each store's `accounts/` tokens, hub-managed Codex `auth.json`, the pool index, the shared proxy's pool (the node token, the relay pass and the hub passes stay: they are the login's identity). The local proxy takes plain `http` for the central route only, and only to a `NAME.NS.svc.cluster.local` name |
| `--egress-proxy http://fleet-egress.fleet-workers.svc.cluster.local:3128` | `/etc/fleet-devnet.env`: `HTTPS_PROXY` / `HTTP_PROXY` (both cases) and `NO_PROXY=localhost,127.0.0.1,::1,.svc,.cluster.local` for every login, the gh wrapper's road when no `--github-proxy` is named; `/etc/gitconfig`: `http.proxy` for every host |
| `--egress-closed` (needs `--egress-proxy`) | the guard's last rule rejects everything else (IPv4 and IPv6): the pod reaches the outside only through its `--egress-allow` destinations |
| `--hub-internal http://ccquota-hub.new-deploy.svc.cluster.local` (user pod, svc run) | `FLEET_HUB_INTERNAL_URL` (#4175): the pod's machine-to-hub calls — the node program's control link and every HTTP call it makes, the pod's machine proxy (the same `fleet-cred-proxy.py serve --shared` a managed machine runs, as the login, its one tenant — no per-login proxy since #4674; its pass renewals, budget, trust check, hub broker) and a session's pass (`fleet-session-cred.sh`) — dial the hub's own Service instead of the public door the egress does not carry (#4112 / #4172: 403). `FLEET_HUB_URL` and node.env's `CCQUOTA_HUB_URL` stay the public address: the hub's identity, what a login is joined to, every link for a person. Only `http(s)://NAME.NS.svc.cluster.local[:PORT]` is taken (anything else = the public URL, as before); plain http inside the cluster carries the node token and passes the way `deploy/k8s/credproxy/fleet-workers` already reaches the hub. The guard cuts the service range: name the hub Service's ClusterIP:80 in `--egress-allow` |
| `--pod-update-hub https://<edge host>` (user pod, `--runtime-owner sidecar`; template key `pod_update_hub`) | `FLEET_POD_UPDATE_HUB` on the `pod-update` sidecar only: it asks this address for stable (`/version?machine=`) and fetches every release from it instead of the hub — a mirror of the hub's `/v1/fleet/release/` route. In `ack-sz` that is the Shenzhen edge, whose release cache sends each artifact across the Global Accelerator once rather than once per pod (aliyun cost plan 3.7). Nothing is trusted for coming from it: `ccquota release fetch` checks the manifest against the pinned release key and every byte against the manifest, so a mirror can withhold a release, never hand over another. The pod's own hub (`FLEET_HUB_URL`, its identity and every other call) is unchanged. Only an https origin (no path) or `http://NAME.NS.svc.cluster.local[:PORT]`; absent = no env, byte for byte |

With `--egress-closed`, name each destination the node itself needs, before the
range cuts: the two Services' ClusterIPs and the hub's address.

```sh
kubectl -n fleet-workers get svc fleet-credproxy fleet-egress -o jsonpath='{range .items[*]}{.spec.clusterIP}{"\n"}{end}'
kubectl -n new-deploy get svc ccquota-hub -o jsonpath='{.spec.clusterIP}'   # HUB_SVC_IP (--hub-internal)
dig +short hub.example.com            # the hub (also the NetworkPolicy's ipBlock)
python3 extras/managed-node/render.py … \
  --cred-central http://fleet-credproxy.fleet-workers.svc.cluster.local \
  --egress-proxy http://fleet-egress.fleet-workers.svc.cluster.local:3128 --egress-closed \
  --egress-allow CREDPROXY_IP:80 --egress-allow EGRESS_IP:3128 --egress-allow HUB_IP:443 \
  --hub-internal http://ccquota-hub.new-deploy.svc.cluster.local --egress-allow HUB_SVC_IP:80 \
  --github-proxy http://fleet-egress.fleet-workers.svc.cluster.local:3128 > /tmp/fleet-linux.json
```

The machine itself must be marked untrusted at the hub
(`fleet-node-trust.sh set linux-a untrusted`): the hub then refuses it any
lease, and every session's route is central (an unreachable hub is `unknown`,
also central — closed, never open).

**Switching linux-a** (the migration's first step): apply the shared layer
→ mark the machine untrusted → render with the flags → `kubectl apply` →
`kubectl -n fleet-workers delete pod linux-a` (never `--force`). A session
that was started before the switch holds a local session credential, not a hub
pass, and gets 403 on the central route until it is reopened (↵ on its recovery
page resumes the same conversation); the pod replace restarts every session
anyway. So the switch goes in a window the people on the machine were told of.
After it, `kubectl -n fleet-workers rollout restart deploy/fleet-credproxy` is a
non-event for a running session.

Check it, in the pod:

```sh
env | grep -i token                                   # nothing (as root in the fleet container and as a login)
python3 -I ~/.claude/fleet/bin/fleet-cred-scan.py scan --no-hub   # routes=0
find /var/db/fleet-cred -name .credentials.json -o -name auth.json   # nothing
curl -sS --noproxy '*' -m3 https://registry.npmjs.org/   # refused (the guard)
curl -sS -o /dev/null -w '%{http_code}\n' https://github.com/   # 200, through fleet-egress
```

BREAK-IT `cred-in-user-pod`.

## Package caches

(issue #3548, EPIC #3500 C3) Installing a package or starting a session's MCP
servers never fetches from the internet at that moment: `deploy/k8s/caches` runs
three read-through caches in `fleet-workers` — `fleet-npm:4873` (Verdaccio,
npmmirror upstream), `fleet-pypi:3141` (devpi, Tsinghua), `fleet-goproxy:3000`
(Athens, goproxy.cn) — each a StatefulSet of two replicas with a disk apiece, a
PDB and `sessionAffinity: ClientIP` (a pod's second install hits the replica its
first one filled). `kubectl kustomize deploy/k8s/fleet-workers` carries them
beside the credential proxy and the egress; `deploy/k8s/caches/README.md` has the
images, the upstreams and the checks.

A user pod uses them with `render.py --cluster-caches` (above). With
`--egress-closed`, add each cache's ClusterIP to `--egress-allow`
(`IP:4873`, `IP:3141`, `IP:3000`) as for the credential proxy. One replica gone
costs nothing but a cold cache; Go falls through to goproxy.cn on any error
(`GOPROXY=…|https://goproxy.cn|direct`).

The image preinstalls the default MCP servers (`conf/agent-defaults`): context7,
playwright and server-github globally through npm, `mcp-server-fetch` as a uv tool
(`/usr/local/bin`). `npx -y <package>` runs the global copy with no registry
round trip; the `@latest` spec (playwright) asks `fleet-npm` once, in the
cluster; `bin/mcp-fetch.sh` runs an installed `mcp-server-fetch` before `uvx`.
A login whose `~/.claude.json` already names other commands keeps them (the
defaults only fill).

The playwright server can start a browser in a pod (BREAK-IT
`pod-browser-cannot-start`). A pod runs as its login with every capability
dropped, so nothing is installed at run time; the image carries the 21 shared
libraries Playwright names for Debian 13's Chromium and three fonts (Liberation,
WenQuanYi Zen Hei for Chinese, Noto Color Emoji), and the build runs
`/usr/local/lib/fleet-devnet/browser-libs.sh`, which asks the linker cache for
each library and fontconfig for a Latin and a Chinese font — run it in a pod to
tell an old image from a browser problem. `/etc/profile.d/fleet-devnet.sh`
exports `PLAYWRIGHT_MCP_BROWSER=chromium` unless the login set one: the server's
default is the Chrome channel, a system package nobody in a pod can install,
while `chromium` is Playwright's own build, which it starts with no sandbox on
Linux (a pod has no user namespaces and no setuid helper) and headless when
there is no `DISPLAY`. Codex forwards the variable by name (`env_vars` in the
default `[mcp_servers.playwright]`; a login whose table predates it adds that
line by hand — the defaults only fill). The browser build is not in the image:
`@latest` moves its revision, so the first use downloads it into
`~/.cache/ms-playwright` on the pod's disk (`npx @playwright/mcp install-browser
chromium`, the command the server's own error names).

Git: fetches from the CI's mirror (`--git-mirror git://git-mirror.arc-runners…`,
«Dev network»); the network rules let a user pod reach `arc-runners` on 9418.

## User pods

(issue #3550, EPIC #3500 C5) Each person gets a pod of their own: their home
disk, tmux, sessions, their keys, a thin node program — and a
ceiling set per person. `render.py --user-pod u-<nonce> --login <name> --uid <n>
--cred-central <url>` renders it instead of the shared node (all four are
required — see «Run as the person» below):

| Object | What |
|---|---|
| `PersistentVolumeClaim u-<nonce>` | the home disk, `ReadWriteOncePod`, sized by the ceiling's `disk` |
| `Service u-<nonce>` | `ClusterIP`, port 22 only — reached through the cluster's one door (C4), never a load balancer of its own |
| `Deployment u-<nonce>` | one replica, `Recreate` (the old pod lets the disk go first); the pod's `hostname` is `u-<nonce>` — the hub's machine name for it, never the person's |

Inside: `FLEET_NODE_PROFILE=user-pod` — the supervisor runs no machine-level loop
(diskguard, memguard, orphans, shared-dirs: they are the cluster's one ops copy)
and no task at all; its one child is the node program. `FLEET_ENTRY=0`: no entry
port. One login, the one the pod was made for: the hub's account op opens it,
any other name is refused (3, `this pod is <login>'s alone`), and a remove is
refused too — the pod goes instead (the provisioner's `destroy-user-pod`). `FLEET_USER_POD=1`: the machine hello lists `CapUserPod`, and the
hub's roster marks the row `user_pod`. No ServiceAccount token. Labels
`fleet/role=user` and `fleet/pod=u-<nonce>`; `fleet/principal` is written by the
provisioner once the pod is ready, never rendered.

What an idle pod is promised: 0.25 core · 1.5 GB. The ceiling is the person's —
the hub setting `fleet.user_pod_limits.<principal>` (`cpu=2,memory=6Gi,disk=50Gi`
by default; the hub stores every key spelled, refuses a value under the idle
request) — and `--limits` takes that same text.

The node's own disk is not the person's to fill (issue #4729): the `fleet`
container asks for 1 GiB of ephemeral-storage and is capped at 8 GiB, `sshd`
64 MiB · 1 GiB, and `/tmp` (tmux's sockets, scratch) is an emptyDir of at most
6 GiB — what a person keeps lives on the home disk. A container that asks for
none is the kubelet's first eviction pick when the shared node runs short, so
a pod that used 1.6 MiB went first, every session with it; past its own cap
only that pod goes. The door (2 GiB · 6 GiB, state 4 GiB · logs 1 GiB) and the
shared services ask for theirs too (BREAK-IT `pod-disk-unasked`). `--limits`:

```sh
python3 extras/managed-node/render.py --image "$IMAGE" --hub "$HUB" --storage-class "$SC" \
  --user-pod u-k3x9q2 --login fleetu7 --uid 10002 --limits 'cpu=2,memory=6Gi,disk=50Gi' \
  --cred-central http://fleet-credproxy.fleet-workers.svc.cluster.local \
  --egress-proxy http://fleet-egress.fleet-workers.svc.cluster.local:3128 | kubectl apply -f -
# move one person's ceiling: only that Deployment rolls
kubectl -n fleet-workers patch deploy u-k3x9q2 --type strategic \
  -p "$(python3 extras/managed-node/render.py --limits-patch --limits 'cpu=4,memory=8Gi')"
```

`--image-patch --image <digest>` prints the patch that moves a running pod onto
another image (its four containers, nothing else — what `roll-user-pod` sends).
`--limits-patch` prints the cpu/memory half only, from the WHOLE value (the keys
it omits are the defaults); a bigger `disk` is a re-render (the claim grows if
the StorageClass allows expansion). The machine join code goes in the Secret
`u-<nonce>-join` (key `machine`), as `fleet-linux-join` does for the shared node.

### Run as the person

(issue #3757, EPIC #3500 C16 · its second half) Nothing in a person's pod runs as
root but sshd's login step: `ps -o user= -e | sort -u` is the login alone in the
`fleet` container, root alone in `sshd` (root and the login while somebody is
logged in).

| Container | Runs as | What |
|---|---|---|
| `egress-guard` (init) | root, NET_ADMIN · NET_RAW | the egress guard's rules, once («Egress guard»), then gone |
| `pod-etc` (init) | 65534 — neither root nor the login | `fleet-node-linux.py pod-etc` from the IMAGE's seed: `/etc/passwd` and `/etc/group` as the image has them plus the login's one line (`<login>:*:<uid>:<uid>::/home/<login>:/bin/zsh`), `/etc/gitconfig` and `/etc/fleet-devnet.env` («Dev network»), sshd's whole config — into an emptyDir both containers mount **read-only**, file by file. A name or number the image already has (root's, sshd's) is refused before a byte is written |
| `fleet` | the login's UID, `runAsNonRoot`, ALL dropped, nothing added, `no_new_privs` | the node: supervisor, node program, the login's own credential proxy, tmux, every session |
| `sshd` | root, only CHOWN · SETUID · SETGID · SYS_CHROOT · KILL · AUDIT_WRITE (Debian's OpenSSH records a pty login through Linux audit and drops the session when the write fails — #4167) | `sshd -D -f` pod-etc's config: port 2222 (the Service's 22 maps to it — no NET_BIND_SERVICE), a host key made at each start (the door never pins one), `UsePAM no`, `PermitRootLogin no`, `AllowUsers <login>`, the door's key alone, then `fleet-entry.sh`. What the person runs over ssh (the 看台, a shell, scp) runs here as the login: it mounts the home and `/tmp` (tmux's sockets) of the `fleet` container, the runtime read-only |

No shared process namespace. The pod's `fsGroup` is the login's: the kubelet hands
the disk over in its group (`OnRootMismatch`).

**The login is fixed when the pod is made** — a spare's `fleetu<N>` (C8: every
fresh pod uses UID 10002, one pod holds one login), a moved person's own name and
number (C10). The cluster ticket's `create-user-pod` carries `login` + `uid`
(`bin/fleet_cluster_ticket.py`, `control.ClusterTicket`); there is no useradd in a
pod.

**What changed against a shared node** (`fleet-node-linux.py` · `pod_own()`,
`FLEET_POD_LOGIN` / `FLEET_POD_UID`):

- `foreground` runs as the login: the PVC lock, `fleet-node-install.sh` (which
  skips the role user, the ssh CA, the root core and the admin seat on a pod —
  `POD`), the resident loop for the one login the disk declares. A disk declaring
  another login stops it.
- `login open` (the hub's create, under the node program — which runs as the
  login, so its commands need no setuid) writes no passwd, no fleetcred store and
  no shared proxy: the node token in the login's own `~/.config/claude-fleet/node.env`
  (`CCQUOTA_FLEET_CREDS=0`), its `fleet.conf` saying `FLEET_CRED_PROXY=1` and
  `FLEET_CRED_CENTRAL_URL=<the cluster proxy>`, then `account adopt` of itself.
  It ends **`credsep: central`** (`control.CredsepCentral`): the pod holds no
  subscription credential, so there is nothing to separate — a pod's readiness is
  `central`, not `separated`. Refused (5) unless the process holds no capability
  and has `no_new_privs` (`pod_privileges`, the kernel's word — not a sudoers read).
- **The runtime is the image's** (`FLEET_NODE_UPDATE_OWNER=image`): the login
  cannot switch it and the pod runs no update task — a new release is a new image,
  and moving a pod onto it is the provisioner's `roll-user-pod` (claude-fleet#4174:
  the four containers' image, by digest, onto the template's `user_pod.image`;
  Recreate, and the pod's sessions come back through restore). The hub sends it
  once stable moves past the runtime a pod's beat names — every idle pod at once,
  at most `fleet.user_pod_roll_concurrency` (4) rolling at a time (a pod counts
  until its runtime reads stable, or 10 minutes), a pod with a session working or
  asking looked at again every 15 s and rolled once idle, a failure asked again
  after an hour and holding back no other pod (`fleet_user_pod_roll.go`;
  `fleet.user_pod_roll=off` stops it). A roll is done only when the pod's runtime
  reads stable: an «already on» answer (the template's image not moved yet — it
  moves ~12 min after stable) books nothing and the cluster is probed again a
  minute later, hourly past two hours (BREAK-IT `pod-roll-before-template`).
  `fleet.user_pod_roll_window` (`"HH-HH"`, UTC hours; `""` = any time) limits when a roll may start — e.g. `09-14` for 02:00–07:00 PDT (task APVZ). The node page's 版本 card says how many
  releases behind a pod is and its last roll. BREAK-IT `user-pod-image-stale`.
  The image's seed is copied to the disk at each start.
- The readiness probe asks for the node program once a login is declared.

### The runtime moved in place: the updater sidecar

`render.py --runtime-owner sidecar` (the provisioner template's
`user_pod.runtime_owner`; on the AWS box `USER_POD_RUNTIME=sidecar` in
`deploy.env`) gives a person's pod the Mac's road to stable — a release switched
in place in about a minute, no image, no pod restart — **without** letting the
login write its own runtime and without root: a THIRD uid owns it.

| Container | Runs as | The runtime (`upd-runtime`) | Its state (`upd-state`) | `/run/fleet-pod-report` |
|---|---|---|---|---|
| `pod-update` (native sidecar) | 497 `fleetupd` — drop ALL, read-only root, no token, join code or home | read-write | read-write | read-only |
| `fleet` | the login | read-only at `/var/lib/fleet-runtime` | read-only | read-write |
| `sshd` | root (its six caps) | read-only | — | — |

- **The sidecar** runs the IMAGE's `bin/fleet-pod-update.py` (never the volume's).
  It seeds an empty volume from the image's seed, then follows the hub's
  `/version` stable — woken by the release push (the node program lists
  `CapRelease` again and touches `<report>/update-now`), else every 60 s. Each
  release is checked against the image's anchor `/etc/fleet-release.pub` through
  the manifest's own key chain (`fleet-release-verify.py`), revoked ids only grow,
  every tree file and artifact by digest; a pod only moves forward (signed `seq`
  required, never below the highest it switched to). Switch = one rename of
  `current`; artifacts land in the content-addressed `tools/` cache, so a
  release that pins the same Claude Code downloads only its tree and ccquota.
  At start and hourly it checks `current` against the signed manifest and puts
  back anything altered (`repaired`) — a full digest read only when the tree's
  stat print (size · mtime · ctime · inode of every entry, `verified.json`, left
  by the last full check / seed / switch / repair) moved, or every
  `FLEET_POD_UPDATE_FULL_EVERY` (7 days, +0–25% per pod); an unchanged `current`
  is not re-read, so a node's cold boot does not re-hash every pod's runtime at
  once (#5813, BREAK-IT `pod-cold-boot-rehash`).
  A seed cut short resumes from what it copied, and a fetch's hard-linked
  artifacts a stamped `current` already holds are not read again (BREAK-IT
  `pod-update-all-at-once`). The `fleet` container's install waits out a hub
  that does not answer (`FLEET_NODE_JOIN_WAIT`, 900 s) instead of exiting into a
  crash loop (BREAK-IT `pod-hub-slow-crashloop`).
  **A tool the pod never runs is never downloaded**: a Codex-only pod
  (`exec_region cn-codex`, which render.py also hands the sidecar as
  `FLEET_EXEC_REGION`) fetches with `ccquota release fetch --pinned --skip claude`,
  copies no claude artifact from the seed, and links `tools/bin/claude` to the
  signed tree's `bin/fleet-claude-refused.sh` — the same one-line refusal as
  `fleet-claude.sh`, exit 1. The signed manifest is checked whole as before; the
  integrity check holds that link; the doctor, the beat and install-apply read
  the tool as «not on this machine», never as broken (BREAK-IT
  `pod-claude-artifact-fetched`). That saves 300–430 MB per release per pod. The
  rule is `bin/fleet_exec_region.py`, fleet-lib.sh's `fleet_agent_refused_here`
  for Python. A pod made before its template carried the region gets the env at
  its next relayout; until then it fetches as before.
  **Plain `codex` there works without a session**: the image's
  `/usr/local/bin/codex` is the release's `bin/pod-agent/codex`, and on a
  Codex-only pod (or one whose `FLEET_POD_BARE_AGENTS` names codex — render.py
  `bare_agents`, the template's `user_pod.bare_agents`: how another person's pod
  opts in) `/etc/profile.d/fleet-devnet.sh` puts that directory first on every
  shell's PATH. `bin/fleet-codex-bare.sh` asks the hub for a pass with the pod's
  node token alone (`fleet-session-cred.sh mint --bare` →
  `POST /v1/fleet/session-cred/pod`: the hub holds it to a person's own pod, their
  active login and the pod's providers — Codex only), runs the release's Codex
  through the proxy's credential-free mirror with `fleet-codex.sh`'s `fleet`
  provider, and revokes the pass at exit; the pod's proxy renews it mid-run. A
  refusal or an unreachable hub is one sentence and exit 1 — never OpenAI's
  sign-in screen. Inside a fleet session, or on any other machine, it runs
  `tools/bin/codex` untouched (BREAK-IT `pod-bare-codex-login-screen`,
  `pod-bare-pass-wrong-machine`, `pod-bare-usage-unattributed`,
  `pod-bare-pass-expired`). The image's link and profile reach a pod with its
  next image roll; the shim itself with the next release. A shell that puts
  `~/.local/bin` first (fleet-login-bootstrap.sh's `~/.zshrc` line, or a
  `~/.zshenv` of the person's own) reaches it too: on such a pod
  `fleet-node-update.py link-account` points the login's `~/.local/bin/codex` at
  the shim instead of the binary (`account_target`, the same rule as
  `fleet_exec_region.bare_agent`; every other machine as before); a session
  still runs the binary, since `fleet-codex.sh` puts `tools/bin` first (BREAK-IT
  `pod-bare-codex-local-bin`).
- **The `fleet` container** never seeds (its entrypoint waits for the sidecar's
  `current`, bounded by `FLEET_NODE_SIDECAR_WAIT`). Its daemon restarts when
  `current` no longer names the release it runs — the container, tmux and every
  session stay, as on a Mac; `pod-follow` points the login's `~/.claude/fleet`
  at `current` and runs the apply once per home-inputs change, and re-runs
  `link-account` each time, so a release that moves the account links
  (`~/.local/bin/codex` → the shim above) reaches them within a minute of the
  switch, not at the container's next start (BREAK-IT
  `pod-switch-account-link-stale`); `pod-report`
  writes the doctor's FAIL rows on the release the daemon *runs* and the
  releases its processes stand on. Old sessions keep what they read at start and
  run hooks from the new tree — the old-session replay that gates every stable.
- **Verify and rollback**: 30 s after a switch the sidecar reads the report; a
  FAIL row the old release lacked, or no report on the new release within
  180 s, puts `current` back to `.prev` and skips that release (6 h, doubling).
  The report is the login's word: a forged FAIL rolls its own pod back one step,
  never further. `fleet doctor --machine`'s `pod-update` row reads the sidecar's
  record (WARN at worst); `kubectl logs <pod> -c pod-update` is its log.
- **Guards**: the provisioner's `off_template` and the admission policy refuse any
  container but `pod-update` mounting the runtime writable, and a `pod-update`
  that is not 497 on a read-only root or mounts anything more. BREAK-IT
  `pod-runtime-*`, `pod-update-*`, `pod-switch-*`, `pod-prune-in-use`,
  `pod-sidecar-no-current`, `pod-updater-compromised`, `pod-image-stale-sidecar`.
- **When it still needs a pod roll**: only when a release changes what the pod
  takes from its image — `conf/pod-image-inputs.list` (the recipe, the root keys,
  the updater's own code, the pod-etc init). The beat's `image.behind` says so,
  and the hub's roll (above) then moves just that pod; a lagging runtime is never
  a reason. A `-<path> <ERE>` line keys a file without the lines it names:
  the Dockerfile's default MCP pins (`ARG MCP_NPM` / `MCP_FETCH_VERSION`, bumped
  weekly by `.github/workflows/mcp-pin.yml`) roll no pod by themselves — they reach
  pods with the next image a real input change builds (BREAK-IT `pod-mcp-pin-rolls`). With the repo variable `NODE_IMAGE_KEY=pod` the train builds a node
  image only for such a release and re-tags stable's otherwise — set it once
  every pod runs the sidecar (an image-owned pod still needs an image per
  release).
- **Moving pods onto it**: set the template's owner; each existing pod is laid
  out again at its next `roll-user-pod` (the provisioner renders it for its own
  login, number, placement and ceiling — one Recreate, sessions back through
  restore); its old login-owned `/var/db/fleet-node/runtime` goes once nothing
  stands on it. Back: set `image`, the next roll takes the sidecar away.
  Template with no owner: everything above is off, byte for byte.

An image older than this change has no `pod-etc`: the init fails and the pod never
starts — render a user pod only with an image built after it. A user pod that ran
as root (before #3757) is not converted in place: its disk's files are root's;
move the person (C10) onto a new one.

BREAK-IT `root-in-user-pod`: the template, the provisioner's guard and pod-etc on
this machine (`bin/fleet-break-it-cluster-selftest.sh`); the pod running on kind —
`id` / `ps` in both containers, `/etc/passwd` read-only, a real ssh login with the
door's key landing as the login and root's refused
(`deploy/k8s/provisioner/kind-drill.sh`); the install and `login open` as a real
non-root uid with no capability on a Linux runner (`extras/managed-node/smoke.py`).


On k3s (v1.36, the AWS box) the first pod laid out this way came up as on kind:
the `upd-runtime` / `upd-state` subPath directories are made setgid for the pod's
`fsGroup` and the sidecar (uid 497) writes them; the login's `touch` into
`/var/lib/fleet-runtime/current/bin` and its `ln -sfn` on `current` both get
«Read-only file system», and `/proc/mounts` lists the runtime `ro`.
### The pod channel: a new release reaches pods slowly, in waves

The sidecar switches to whatever `/version?machine=<pod>` calls `stable`. When
the hub handed every pod the global stable, each move switched every pod of a
node within a minute (2026-12-03: ~40 pods on one 4-vCPU node, load 250–330,
starved pods missing their 180 s health report and rolling back, ~30 GB of disk
per release). The sidecar is unchanged; the hub's answer is
(`tokenledger/hub/api/fleet_pod_channel.go`, BREAK-IT `pod-every-stable-at-once`):

- **Channel.** A requester that is a person's pod (`u-<nonce>`) is answered the
  pod channel's release; every other machine and client gets the global stable
  exactly as before. The channel follows the global stable (what followers are
  handed — a release still with its canary is not) but moves at most every
  `fleet.pod_channel_every` hours (default 6). `fleet.pod_channel` is `auto`
  (default), `hold` (stays where it is) or a release's 40-hex sha (pinned there
  at once — refused unless this hub has published it). The channel's sha, the
  one before it and when it moved are one record in the settings table
  (`fleet.pod_channel_state`), so both replicas answer alike; the release store
  keeps both releases.
- **Waves.** When the channel moves A → B a pod is answered B only once
  admitted, else the release it runs (A, or older if it lagged). Admission is
  computed on the alerts-leader replica's tick (15 s) and written into the
  record; `/version` only reads it. First ONE canary — an idle pod whose node
  is heard, never one with sessions working; nobody else until the canary reads
  B and its node is heard again (or it has read B for 10 minutes). A canary not
  on B within 15 minutes stops the wave: the operator is told once, everyone
  else stays where they are until the channel moves again. Then at most
  `fleet.pod_switch_slots` (default 2) pods per cluster node switching at once
  — fleet-ops reports each pod's `spec.nodeName` with its reading; a pod holds
  its slot until it reads B, or for 15 minutes (it stays admitted). Idle pods
  before ones with work running, pods on no known node last. A pod asleep or
  waking is answered B at once and takes no slot (it starts anyway).
- **Never mid-work** (BREAK-IT `pod-switched-mid-task`). A pod whose activity
  reads working — a session mid-turn, a person's
  input within `fleet.pod_active_input_minutes` (default 15), the hub's
  inventory naming live work, or a heard pod that sends no census (unless its
  inventory holds no agent session at all) — is admitted neither as canary nor
  in a wave until it reads idle; the view marks it `held: working` with
  `held_since`. **A person merely attached is not work** (BREAK-IT
  `pod-held-by-idle-viewer`: a view left open held a pod off every release for
  hours). Input is the census's `park_metrics.last_input`
  (`fleet_control.pod_people`): the newest tmux `client_activity` of a person's
  client — tmux moves it on a key or mouse event from that client and at its
  attach, never on a pane's output, a redraw, `send-keys` or a command — and
  the newest window `@park_input_at`, stamped when a person's message is handed
  to a session (`fleet_session_gate.py say`). A session counted working only
  because a person's client shows its window (`idle_reasons.watched`) is not a
  turn. Nor is one counted only for a background job beside an ended turn
  (`idle_reasons.background`, e.g. a Codex background terminal left open):
  the switch keeps the container, tmux and every session's processes, so the
  job runs on (BREAK-IT `pod-held-by-background-job`); sleep still counts it,
  since scaling to 0 would kill it. A 只协调 login (`compute_off`) runs no
  session and sends no census; it no longer blanks its machine's census. A pod on a release from before `last_input` is read as before: any
  attached person is work. The canary is a pod not working, one nobody is
  attached to first.
  What a switch does to a person attached: the container, its tmux server and
  every session stay (`pod-switch-keeps-sessions`), but the supervisor stops
  all its children before the loop starts the new one — the node program
  among them, and with it every relayed ssh into the pod (the hub's relay ends
  in the node program, `node_ssh_relay.go`) and every browser terminal relay
  (`node_term_relay.go`). A thin client's view drops and comes back by itself
  (its reconnect page, 1 · 2 · 4 · 8 s) onto the same 看台, which the server
  kept; a peer window on another machine riding a link into the pod shows
  「到 … 的连接断了，等它回来…」 and re-attaches on `@peer_cur` once the
  link is rebuilt. Outward links the pod's own peerlink keeper holds survive
  it (their ssh masters run in their own session; the next keeper adopts them).
  Past `fleet.pod_switch_wait_max` hours (default 6, `0` = no cap) since the
  channel moved it is admitted anyway, with one log line. An admitted pod that
  turns busy before it reached B keeps its admission (its sidecar may already
  be staging) and, while it works, keeps its node's slot past the 15 minutes
  (at most the cap), so no new pod of that node starts meanwhile.
- **Never backwards.** A pod already on a later release than the channel (a
  newer image's seed, a pin to an older release) is answered what it runs — the
  sidecar refuses an older release and would fetch it again every minute. A pod
  the hub has no runtime reading of yet is answered the global stable.
- **Off.** `fleet.pod_channel_every=0` with `fleet.pod_channel=auto`: no record,
  every pod follows stable at once, byte for byte as before.
- **Looking.** `GET /v1/fleet/pod-channel` (admin): the channel (sha, previous,
  moved_at, next_move_at, mode), the wave (target, canary and its state, slots,
  admitted / switched / waiting / held) and each pod (node, the release it runs,
  on-target · admitted · waiting · asleep · ahead). The hub log says one line on
  each channel move and each wave step (`fleet: pod channel …`).
- The sidecar's own spread (`FLEET_POD_UPDATE_SPREAD`, each pod waits its share
  of 900 s after first seeing a new target) still applies after admission. The
  hub computes the same share (`podSpreadShare`, at the 900 s default) and
  takes the canary — and, among equal pods, each wave — soonest-starting first,
  so the canary's 15-minute clock is not eaten by its own wait; a pod whose
  share runs past its slot's 15 minutes frees the slot and still switches.

### Asleep when nobody works there

(issue #5794) A person's pod is scaled to 0 when nobody works on it and comes back
when somebody needs it. The cluster's free room goes to the people who are working.
It is **off by default**: hub setting `fleet.user_pod_sleep` (`off` / `on`).

**Asleep.** The alerts-leader hub replica (`PodSleepTick`, `fleet_user_pod_sleep.go`)
puts a claimed `u-<nonce>` pod to sleep only when all of these have held for
`fleet.user_pod_sleep_idle` minutes (default 30):

- its endpoint is online and heard within 3 minutes;
- 0 sessions are working (`park_metrics.sessions_working`);
- 0 people are there (`park_metrics.viewers`; a pod sends it with
  `FLEET_USER_POD=1` — «Who is there» below);
- no heavy job is running;
- no schedule homed there runs within 10 minutes;
- it is not being rolled.

The hub first marks the row `sleep=asleep` in `fleet_cluster_pods`, then sends
fleet-ops a `sleep-user-pod` ticket. The provisioner sends one merge-patch,
`spec.replicas: 0`, and nothing else. If the ticket fails, the mark is undone and
the pod is asked about again an hour later. A spare pod or a pod being rolled
never sleeps, and neither does a person with `fleet.user_pod_sleep.<principal>=off`.

**Who is there** (`park_metrics.viewers`, read on the pod by `fleet_control.py`).
Two kinds of people count, and either one holds the pod awake:

- **A 看台**: a person's tmux client on the login's fleet server
  (`fleet_clients.person_clients`; the fleet's own resident control client is
  nobody). It counts for as long as it is attached.
- **A plain ssh shell or command** (2026-12-23): `ssh` with `LC_FLEET_ENTRY=shell`
  (what the stock-ssh `fleet-<machine>` stanza sets) and `claude` / `codex` typed
  there, `ssh -T`, or `ssh <pod> <command>` — scp, rsync and sftp too. These run
  in the pod's `sshd` container, which shares the home and `/tmp` with the `fleet`
  container but not its processes or terminals, so the census cannot look at
  them. `bin/fleet-entry.sh` therefore starts a small keeper beside each such
  session (on a pod only: the pod sshd's `SetEnv FLEET_USER_POD=1`), which leaves
  one record on the shared home, `$FLEET_CONF_DIR/shells/<start>-<pid>` — a JSON
  line with `kind` (`shell` | `command`), `start`, `at` (when it was written),
  `active` (the session's last activity) and `every` (the keeper's period) —
  rewritten every 60 s and removed when the session ends.
  - With a terminal, *activity* is the newer of the terminal's last input (the
    tty's atime) and last output (its mtime): a shell where an agent is printing
    is active, a prompt nobody touches goes stale. Linux moves both in steps of
    8 s. With no terminal, a command is active for as long as it runs.
  - The census counts a record that is fresh (written within 3 of its own
    periods) and active within the last 5 minutes
    (`FLEET_POD_SHELL_ACTIVE_SECS`, default 300, in the node's environment; `0` =
    shells are never counted). The window is short on purpose: the hub's own
    clock (`fleet.user_pod_sleep_idle`) does the waiting and starts again every
    time a shell counts — so a pod sleeps about 35 minutes after the last
    keystroke or output at its last shell.
  - A stale record (its keeper was killed, the pod restarted) is ignored and
    removed by the census. The shells are the login's, not a fleet's: they are
    counted once, with the first fleet of the login's inventory.
  - Not changed: a shell does not move `last_input` (a release switch keeps
    every process, so it need not wait for a shell) and adds no row to the
    session list; while tmux is down or its clients cannot be read the pod says
    no `viewers` at all, as before — unknown, which never sleeps.

  **What still does not count:** a process left running after its ssh session
  ended (`nohup`, `disown`, `setsid`: its keeper ends with the session); a
  foreground job that neither prints nor reads for longer than the window plus
  the hub's idle minutes (a silent 40-minute build with nobody typing); a
  login with no fleet at all (the node then sends no per-fleet census to add the
  shells to). Run long unattended work as a fleet session — a session working
  holds the pod by itself. BREAK-IT `pod-sleep-under-ssh-shell`.

**The cluster autoscaler never takes an awake pod** (2026-12-13). Every person's
pod carries `cluster-autoscaler.kubernetes.io/safe-to-evict: "false"`
(`render.py` `USER_POD_ANNOTATIONS`), so a node autoscaler does not drain a node
holding one "for node scale down". Sleeping is not an eviction: `replicas: 0`
deletes the pod through its ReplicaSet, and a node holding only sleeping pods'
nothing scales down as before. A pod made before this gets the annotation with
its next roll (`user_pod_image_patch`), `set-limits` (`user_pod_limits_patch`)
or relayout — the restart it was having anyway; nothing restarts a pod just to
add it (BREAK-IT `pod-autoscaler-evicts`).

**On demand** (2026-12-03, the operator's policy: a pod runs only while there is
work). `fleet.user_pod_sleep_idle` goes down to 1 minute, so a pod sleeps as soon
as its work ends. A pod the hub has not heard from at all for 15 minutes
(`podSilentSleep`: it never came up, or it crash-loops), with no live work booked
and not being rolled, sleeps too. Before this it held its node forever. A waking
pod is never judged this way.

While a pod sleeps:

- it is neither retired as gone (`cluster-pod-gone-held` above) nor alerted
  `node_lost`;
- it is not rolled; once it is awake it is rolled as before;
- its endpoints, token, home PVC and join Secret all stay. Waking is a Recreate,
  and its sessions come back through `fleet-restore --auto`, as after a roll.

**Wake.** Each of these sends `wake-user-pod` (`replicas: 1`) and marks the row
`waking`:

- **The door:** `/v1/fleet/home` answers 503 `{"code":"waking"}`.
  `bin/fleet-connect.py` says 「正在唤醒你的机器（约 30 秒）」 and asks again every
  3 s, for up to 180 s (`FLEET_CONNECT_WAKE_SECS`). The door's own jump audit
  wakes it too.
- **A dispatch:** `pickNode` answers fault `WAKING` (503) before anything is
  journalled, so the client's retry is the queue: `fleet-client-place.sh` asks
  again for up to 180 s (`FLEET_CLIENT_PLACE_WAKE`).
- **A schedule:** 3 minutes before its next run, and when it is installed with no
  machine awake.
- **By hand:** `POST /v1/fleet/user-pods/wake` (a person wakes only their own pods;
  the operator may add `?principal=`).

The wake ticket is sent again every minute until the pod's beat returns. Past
`fleet.user_pod_wake_alert` minutes (default 3), the person's answer turns into
「集群已满，你的机器正在排队启动，已通知管理员」 and the operator is notified once.
The pod is waiting in Pending; adding room is #5793's.

**Priority.** render.py `--priority-class fleet-user-keep` (template
`user_pod.priority_class`) gives a person's pod the PriorityClass `fleet-user-keep`
(1000, `preemptionPolicy: Never`, `deploy/k8s/overlays/aws-k3s/priorityclasses.yaml`):

- a waking pod goes ahead of throwaway Jobs in the queue but evicts nobody;
- the provisioner and the admission policy refuse any other class on a person's
  pod, and more than 1 replica;
- `relayout` keeps the class a pod already has when the template names none.

**What the operator reads.** `GET /v1/fleet/user-pods/sleep` (admin) returns:

- each pod's state;
- pods awake / total;
- wake latency p50 / p95 over the last 7 days.

BREAK-IT `pod-sleep-mistaken`.

### Moving a person onto their own pod

(issue #3554, EPIC #3500 C10) A person who lives on the shared node moves to a pod
of their own with their name, number, home and sessions as they were, and one
interruption: `bin/fleet-move-to-pod.sh <phase> <login> --principal gh:<n> -- <render.py args>`,
run by someone holding the cluster (KUBECONFIG) and the hub's operator token
(`CCQUOTA_VIEWER_TOKEN`). Each phase can be run again; `all` runs check → verify.

| Phase | What | The person |
|---|---|---|
| `check` | the source's declaration (UID, op), home size, pinned sessions, attached clients | — |
| `prepare` | the pod's disk + Service (render.py with the login's OWN UID), a machine join code from the hub straight into `u-<nonce>-join` on kubectl's stdin, and a seeder pod on the disk (the login's UID, no capability, no token) | — |
| `stop` | refused while any client is attached; `fleet-node-linux.py login stop <login>` on the source: snapshot save, `account forget`, every process of the UID stopped — the home, the declaration and the credential store stay. Never `fleet-down`: a fleet marked down (`restore.down`) is one the snapshot restore skips | **the interruption starts** |
| `copy` | the home pod to pod, never through the operator's machine (387 MB through the API server across the Pacific broke 4 runs in 4): the source's egress guard rejects pod addresses, so the seeder pulls — the source listens once on its pod IP for a connection that first sends a one-time token (in the script on kubectl's stdin), both tars run detached and leave their exit codes in files the phase polls; a rerun starts from an empty directory. Numeric owners, without `.codex/tmp` and the proxy's throwaway Codex homes (links into the source's runtime); then `node.env` (a link into the shared node's credential store — `env_read`'s O_NOFOLLOW would refuse it), `node.pub.env` and `credsep.json` cleared, as a fresh pod has none; file counts compared | |
| `start` | the seeder goes, the Deployment is applied, Ready waited for | |
| `open` | `fleet hub accounts assign <p> --host u-<nonce> --login <login> --own-name`: the node program's create → `pod_login_open` (its own token, `credsep: central`); a digit-leading login is created as the person's existing one while the source row is still active. First the source's subscription allow-list (the hub's cred-policy, scope node — `fleet-cred-policy.sh`, not a hub setting) is copied to `u-<nonce>` (the pod's endpoint enrolls by that hostname) with `set --force` and read back — before the login exists, since a machine with no key is open to every subscription; a source with no list is refused (3) unless `--allow-list-none` | |
| `home` | `PUT /v1/fleet/entry/home?principal=…` → the door's table and the person's name follow | **ends** |
| `verify` | every session the source pinned is a window (`@fleet_id`) on the pod | — |
| `retire` | after acceptance only: `fleet hub accounts remove <p> --host <source> --delete` (the source archives the home in its attic; the source's disk is a retain class) | — |

The timeline (`<UTC> <phase> <word>`, `~/.local/state/fleet-move-to-pod/<login>/timeline`)
is what the issue records. Back out before `home`: the `login open` line `stop`
printed (`FLEET_LOGIN_OP_ID=<op>`) brings the login back on the source; delete the
`u-<nonce>` objects. Run it on a drill login first. `fleet-move-to-pod-selftest.sh`.

## The door

(issue #3549, EPIC #3500 C4; the jump alone since T647) The cluster has ONE
public way in for everyone whose home is their own pod: the door. A person's
`fleet connect` goes through it to their own pod — the door only lets the tunnel
through, the login happens on the pod. `render.py --door` renders it:

| Object | What |
|---|---|
| `Service fleet-door` | `LoadBalancer`, 22022 alone, `externalTrafficPolicy: Local` (the client's own address for `PerSourcePenalties` and the record) |
| `Deployment fleet-door` | 2 replicas of the image with `FLEET_NODE_PROFILE=door`: no disk, no login, no node program, no Kubernetes token — the supervisor with its entry child in **door mode** |

**The listener can be `ccquota door` instead of OpenSSH** (A5SQ, design
docs/dev/DOOR-SIMPLIFY.md §5): `render.py --door --door-server ccquota` adds
`FLEET_DOOR_SERVER=ccquota`, and the supervisor's entry child runs
`<runtime>/bin/ccquota door` (its host key, machine.env, `--namespace`, an audit
line per login in `<log>/door-audit.ndjson`) — one address for everyone, each
person taken to their own home by username and key, with the pods' jump below
carried on the same port by the same rules (`agent/door`). Unset, or no ccquota
in the runtime: the listener is OpenSSH, byte for byte as before. Switching is a
door rollout only (no pod changes); going back is the same flag off.

**A second door away from the hub** (JXBE, the US door): the same `ccquota door`
can run on a small machine of its own (a systemd unit, the cluster door's
Secret copied — the same host key, the same token, so the hub and the person's
phone see one door) and the one address resolves by region (DNSPod 境外 line →
that machine). Its hop home would still cross to the hub's region, so it adds
`--relay-listen :22443 --relay-url ws://<its address>:22443/relay`
(`FLEET_DOOR_RELAY_LISTEN` / `FLEET_DOOR_RELAY_URL`): every stream home offers
that listener, and a home whose agent lists `CapRelayVia` is asked
(`SSHRelayOpen.URL`) to dial its data half there — the session's bytes go
phone → door → home, the hub only signs the hop's certificate. The agent sends
only the relay's one-time secret, never its token; the stream carries the
door's SSH login, which the door pins and the home admits only with the door
session certificate. A home that does not dial back within 8 s is taken through
the hub as before; the audit line says `via` door / hub (BREAK-IT
`door-via-unreachable`). No flags = byte for byte as before. The same door carries
browser terminals (XX79, docs/dev/WEB-TERMINAL.md «走最近的门»): `--browser-listen :443
--browser-cert <fullchain> --browser-key <key> --door-id us [--browser-origin https://<console>]`
(`FLEET_DOOR_BROWSER_LISTEN` / `_CERT` / `_KEY` / `_ORIGIN`, `FLEET_DOOR_ID`) serves
`/v1/door/pipe` and `/healthz` over TLS, and the hub's `fleet.term_doors` names it. Give it the
relay's own address (`--browser-listen :22443 --relay-listen :22443`) and one port carries
both: a TLS ClientHello goes to the browser listener, anything else to the homes' relay
(`door.SplitTLS`) — the US door's firewall opens only 22022 and 22443. The pods' jump does
not work there (no cluster DNS): a pod's route names the cluster door's own
address (`CCQUOTA_FLEET_NODE_ROUTES`), never the shared name.

Door mode is the entry port (#3070) with these changes
(`fleet-node-supervisor.py`, `FLEET_DOOR=1`):

- its table is `GET /v1/node/entry-routes` — every person whose home is a pod
  `u-<nonce>`: the login, that person's own keys, and the pod's Service. Only a
  machine the hub setting `fleet.door` names reads it (403 for any other, 404 with
  no setting). A login two pods claim is in neither row: the door never guesses.
  The door pulls it every `FLEET_ENTRY_EVERY` (15 s in door mode) — it has no node
  program to hear the push;
- ONE account, the jump: the door image carries `fleet-jump` (uid 498, `*`,
  `/usr/sbin/nologin`; never a useradd at run time), and it is the config's whole
  `AllowUsers`. The door makes no account per person, writes no `keys/<login>`
  and holds no key into any pod (T647 removed them with `bin/fleet-door.sh`);
- an empty table (nobody's home is a pod yet — the first deploy) still listens:
  its probes are tcp on 22022 and the jump account is always there, so the config
  stays and nobody gets through until the first route comes (issue #3554); a door
  without the jump account (an older image) writes no config at all;
- its sshd ends with a `Match User fleet-jump` block: no session (`ForceCommand
  /usr/bin/false`, `PermitTTY no`), local forwarding only, and
  `AuthorizedKeysCommand bin/fleet-door-keys.py` (as `nobody`) answering each key
  in the door's book with
  `restrict,port-forwarding,permitopen="u-<nonce>.<ns>.svc.cluster.local:22"` — a
  tunnel to its owner's own pod and nowhere else (a person's second pod, #3562:
  one permitopen each). The keys it reads are `entry/jump-keys/<login>` (0644,
  every routed login's) and `state.json`'s `jump` section; the arrival is logged
  as kind `jump` with the person's login and the pod.

The login itself happens once, on the pod's sshd, with the person's own key:
`fleet-node-linux.py`'s `PodKeys` pulls `/v1/node/entry-keys?jump=1` with the
pod's own token every minute (the in-cluster hub when `FLEET_HUB_INTERNAL_URL` is
set) into `ssh/authorized_keys` on the node disk, and `pod_sshd_text` takes on
every address that file and a certificate of the hub's user CA naming the login
(the relay's, #4149) — no door key, no `FLEET_DOOR_*` environment; every arrival
is `bin/fleet-entry.sh` (no command on a terminal is the 看台), whose record sees
the person's own key through `ExposeAuthInfo`. The network rules let only the door
reach a pod's 22 (`deploy/k8s/fleet-workers/networkpolicy.yaml`: `user-in`,
`door-in`, `door-out`).

The hub offers it only while both said so lately (`jumpFresh`, 10 min): the door's
pull carries `?jump=1&ns=<ns>` once its jump block is in its config, the pod's
pull carries `?jump=1`. Then a pod's `entry` routes carry `jump` · `target` ·
`target_port`, and the machine `target_host_keys` (the pod's own host keys, from its heartbeat),
and `fleet connect` runs `ssh -o ProxyCommand='ssh -W %h:%p -l fleet-jump <door>'
<login>@<target>` — the door's key under `fleet-<pod>`, the pod's under
`fleet-<pod>-pod`, never TOFU. It is a pod's ONLY entry route (T643): until both
said so the pod gets none (the hub logs `door jump to … not offered: <why>`), and
the console shows no `ssh://` code for a pod home. The console's 设备 shows the
copyable line for a phone's Jump host or a bare ssh (`EntryDoor.jump`):
`ssh -J fleet-jump@<name>.<zone>:22022 <login>@u-<nonce>.<ns>.svc.cluster.local`.
BREAK-IT `door-wrong-pod` · `door-jump-other-pod` · `door-jump-shell` ·
`door-jump-unlisted` · `pod-foreign-key` drill it on real sshds.

DNS: a person whose home is a pod gets the door's address — the hub's entry-dns
loop points `<name>.cf` at the first door the outside can reach (`entry reach`,
as any home). Every arrival is the door sshd's own log line, sent to the hub as the
entry's record (`POST /v1/node/entry-audit`).

**Pods in two clusters** (task P0D4): a door reaches only its own cluster's pods
(it dials `u-<nonce>.<ns>.svc.cluster.local`), so the operator names each door's
cluster on the hub — `fleet.door_cluster.<door>=<cluster>` — and a pod goes
through a door of the cluster its `fleet_cluster_pods` row names (BREAK-IT
`door-wrong-cluster`). **Each such door's own address**: when the doors share one
region-resolved name (`fleet.door_address`) and one host key, the hub's reach
check resolves that name where the HUB stands and cannot tell which door
answered — the route it hands a person abroad can land on the other cluster's
door (「your pod does not answer」, BREAK-IT `door-geodns-wrong-cluster`). Write
where that one door answers from outside:

```sh
fleet hub set fleet.door_address.fleet-door-b <door-b public host>[:<port>]   # port defaults to 22022
```

Set, a pod behind that door gets it as its one `entry` route (the jump account,
target and host keys unchanged), the console's jump line and public port follow,
and it stands even when the hub cannot dial the door itself (the door's 15 s pull
— the jump word — is its liveness). The person's DNS name is not changed. Unset
(or `""`) ⇒ the door's reach rows, byte for byte as before; only that door's pods
move. Like the cluster, it is the operator's word, never the door's own report.

Setting it up (once):

```sh
NS=fleet-workers
ssh-keygen -q -t ed25519 -N '' -C fleet-door-host -f door-host
# the door's node token: a join code for a machine named fleet-door, redeemed as root
TOKEN=$(curl -fsS -X POST "$HUB/v1/node/join" -H 'Content-Type: application/json' \
  -d '{"code":"<码>","hostname":"fleet-door","os_user":"root"}' | python3 -c 'import json,sys; print(json.load(sys.stdin)["token"])')
kubectl -n $NS create secret generic fleet-door --from-file=host_ed25519_key=door-host \
  --from-literal=token="$TOKEN"
unset TOKEN; rm -f door-host                # the Secret is the only copy
# the hub: this machine is the door
curl -fsS -X PUT "$HUB/v1/fleet/settings" -H "Authorization: Bearer $ADMIN" \
  -d '{"key":"fleet.door","value":"fleet-door"}'
python3 extras/managed-node/render.py --door --image "$IMAGE" --hub "$HUB" | kubectl apply -f -
```

**Removing the old road from a cluster that still has it** (T647 — in this order,
the door first): roll the door onto an image with this release
(`kubectl -n $NS set image deploy/fleet-door door=<image>` or the render above),
and check it holds the jump alone —
`kubectl -n $NS exec deploy/fleet-door -- sshd -T -f /var/db/fleet-node/entry/sshd_config | grep -iE 'allowusers|acceptenv'`
names `fleet-jump` and no `FLEET_DOOR_*`. Only then take the door's key to the
pods out of its Secret and delete the pods' copy:

```sh
kubectl -n $NS patch secret fleet-door --type json -p '[{"op":"remove","path":"/data/id_ed25519"}]'
kubectl -n $NS delete secret fleet-door-pub   # the pods mounted it optional: nothing restarts
```

A pod re-rendered from this release no longer mounts `fleet-door-pub` at all; one
rendered before keeps an empty optional mount until its next render.

## Cluster permissions

(issue #3558, EPIC #3500 C16 · 共同约定 2) Every service in fleet-workers has
exactly the permission it needs — for almost all of them, none:

| Account | Who runs as it | Kubernetes |
|---|---|---|
| `fleet-user` | a person's pod (`render.py --user-pod`) | none, no token |
| `fleet-job` | a throwaway Job (`render.py --job`) | none, no token |
| `fleet-door` · `fleet-linux` | the door · the shared node | none, no token |
| `fleet-credproxy` · `fleet-egress` · `fleet-npm` · `fleet-pypi` · `fleet-goproxy` | the shared services | none, no token |
| `fleet-ops` | the central patrol (`render.py --ops`, «fleet-ops» below, #3734) | read: pods and their metrics, Jobs and their logs |
| `fleet-provisioner` | `bin/fleet-provisioner.py` | write — Deployments · Jobs · Services · PVCs in fleet-workers, held to the template |

Each account AND each pod says `automountServiceAccountToken: false`
(`deploy/k8s/fleet-workers/serviceaccounts.yaml`; render.py's templates carry it
and the account's name). A user pod's egress guard already rejects the service
and pod ranges, so the API server is not even reachable from it.

The provisioner is never connected to the hub. fleet-ops hands it what the hub
sent, and it acts only on a **cluster ticket**: the hub's account key (C15's)
under the domain `fleet-cluster-ticket-v1`, `c1.<payload>.<sig>`, for this
cluster, five minutes, its nonce spent once in the ConfigMap
`fleet-provisioner-nonces` before anything is done. The ops are typed —
`create-user-pod {pod, limits, login, uid}` · `destroy-user-pod {pod}` · `set-limits {pod,
limits}` · `create-job {pod, repo, ref}` — never a manifest: it renders render.py's
template itself, checks it (`off_template`), and the API server checks it again
with the `ValidatingAdmissionPolicy` `fleet-provisioner-template` (`deploy/k8s/provisioner/policy.yaml`):
images by digest, no privilege or escalation, ALL caps dropped and only the user
pod's own added, no host namespaces, no hostPath or projected volume, no token,
the fixed account, ClusterIP Services, fleet-workers only, and only objects
labelled `fleet/role: user|job` — before and after a change. A destroy checks all
three objects are the pod's before it deletes any.

A Job (`render.py --job`, C7 runs things in it): the image by digest, `runAsNonRoot`
(uid 10001), ALL caps dropped, a read-only root with `/work` and `/tmp` as
emptyDirs, no token, no home disk; named `job-<nonce[:12]>` so a replayed create
is AlreadyExists; labelled `fleet/owner` (never `fleet/pod`, which the owner's
Service selects); the network rules let it reach DNS, the package caches and the
CI git mirror only.

A person's pod is root only in sshd's login step (#3757, «Run as the person»): the
policy and `off_template` let only a container named `sshd` (CHOWN · SETUID ·
SETGID · SYS_CHROOT · KILL · AUDIT_WRITE) and the `egress-guard` init (NET_ADMIN · NET_RAW) add a
capability, and every other container of a Deployment must say `runAsNonRoot` and
a `runAsUser` that is not 0.

`deploy/k8s/provisioner/README.md` applies it. BREAK-IT `sa-token-in-user-pod`
and `provisioner-off-template` drill both halves — on this machine
(`bin/fleet-break-it-cluster-selftest.sh`) and on kind, with every account's
`kubectl auth can-i --list` on the run's summary page
(`.github/workflows/cluster-perms.yml`).

## fleet-ops

(issue #3734, EPIC #3500 C1's cloud half) A cluster has ONE fleet-ops — the
managed-node image's own `ccquota` run as a plain agent (no boot, no supervisor,
not root, no disk), one replica. It is the cluster's link to the hub
(`cluster_ops`): it carries the provisioner's tickets (Spare pods), reads Jobs
back (Throwaway Jobs) and patrols — every 15 s it reads each running user pod's
`fleet` container from `metrics.k8s.io` against that container's own limits and
sends the readings up the link. Of the node task table's `machine` rows
(`conf/node-tasks.tsv`) only `machine-reading` has a meaning for a cluster, and
this is it, per pod: a pod's reading is its own cgroup's, never the host's
`/proc` (#3542, #3733) — memory used of its memory limit (`mem_probe`
`<level> <free%> 0 0`, `mem_total_mb` = the limit), CPU used of its CPU limit
(`load_per_core`); a pod with no limit gets that half empty and its login probes
for itself.

The hub keeps a reading only from a link whose hello listed `cluster_ops`, only
for a pod `fleet_cluster_pods` puts in THAT cluster (the link's hostname) and
still stands, and only digits, dots and spaces; it stores the last one per pod
(`fleet_cluster_readings`, so a pod linked to the other replica gets it on its
next beat) and pushes it as `cluster_reading` to that pod's login — a non-root
agent with `FLEET_USER_POD=1` lists the capability and writes
`$FLEET_CONF_DIR/cluster/machine.json`, the file `fleet_machine_reading`
(bin/fleet-lib.sh) reads first, in `fleet-machine-tasks.py`'s shape; install-apply
writes `FLEET_MACHINE_TASKS=off` for a user pod's login. A pod the hub did not
make (moved in by hand, `fleet-move-to-pod.sh`) gets no reading and probes for
itself, as before. BREAK-IT `cluster-reading-wrong-pod`.

The same message lists every user pod standing in the cluster
(`listed` · `present`: every pod object labelled `fleet/role=user`, whatever its
phase — issue #4887). A pod whose Deployment is deleted or scaled to 0 drops off
that list, and once its cluster has not named it for 30 minutes (a gap of more
than 5 minutes in the lists starts the clock again) and none of its endpoints is
connected or has beaten in that time, the hub retires them as the machines
page's 「移除」 does — `node_revoke` audited actor `system`, reason
`cluster pod gone/scaled to 0` — and tells the operator which pod and which login.
Nothing in the cluster is touched (no destroy, the home PVC stays); scaled back
to 1 the pod joins again with a fresh machine join code in its `u-<nonce>-join`
Secret. Only pods: a machine not named `u-<nonce>` is never retired here, and a
pod the hub never made counts only while one cluster is listing. Hub setting
`fleet.cluster_pod_retire` (`on`) turns it off (`fleet_cluster_pod_gone.go`);
an older fleet-ops sends no list and nothing is retired. BREAK-IT `cluster-pod-gone-held`.
A pod the hub put to sleep (`fleet.user_pod_sleep`, «Asleep when nobody works
there» above) is off the list on purpose and is never counted here.

Beside that list it names every user pod the scheduler left unplaced
(`unschedulable`: phase Pending, `PodScheduled` False with reason Unschedulable —
what ran out, `cpu` / `memory` / `other`, and since when; issue #5793). One
waiting past 5 minutes raises **`cluster_full`** on that cluster through the
alerts every admin hears; its detail names the pods and stays current, and it
clears once nothing has waited that long. While it is open the hub starts no
new spare pod there and rolls no pod there (a Recreate roll gives its place
up), and a person whose pod waits is told so instead of 「一两分钟」/「连不上」
(`fleet_cluster_full.go`). A person's pod asks 50m / 512Mi idle (sshd 10m /
32Mi — render.py `USER_POD_REQUESTS`, measured on the AWS box); a running pod
made under an older promise moves at its next `roll-user-pod`, which carries the
template's requests. Capacity, the rollout order and a second node:
`deploy/aws/k3s-box/README.md` «A full node» · «A second node». An older
fleet-ops sends no such list and nothing is raised. BREAK-IT `cluster-full-silent`.

Setting it up (once, after the fleet-workers layer — its account, Role and
`control-out` rule):

```sh
NS=fleet-workers CLUSTER=<the name fleet.clusters says>
# its node token: a join code redeemed with the cluster's name as the hostname
TOKEN=$(curl -fsS -X POST "$HUB/v1/node/join" -H 'Content-Type: application/json' \
  -d "{\"code\":\"<码>\",\"hostname\":\"$CLUSTER\",\"os_user\":\"fleet-ops\"}" \
  | python3 -c 'import json,sys; print(json.load(sys.stdin)["token"])')
kubectl -n $NS create secret generic fleet-ops --from-literal=token="$TOKEN"
unset TOKEN
python3 extras/managed-node/render.py --ops "$CLUSTER" --image "$IMAGE" --hub "$HUB" | kubectl apply -f -
```

Its pod's hostname is the cluster's name (what the hub's `opsFor` looks for); the
token reaches the agent down a pipe (`CCQUOTA_TOKEN_FD`), never its environment.
It is as new as the image it names, so it must follow the template's image
(issue #5810): on the AWS box `bootstrap.sh apply` re-renders it on
`MANAGED_NODE_IMAGE` every time (the train's template step included); on ACK, run
the render above again with the template's new image. Which ccquota it runs: the
hub's `nodes.agent_version` for `os_user = 'fleet-ops'`. BREAK-IT `cluster-ops-image-stale`.
`--provisioner` overrides `http://fleet-provisioner.<ns>.svc.cluster.local:8790`.

## Spare pods

(issue #3553, EPIC #3500 C8) A cluster keeps pods started ahead of the people
who will use them, so a newcomer's first sign-in only binds one: a database
write and two pushes, not a pod start, a useradd and a credential setup. Three
hub settings and one agent variable turn it on:

| Where | What |
|---|---|
| hub `fleet.spares` | `on` (the same switch as a machine's spare logins) |
| hub `fleet.clusters` | the clusters that keep spare pods, by the name their fleet-ops reports |
| hub `fleet.spare_max.<cluster>` | how many (default `fleet.spare_max`, 1; at most 2 — claude-fleet#4673), within `fleet.node_user_cap.<cluster>` (10) − the pods people hold |
| hub `CCQUOTA_FLEET_ACCOUNT_KEY` | the account-op key — every ticket is signed with it (C15/C16); none = no pool |
| fleet-ops `CCQUOTA_FLEET_PROVISIONER` | the provisioner's address; the agent's hello lists `cluster_ops` and it carries tickets there unopened |

What the hub does (`tokenledger/hub/api/fleet_spare_pods.go`):

- **Refill**: three records — principal `spare:<cluster>:<nonce>`, its login
  `fleetu<N>` pending on the pod `u-<nonce>`, the pod row in
  `fleet_cluster_pods` — and one `create-user-pod` ticket carrying the pod's
  one-time machine join code (trusted, managed, bound to `u-<nonce>`), which the
  provisioner writes into the Secret `u-<nonce>-join` before the pod. The pod's
  node joins with it and is sent its login's create like any machine's; **ready**
  = that create came back `credsep: separated` (or `central` in a user pod,
  #3757). Not ready within 15 minutes, or failed: the pod is destroyed, the row
  stays failed, and the cluster gets no more until the operator `forget`s it.
- **Claim**: placement (`fleet.auto_assign` naming the cluster) or the
  operator's assign naming it hands the oldest ready pod to the person — the
  machine spare's own claim, audited `spare.claim` — makes it their 家 (the
  door's table and their name follow at once), and sends `bind-user-pod`
  (`fleet/principal=<principal with : as .>`) plus `set-limits` when they have a
  ceiling of their own. No ready pod: a pod of their own is started under their
  own login — slower, never refused.
- **Remove**: never a wash. The hub clears its own half of the person first
  (node tokens and session passes, relay credential, leases, 家, unused join
  codes — the recycle list), then `destroy-user-pod` deletes the Deployment,
  Service, home PVC and join Secret; the login is `removed`, the pod row `gone`,
  `spare.destroy` audited, and the pool refills with a NEW pod. A `forget` of a
  login whose pod still stands is refused: remove it first.
- **Off** — spares off, no `fleet.clusters`, no account key, or no ops link up —
  nothing is created, claimed or sent (`TestSparePodsOffAddsNothing`).

Not yet: the home directory is not archived to object storage before the
destroy (#3772). BREAK-IT `spare-pod-leaks` drills it on this machine (the
provisioner against a stand-in API + the hub's Go test) and on kind
(`deploy/k8s/provisioner/kind-drill.sh`).

### A second pod for some repos

(issue #3562, EPIC #3500 R1) One pod's ceiling only goes so far, and two big repos
in one pod slow each other down. The hub setting
`fleet.user_pod_split.<principal>` = `owner/name,…` (at most 8, `PUT /v1/fleet/settings`) gives that person a second pod in the cluster where
they already hold one (`tokenledger/hub/api/fleet_user_pod_split.go`):

| | What |
|---|---|
| Made | at the spare pass, once their first pod's login is ready: a pod of their own (the 「现开」 road) under the same principal and the **same login**, a new `u-<nonce>`, its `fleet_cluster_pods` row's `split` = the list; counted in `fleet.node_user_cap.<cluster>`. One second pod per person per cluster; a changed list moves the row's |
| Placement | a start for a listed repo goes to the second pod when it can take it (else wherever it would have gone — never refused for this); auto never sends anything else there (「这个 pod 只开 …」 in the reason); naming the pod still asks it |
| The door | each listed repo is one more name, `<login>.<repo>` (the repo's name lower-cased to `a-z 0-9 -`, the whole ≤ 32): routed to the second pod and logged in there as `<login>` (the route's `pod_login`; the jump's permitopen names that pod). The person's own name stays their first pod; a name two rows claim (two repos of one name) routes neither |
| The list | both pods are the same person's accounts, so the panel and every list show both pods' sessions — nothing to pick |

The person adds the repos to the second pod as on any machine (添加仓库…). An
emptied setting makes no new pod and destroys none: the second pod goes the way any
pod does — `fleet hub accounts remove <principal> --host u-<nonce>`. No setting and
no split row ⇒ placement and the door byte for byte as before
(`TestUserPodSplitOffAddsNothing`). A door older than this change logs in as
`<login>.<repo>`, which the pod refuses — nothing lands on the wrong pod.

## Throwaway Jobs

(issue #3552, EPIC #3500 C7) A session in a person's pod hands a full test run,
a big build, browser automation, a load test or untrusted code to a Job that is
deleted when it is done — so it does not slow the person's other sessions, and
code nobody vetted never runs beside their keys:

```sh
fleet job run --kind test -- make test          # build | test | browser | load | untrusted
fleet job run --kind untrusted --detach -- ./their-script.sh
fleet job status job-0123456789ab
fleet job logs job-0123456789ab [--follow]
```

The road (`bin/fleet-job.sh` → `bin/fleet_job.py`):

- **Ask**: `POST /v1/node/jobs {repo, ref, kind, cmd}` with the login's own node
  credential (`tokenledger/hub/api/fleet_jobs.go`). The hub takes the
  caller's machine as the pod — a live `fleet_cluster_pods` row — never a pod it
  names, signs a `create-job` ticket (pod · repo · commit · kind · one command
  line) and carries it down the cluster's ops link like every other cluster op;
  `job.create` audited. The commit must be on the remote (the Job fetches it from
  the mirror): `fleet job run` defaults to HEAD and refuses one no remote branch
  holds.
- **Run**: the provisioner renders `render.py`'s Job for that kind
  (`job_resources`, `JOB_KINDS`) and the template's `job` settings, and runs
  `bin/fleet-job-runner.sh` in the managed-node image: the commit fetched from
  `job.git_mirror`, the command by `sh -c`, npm / pip / Go from the cluster's
  caches (`job.caches`), whatever it leaves in `$FLEET_JOB_OUT` packed at the
  end of its log.
- **Read back**: `GET /v1/node/jobs/<job>?offset=N` — the hub sends
  `cluster_job {job, owner, offset}` down the ops link; fleet-ops reads the Job
  and its pod's log with its own read-only account (Role: jobs, pods/log) and
  answers only for a Job labelled `fleet/owner` the asking pod
  (`agent/node_cluster_job.go`, `CCQUOTA_FLEET_KUBE_API` /
  `CCQUOTA_FLEET_KUBE_SA_DIR` override the in-cluster defaults). The client
  prints the log as it comes and unpacks the outputs into the worktree's
  `.fleet-job/<job>/` (in `.git/info/exclude`).

| kind | CPU · memory | deadline | network |
|---|---|---|---|
| build · test | 2 · 4Gi | 1 h | DNS, caches, git mirror, the egress (3128) |
| browser | 2 · 4Gi, `/dev/shm` 1Gi | 30 min | same |
| load | 4 · 4Gi | 30 min | same |
| untrusted | 1 · 2Gi | 15 min | DNS, caches, git mirror — **no public internet** |

Every kind: `fleet-job`, no token, only emptyDirs (no home disk, no Secret),
uid 10001, read-only root, ALL capabilities dropped, `backoffLimit 0`, deleted
`job.ttl` seconds (600) after it ends, its log with it. An open kind carries
`fleet/job-net: open`, which `job-out-open` lets reach the egress; untrusted has
no such label, so `job-out` is all it gets. The template's `job` block:

```json
"job": {"image": "<managed-node image by digest>", "pull_secrets": ["acr-pull"],
        "git_mirror": "git://<mirror>/{repo}.git", "caches": true,
        "egress_proxy": "http://fleet-egress.fleet-workers.svc.cluster.local:3128",
        "deadline": 3600, "ttl": 600}
```

Not yet: a commit that is only local (an uploaded snapshot), and a per-person
cap on Jobs at once — the namespace's ResourceQuota bounds the total. A read
landing on a hub replica without the ops link answers 503 and the client tries
again. BREAK-IT `job-sees-keys` drills it on this machine (the provisioner
against a stand-in API, the runner in an untrusted Job's environment, the hub's
Go test) and on kind (a test and an untrusted Job run, find nothing, and are
deleted).

## Upgrade and recovery

The machine follows `stable` by itself, with the same updater as a Mac
(`fleet-node-update.py`, docs/MANAGED-NODE.md §7) — issue #3212. The runtime lives
on the persistent volume, `FLEET_NODE_ROOT=/var/db/fleet-node/runtime`
(`<sha>/`, `current`, `.prev` — the Mac `<root>`'s shape); the image's release is
only a **seed** at `/opt/claude-fleet/seed/<sha>`. The entrypoint
(`/usr/local/lib/fleet-image-stage.py boot`) copies it onto the volume when the
volume has no `current`, or when the image's signed `seq` is newer than the
disk's and the updater is at rest (`update.json` phase idle), then starts
`<disk current>/bin/fleet-node-linux.py foreground`. A container restart never
puts the image's older version back (BREAK-IT `linux-image-pins-old`).

**Native Codex guard preview (candidate, inactive).** The image stager uses the
existing hook renderer once during image construction and once when seeding a
different version. Its TOML output is stored as `codex_managed_preview` in the
existing `.release/staged.json`; other metadata is preserved. No extra release
file whitelist, installer or daemon is introduced. Node-owned previews name
the final version directory, not its `.seed-partial` staging path. Image-owned
personal POD previews instead name the image's versioned seed: the login's PVC
runtime is not administrator-owned guard code. An unchanged image does not
regenerate the preview at every boot or session launch.

Malformed registration, missing or linked guard scripts and failed publication
stop staging before `current` moves. A retry discards the partial copy through
the existing seed path; previous versions retain their metadata. Image-owned
upgrade/rollback previews follow the selected image's seed. Older releases
without managed-hook registration remain compatible. Rendering requires
Python 3.11+; the current image's Debian Python meets this requirement.

This metadata is informational, not trusted activation input. It does not write
`/etc/codex/requirements.toml`, grant hook trust or remove the launcher's bypass.
Activation must regenerate from the verified administrator-owned release,
check directory/interpreter ownership and preserve existing policy. Cross-login
isolation, policy rollback, active-session lifetime and old-version garbage
collection remain separate gates. See [candidate configuration](AGENT-ADAPTER.md).

`FLEET_NODE_UPDATE_OWNER=node` (the image's default) keeps the supervisor's
`update` task and its restart request, and the machine's node program lists
`CapRelease`, so a new stable starts the update at once. A switch stages the
release, moves `current`, re-links every login's `~/.claude/fleet` and asks the
supervisor to restart; `foreground` is a resident loop that starts the supervisor
again from the re-read `current` — the container, its tmux servers and every
session stay. The machine doctor after the switch decides: a FAIL the old version
did not have rolls everything back and skips that release. `/usr/local/bin`'s
tmux / claude / codex / ccquota and the image's PATH point at the disk's
`current/`, never the image's. The hub's `CCQUOTA_FLEET_RELEASE_PLATFORMS` lists
`linux-amd64`, so a release without the Linux artifacts is neither built nor
moved to stable (`fleet-stable.sh move` refuses, `artifacts:`).

A person's pod with the updater sidecar follows stable the same way from a
container of its own («The runtime moved in place: the updater sidecar» above).

The image is rebuilt only when the system layer changes (Debian, OpenSSH,
python). The StatefulSet uses `OnDelete`: update its image digest, arrange a
suitable restart, and delete the pod normally — a newer image's seed is taken on
that start, an older one is ignored. `FLEET_NODE_UPDATE_OWNER=image` turns the
self-update off: the supervisor omits its updater task (a manual tick refuses to
resume even a persisted switch), the boot always puts the image's version in
`current`, and credential-pool synchronization runs as its own task. The PVC
stays either way. Each activation relinks every login's runtime and reapplies its
hooks and settings before restoring sessions; a failed apply remains pending for
retry.

On SIGTERM, the entrypoint saves every login's Fleet session snapshot before stopping the
supervisor. On startup it restores snapshots through the existing restore
script. A restore that does not bring every pinned session back is not fatal
(#3289): the snapshot is renamed `sessions.snapshot.failed-<UTC>` as evidence,
one line goes to the container log, and the machine still goes ready —
`restore.map` stays, so the diskguard tick's auto-restore reopens what it can
(BREAK-IT `linux-restore-crashloop`). Abrupt node loss can recover only previously persisted snapshots and
conversation history; memory and running processes do not survive. Every
container start has a new boot ID, preventing adoption of persisted PIDs that
now identify unrelated processes.

Readiness requires completed bootstrap, a healthy supervisor, its proxy/node
agent/sshd children, and no refused login lane. Liveness checks the resident
loop only (its heartbeat, `/run/fleet-node-loop`): neither a hub outage nor a
supervisor restarting onto a new release restarts the pod. A supervisor that
dies more than 10 times in 10 minutes ends the loop, and Kubernetes restarts
the container.

## Acceptance evidence

CI runs the portable lifecycle contracts, existing managed-node regression
tests (including image replacement, rollback and failed-apply retry), and a
Linux/root installer smoke with real users, SSH CA validation and the shared proxy
against a loopback hub fixture. That proves OS integration, not a live ACK or
Anthropic request.

For a real deployment, record:

1. The hub reports the machine and worker login online and trusted, with compute
   enabled and credential separation healthy.
2. The worker's `fleet-cred-proxy.sh route --provider claude` selects `relay`, and
   Claude returns a response through Singapore. The worker cannot read the
   node/subscription credential store or obtain sudo.
3. Start a session, record its identity, and save its snapshot. Delete the pod
   normally; verify the same endpoint/login, worktree, conversation, and SSH
   host identity return without the join Secret.
4. Change the image digest, restart, and verify the declared runtime. Restore
   the prior digest and confirm rollback with the same identities and volume.

Do not label the node production-ready until those live checks pass.

The real-person walk on linux-a (a login opened from the hub, connected
from a computer and a phone, Claude answering, a drill login removed and checked
gone) followed the drill sheet `MANAGED-LINUX-DRILL.md`, step by step (a one-off
record, removed in #3576 — it is in git history).
