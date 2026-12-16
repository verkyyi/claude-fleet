# deploy/k8s/runners — this repo's runners in the cluster

`fleet-ack` is an [Actions Runner Controller](https://github.com/actions/actions-runner-controller)
scale set for this repository, so a job can run **inside the cluster** (issue
#3855). Its users: the release train's `node image` job (`runs-on: fleet-ack`),
which builds the managed node image of each release beside the cluster's BuildKit
daemon — native amd64, the hub and the registry's VPC endpoint a hop away —
instead of on a Mac across the Pacific (docs/dev/MANAGED-LINUX.md «The ACK
image»); and, when the repo variable `FLEET_TRAIN_RUNNER=fleet-ack` asks, the
train's **Linux test shards** (issue #3864, below), and on the same pick its
`hub build` (issue #3867): the hub image built beside the tests by `buildctl`
on that daemon, its layer cache `<repo>:buildcache` in the registry, pushed over
the VPC endpoint the repo variable `HUB_BUILD_PUSH_REPO` names (empty = `HUB_PUSH_REPO`).

It rides an ARC that is already there and is not ours: the controller in
`arc-systems` (0.14.x, watching `arc-runners`), the runner image, the node pool,
`buildkitd:1234` with its client TLS Secret `buildkit-client-tls`. Adding
`fleet-ack` changes none of them, and none of the other scale sets.

| Piece | What |
|---|---|
| `AutoscalingRunnerSet fleet-ack` | 2 idle by day (0 at night), 64 at most, started per job and gone after it (ephemeral); on the `fleet-ci` node pool only; image `fleet-ci-runner`; `BUILDKIT_HOST` + `BUILDKIT_TLSDIR` set |
| `Role` / `RoleBinding fleet-ack-gha-rs-manager` | what the controller's account needs in the namespace to run the set (the chart's own) |
| `ServiceAccount fleet-ack-runner` | the runner pod's: no API rights, no token mounted |
| `Secret claude-fleet-runners-app` | the GitHub App that registers runners for this repo only (`github_app_id`, `github_app_installation_id`, `github_app_private_key`) — created by a person, never in a file |

A job on it gets nothing from the cluster but the build daemon: registry pushes
are its own short OIDC login (`.github/actions/hub-acr`, a RAM role that may push
one repository, environment `node-image`, master only).

## Apply / change

`fleet-ack.example.yaml` is the shape; ours (our registry and pull secrets) is
the private deploy repo's `k8s/runners/fleet-ack.yaml` (claude-fleet#3630).

```sh
kubectl -n arc-runners get secret claude-fleet-runners-app   # the App's Secret first
kubectl apply --dry-run=server -f k8s/runners/fleet-ack.yaml
kubectl apply -f k8s/runners/fleet-ack.yaml
kubectl -n arc-systems get pods | grep fleet-ack              # its listener: Running
```

The manifest is the `gha-runner-scale-set` chart's 0.14.2 output (the
`app.kubernetes.io/version` label must match the controller's version — move
both together). Remove: `kubectl delete -f …` (the controller unregisters the
set from GitHub).

## The train's Linux shards on fleet-ack (issue #3864)

| Piece | What |
|---|---|
| node pool `fleet-ci` (`fleet-ci-nodepool.example.json`) | spot, 16 cores (several instance types against a stock-out), autoscaled **0–3** — the cluster's cap is 10 nodes and the rest is not ours; label + taint `fleet-ci=true`, so only fleet-ack's pods land there. A runner pod asks 1 vCPU / 2 GiB ⇒ about 14 a node |
| image `fleet-ci-runner` (`extras/ci-runner/`) | the official ARC runner image (Ubuntu 24.04, passwordless sudo — what the selftests were written against on ubuntu-24.04) + what ubuntu-24.04 carries that they reach for (tmux 3.4, zsh, shellcheck, …; no fzf, as there), Go 1.25 with tokenledger's modules, Node 22, buildctl + the actions a shard uses; its job-started hook is `bin/fleet-ci-job-gate.sh` (only this repo's master push / dispatch / schedule runs of `CI_GATE_WORKFLOWS`, never a pull request — the pod needs `allowPrivilegeEscalation: true` for sudo); tag = `extras/ci-runner/tag.sh`, built and pushed by `.github/workflows/ci-runner-image.yml` on fleet-ack only when the tag is new (role `gha-claudefleet-ci-runner`, environment `ci-runner`) |
| `fleet-git-mirror` (`fleet-ci.example.yaml`) | a read-only mirror of this repo on the always-on CI node; a shard, the ci-runner image and the node image (#4109) fetch their commit there (repo variable `FLEET_TRAIN_GIT_MIRROR`, e.g. `git://fleet-git-mirror.arc-runners:9418/claude-fleet.git`), blobless (`--filter=blob:none`, keep `uploadpack.allowFilter`), one fetch bounded at 90 s, then GitHub at once — a late mirror is asked again for ≤ 60 s (BREAK-IT `train-mirror-herd`); it also sweeps every open PR's `refs/pull/*/merge` in a loop of its own, every 15 s (`PR_EVERY`), 5 s after a sweep that failed or hung (so a hung master fetch never delays it; its liveness probe asks only that both loops still turn — a GitHub outage does not restart it; merge refs only — GitHub keeps every PR's head forever, a merge ref only while the PR is open — and `--prune` drops closed ones), so this repo's PR jobs on fleet-ack take master AND the commit under test (`github.sha`, the merge commit, fetched by id: `uploadpack.allowAnySHA1InWant`) from it, asking again every 5 s for up to 5 min before GitHub (BREAK-IT `pr-ack-github-fetch`). A changed `sync.sh` needs `kubectl -n arc-runners rollout restart deploy/fleet-git-mirror` after the apply — the script is read when the container starts |
| `fleet-ci-prepull` | the runner image pulled onto each fleet-ci node as it joins |
| `fleet-ack-night` | minRunners 0 from 01:00 to 08:00 Beijing (the pool then empties to 0 by itself), 2 at 08:00 |
| environment `fleet-ack-probe` | the train's `Linux 选机器` job: var `FLEET_RUNNERS_APP_ID` + secret `FLEET_RUNNERS_APP_KEY` (the runner app above, master only) — it reads the repo's runner list and, when no runner is registered, the scale set's record (a runner registration token exchanged for the Actions service, as ARC's listener does) — nothing else |

Switch: repo variable `FLEET_TRAIN_RUNNER` — unset = the Linux half on
`ubuntu-24.04` exactly as before; `fleet-ack` = the cluster first. Up = an online
fleet-ack runner, or none registered while the scale set's listener is online and
polling (the set scaled to 0 is idle, not down — its record on the Actions service,
BREAK-IT `ack-scaled-to-zero`). The set or its listener gone, the controller down,
no token ⇒ `ubuntu-24.04`, the summary says 「深圳不可用，退回 GitHub」 (BREAK-IT
`train-ack-down`). A shard whose spot node is reclaimed mid-job is rerun on
`ubuntu-24.04` as `Linux rescue / shard K` and the train ships (BREAK-IT
`train-ack-reclaimed`).

## This repo's own PRs on fleet-ack (issue #4821)

The PR gate's heavy checks — tokenledger's lint / `-race` tests / cross-compile and
the selftest shards — run here for a PR whose head is a branch of THIS repo (never
a fork's) when the repo variable `FLEET_PR_RUNNER=fleet-ack` asks and
`fleet-ack-status.yml` (on master, environment `fleet-ack-probe`: on every CI request
from this repo's branches, a best-effort 10-minute schedule, and each release train's
pick — BREAK-IT `pr-ack-status-starved`) said «up» within 30 minutes; otherwise `ubuntu-24.04` (docs/dev/CI.md, BREAK-IT
`pr-ack-down`). The scale set must carry `CI_GATE_PR_WORKFLOWS=ci.yml`: the job gate
then takes a `pull_request` of `ci.yml` only when its event says the head is this
repo, not a fork, base master, no bot (BREAK-IT `ci-ack-pr-fork`); without it every
PR job is refused, as before. A PR job sees what a train job sees (the build
daemon, the mirror): same-repo branches are pushed only by those who merge to
master anyway. Turn it on in this order — the new image (its gate and its `-race`
cache), the set's env, then the variable:

```sh
# deploy repo: k8s/runners/fleet-ack.yaml → image fleet-ci-runner:<tag.sh>, env CI_GATE_PR_WORKFLOWS=ci.yml
kubectl apply -f k8s/runners/fleet-ack.yaml
gh variable set FLEET_PR_RUNNER --body fleet-ack     # back to GitHub's: gh variable delete FLEET_PR_RUNNER
gh workflow run fleet-ack-status.yml                 # the first status now, not in 10 minutes
```

A new runner image: change `extras/ci-runner/`, merge — `ci-runner image` pushes
`fleet-ci-runner:<tag>` — then point the scale set's `template` image **and** the
prepull DaemonSet at that tag in the private deploy repo and apply. A shard on an
older image warns 「this runner's image is …」 on its summary and runs anyway.

```sh
aliyun cs POST /clusters/<cluster>/nodepools --body "$(cat fleet-ci-nodepool.json)"
kubectl apply -f k8s/runners/fleet-ci.yaml          # mirror, prepull, night schedule
kubectl apply -f k8s/runners/fleet-ack.yaml         # the set on fleet-ci, the new image
gh variable set FLEET_TRAIN_GIT_MIRROR --body 'git://fleet-git-mirror.arc-runners:9418/claude-fleet.git'
gh variable set FLEET_TRAIN_RUNNER --body fleet-ack  # back to GitHub's: gh variable delete FLEET_TRAIN_RUNNER
```
