# Task runner — 外部用户的任务不再叫醒个人 pod

Status: P1 (dark — `fleet.task_runner=off` by default). Nothing here changes a person's
pod, a session or a schedule until an admin turns the switch on **and** names the person.

For versioned profiles, approved tools, private LivePage delivery and operator switches, see [Cloud agent profiles and remote MCP](TOKENMAN-RUNTIME.md).

## Why

A Tokenman user who drives the hub over MCP (`session_new` · `wait` · `session_read` …) today
owns a personal pod in `fleet-workers` (`u-<nonce>`: the managed-node image, a home PVC, the
node + sshd + pod-update sidecar). Every task wakes that pod, and the pod idles for minutes
after. For people who only ever hand tasks over MCP, all of that is overhead: a task needs a
throwaway directory, an agent and a model pass — nothing else.

The task runner is ONE shared Deployment (`tokenman-runner`) that runs each task as one agent
SDK run in a throwaway HOME and work directory, and scales to zero when nobody has work. It
follows the shape of an existing in-cluster Codex worker: one task = one SDK thread, a temp
HOME per task, a child environment that is an allowlist, follow-ups resumed from an archived
thread.

## The model pass — where it comes from (the open question)

**Answer: the same road a person's pod takes today, in the same cluster — a person session pass
(`fcp-h1` / `fcp-h2`) used against the in-cluster credential proxy `fleet-credproxy`.**

- The hub mints, per task, a session pass for the **task's owner** (the person's principal, not
  a service), `worker_id runner/rt<n>`, `machine task-runner`, providers = exactly the task's
  agent (`claude` or `codex`), lifetime = the turn's deadline + 2 min (≤ `SessionCredTTL`). It is
  a `fleet_session_creds` row like any other: revoked when the turn ends, verified on every
  resolve.
- The runner gives it to the agent CLI as its API key and points the CLI at
  `http://fleet-credproxy.fleet-workers.svc.cluster.local/v1/proxy/anthropic` (Claude:
  `ANTHROPIC_BASE_URL` + `ANTHROPIC_AUTH_TOKEN`) or `…/v1/proxy/codex` (Codex: a custom
  `model_provider` with `wire_api = responses`, `env_key` = the pass). The proxy resolves the pass
  with the hub (`/v1/fleet/credproxy/resolve`), picks the account through the person's own
  allowlist (`sessionBind`), holds the person's and organization's budgets, swaps in the account's
  access token and goes out directly (`--direct`, the AWS region needs no relay). Usage is
  metered to the person exactly as on their pod.
- Both providers work: on the AWS cluster `fleet-credproxy` already serves Claude **and** Codex to
  people's pods. The rule «in the cluster only Codex; Claude only on the Mac» belongs to
  **service** passes (`/v1/svc/pass`, `svc_pass.go`) and to the mainland (ACK) cluster; the
  runner never mints a service pass. Its **Codex-only** pool in ACK (below, «Sites») uses the
  same per-person pass; Claude never runs there.
- **No on-prem dependency on the request path.** `fleet.svc.logins` (a Mac's service login) is
  the road of *service runs* (`NodeSvcRunner`, Claude for `svc:*` tenants) and is not used here.
  The subscription credentials live in the hub's vault; their refresh happens in the hub (relayed
  through an admin node only where the hub's own egress is refused — not the case for the AWS
  core). If a person has a machine allowlist (`fleet.machine_allow.*`), it must allow
  `task-runner` or the resolve refuses — said in the error.

## Shape

```
 MCP caller ──session_new──▶ hub ──INSERT runner_tasks (queued)──┐
                                   ▲                             │
            wait / session_read ───┤ (sessionSnapshot merges     │   leader tick: queued>0 &&
                                   │  the person's runner rows)  │   replicas=0 → wake-task-runner
                                   │                             ▼   idle 10 min → sleep-task-runner
 tokenman-runner ──POST /v1/svc/tasks/claim (svc token, tasks:run)──▶ hub: lease + task + pass
        │   └── POST …/rt<n>/events (heartbeat + progress; answer says cancel?)
        │   └── POST …/rt<n>/result (final text, thread id, archive, small files, usage)
        └── per task: mkdtemp HOME + work, child env = {PATH, HOME, pass, base URL}, SDK run
                      ──▶ fleet-credproxy ──▶ provider
```

### Hub (Go, `tokenledger/hub/api/task_runner*.go`, store `runner_tasks`, `runner_task_events`)

- Settings: `fleet.task_runner = off | shadow | on` (default off); `fleet.task_runner.<principal>
  = on | ""`; `fleet.task_runner.max` (global running cap, default 6); `fleet.task_runner.turn_minutes`
  (default 60); `fleet.task_runner.cluster` (the ops link the scaler sends tickets to; "" = no
  scaling, replicas are the operator's). **off**: the runner API answers 503, MCP is untouched.
  **shadow**: the runner API serves (an admin can drive a test task), MCP is untouched.
  **on**: MCP routes the opted-in principals.
- Queue: one row per conversation (`rt<n>`), one *turn* at a time. States `queued → running →
  idle | failed | cancelled`; a follow-up (`session_say`) re-queues the same row with the next turn,
  resuming the agent's thread from the archive the last turn handed in (gzip, ≤ 8 MB, kept 14 days;
  past that the follow-up starts a fresh thread). Small text files of the work directory (≤ 20 files, ≤ 512 KB) are kept
  with the turn in Postgres to seed its next turn.
- Outputs (`task_runner_outputs.go`, `hub/objstore`): what a turn leaves under `outputs/` (the
  first turn is told so) — any bytes, ≤ 20 files, ≤ 25 MB a turn — comes back with the result.
  With `fleet.task_runner.bucket` the hub puts each in S3 (`runner/rt<n>/t<turn>/<path>`, its own
  credentials: the box role through IMDSv2, else `AWS_*`; SigV4 by hand, no SDK) and
  `session_read`'s `output_files` carry 1-hour signed GET links (read again for fresh ones). No
  bucket, or S3 refused: Postgres, ≤ 2 MB a turn; the link is `/app/s/rt<n>/o/<id>` (the owner,
  signed in). Whatever is not kept is said in the conversation. Rows go after 30 days; the bucket's
  lifecycle rule ends the objects.
- Claim: oldest first, a person at most their working limit at once (`fleet.working_limit.<pid>`,
  else the class default: trial 2 · paid 4 — read even when `fleet.working_limits` is off), all
  people at most `fleet.task_runner.max`. A claim takes a 90 s lease the runner's heartbeat
  extends; a lapsed lease is re-queued once, then failed `runner_lost`. Every turn's pass is
  revoked when the turn ends (result, cancel, sweep).
- Runner identity: a service principal (`svc:tokenman-runner`) whose token holds the new scope
  `tasks:run` and nothing else; `tasks:run` opens the three runner routes only.
- MCP (same tool names and answer shapes; the connector's published schema does not change):
  `session_new` → a queued row per item (agent + model as #5820, `fleet.mcp_models`);
  `sessions_list` · `session_get` · `wait` see runner rows next to the board's (queued/running =
  `working`, idle = `idle`/`turn_done`, failed = `needs_you`/`failed`, cancelled = `ended`);
  a runner row's cursor mark carries its turn number, so `wait(until=done)` answers a turn that
  started and ended between two reads, and a cursor-less wait counts a turn that ended in the last
  2 minutes as news (a 2 s turn often ends before the caller's first wait reads anything);
  `session_read` reads the turns; `session_say` = the next turn; `session_stop` = cancel;
  `session_answer` has nothing to answer (runner tasks never ask).
- Page: a runner row's `url`, `/app/s/rt<n>`, is a read-only page the hub draws itself
  (`task_runner_page.go`, behind the console's sign-in): the turns (last 200 lines), the outputs,
  refreshing every 10 s while a turn waits or runs. Only the task's owner reads it; anyone else gets
  the 404. Talking to it stays the agent's (`session_say`).
- Schedules (`task_runner_schedules.go`): a routed person's schedules are bound to the runner
  (endpoint `machine:task-runner`, machine `task-runner`) instead of their pod — a new one at
  install, one already on a pod by the leader's next tick (audit `schedule.runner.bind`). The hub
  is then their clock: each tick (15 s) the leader takes the latest occurrence of the last 30 min
  that `DueSlot` still admits, checks the person's usage budget, admits it through the same
  `AdmitScheduleWithin` a node's daemon uses (daily starts, runs at once, the hourly minimum — the
  person's schedule limits, unchanged) and opens a runner task (idempotency key
  `schedule:<run id>`; the run's `session_id` is the `rt<n>`). `run-now` does the same at once.
  The task's turn end finishes the run — `succeeded` with the final answer, else `failed` with
  why — and `scheduleNotify` queues the same WeChat / LivePage notices; a failed attempt below the
  third is tried again at once, as the node's runner does. The pod is never woken for it
  (`podSchedulesDue` wakes only for a pod-bound schedule), and a pod still holding the definition
  is refused at admit (409 «schedule moved off this login»). Not routed any more (or the runner
  off) ⇒ the leader hands it back unbound and the install loop puts it on their pod again (audit
  `schedule.runner.unbind`). A schedule's `repo` is not checked out (the run starts in an empty
  directory and is told so).

### Runner (`extras/task-runner/`, Node 22, TypeScript run by Node's type stripping)

- Loop: claim up to `TASK_RUNNER_CONCURRENCY` (default 3), run, heartbeat every 20 s, post result.
- Per task: `mkdtemp` → `home/`, `work/`; restore the thread archive into `home/` when resuming;
  child env = `PATH`, `HOME`, `LANG`, the provider's base URL and the pass — nothing of the
  runner's own (its service token is never in a child's environment).
  - Claude: `@anthropic-ai/claude-agent-sdk` `query()`; `cwd` = work, `permissionMode
    bypassPermissions`, `settingSources []`, Bash sandbox on (`sandbox.enabled`,
    `autoAllowBashIfSandboxed`, `allowUnsandboxedCommands: false`) where the kernel has user
    namespaces, `persistSession` on so the session file can be archived and resumed.
  - Codex: `@openai/codex-sdk`; `sandboxMode workspace-write`, network on, `approvalPolicy never`,
    the `lane`-style custom provider.
- Out: the final message, the session/thread id, the archive (gzip+base64), text files of the work
  directory, usage. A result containing the pass (plain, base64, hex, reversed) is voided
  (`secret_leak`).

### Cluster (`deploy/k8s/overlays/aws-k3s/workers/task-runner/`)

- Deployment `tokenman-runner`, `replicas: 0`, label `fleet/role: runner`, non-root, read-only
  root, `/tmp` emptyDir, no service-account token, `fleet-control` priority not used (it is
  people's work: default priority). Secret `tokenman-runner` holds the service token (mounted as a
  file, read once at start).
- NetworkPolicy `runner-out`: DNS, `fleet-credproxy:8788`, the hub's pods `:8787`, the internet
  except every private range and `169.254.0.0/16`. Not Postgres/RDS (private range), not the
  metadata address, not another pod. `user-in`-style ingress: none.
- Scaling («Scale to zero»): two provisioner ops, `wake-task-runner` / `sleep-task-runner` (no
  fields but the common ones), PATCH exactly that Deployment's **scale subresource** to 1 / 0. The
  provisioner's Role grants `deployments/scale` get/patch with `resourceNames: [tokenman-runner]`
  and nothing else of the runner; `deploy/k8s/provisioner/policy-task-runner.yaml` (a policy of
  its own — `policy.yaml` never sees a subresource) admits only fleet-workers/tokenman-runner at
  0 or 1. The Deployment itself stays out of the provisioner's reach (`fleet/role: runner`, not
  `user|job`). The hub (`task_runner_scale.go`, `fleet.task_runner.autoscale=on` +
  `fleet.task_runner.cluster`): a queued turn sends `wake-task-runner` at once from whichever
  replica took `session_new` / `session_say`, again every 2 min while turns still wait; the leader
  sends `sleep-task-runner` after `fleet.task_runner.idle_minutes` (10) with nothing queued or
  running. Audit `task.runner.scale`. BREAK-IT `task-runner-scale-widens`.

## PRs

| # | What | Dark how |
|---|---|---|
| 1 | This note + component row | doc only |
| 2 | Hub: tables, settings, runner API (`/v1/svc/tasks/*`, scope `tasks:run`), sweep, MCP routing | `fleet.task_runner=off` |
| 3 | Runner: `extras/task-runner` + Dockerfile + manifests + NetworkPolicy | replicas 0, not in any kustomization the box applies until named |
| 4 | Scale to zero: provisioner ops + policy + hub scaler | `fleet.task_runner.autoscale=off` |
| 5 | Schedules enqueue runner tasks | `fleet.task_runner=on` + the person's key |

## Turning it on for one person

Nothing below is automatic; each step is the operator's.

1. **Image** — `docker build -t <registry>/fleet/task-runner:<sha> extras/task-runner` and push it
   where the box pulls from (the same registry as `managed-node`, Secret `ecr-pull`).
2. **Identity** — on the hub: `ccquota svc create tokenman-runner --scopes tasks:run`, then
   `ccquota svc token issue tokenman-runner` (printed once). On the box:
   `kubectl -n fleet-workers create secret generic tokenman-runner --from-file=token=<file>`
   (the file, never a command line).
3. **Manifests** — set the image in `deploy/k8s/overlays/aws-k3s/task-runner/kustomization.yaml`
   (or `kustomize edit set image`) and `kubectl apply -k deploy/k8s/overlays/aws-k3s/task-runner`:
   the Deployment (replicas 0), `runner-out` and `ops-in-runner`. **Before that, once per node**
   the runner may land on, install its AppArmor profile — the pod names it and does not start
   without it:
   `install -m 0644 deploy/k8s/overlays/aws-k3s/task-runner/apparmor/tokenman-runner /etc/apparmor.d/tokenman-runner && apparmor_parser -r -W /etc/apparmor.d/tokenman-runner`
   (`grep tokenman-runner /sys/kernel/security/apparmor/profiles` shows it; `/etc/apparmor.d`
   reloads it at boot). Why: the box is Ubuntu 24.04, `kernel.apparmor_restrict_unprivileged_userns=1`.
   Under containerd's default profile the agents' bwrap sandbox fails (`Failed to make / slave`),
   unconfined it cannot write its uid map, and the container's masked `/proc` stops it mounting a
   fresh one (`Can't mount proc`). The manifest therefore runs the pod with `hostUsers: false`
   (its own user namespace — uid 10001 is an unprivileged id on the host), `procMount: Unmasked`
   and this profile (unconfined plus `userns`). Verified in probe pods on the box 2026-12-04;
   until then every full turn's shell failed and the drills, which asked for arithmetic, passed
   anyway.
4. **Switch** — `fleet hub set fleet.task_runner shadow`; `kubectl -n fleet-workers scale
   deploy/tokenman-runner --replicas=1`; the log says `claiming from …`. Then
   `fleet hub set fleet.task_runner.<principal> on` and `fleet hub set fleet.task_runner on`.
   That person's next `session_new` is a runner task (`rt<n>`).
5. **Scale to zero** (once the provisioner runs a release with the two ops, and its Role and
   `policy-task-runner.yaml` are applied — `kubectl apply -k deploy/k8s/overlays/aws-k3s/workers`):
   `fleet hub set fleet.task_runner.cluster <cluster>`, `fleet hub set fleet.task_runner.autoscale on`
   (optional `fleet.task_runner.idle_minutes`). The hub now owns the replica count; `autoscale off`
   hands it back to the operator as it stands. See «Scale to zero — turning it on» below.
6. **Outputs in S3** — a bucket (private, Block Public Access on, SSE-S3), its lifecycle rule
   `{"Rules":[{"ID":"runner-30d","Status":"Enabled","Filter":{"Prefix":"runner/"},"Expiration":{"Days":30}}]}`
   (`aws s3api put-bucket-lifecycle-configuration`), and on the box role a policy allowing
   `s3:PutObject` · `s3:GetObject` · `s3:DeleteObject` on `arn:aws:s3:::<bucket>/runner/*` only.
   The hub pod must reach IMDSv2 (the instance's `HttpPutResponseHopLimit` 2 for a pod), or carry
   `AWS_*` in its environment. Then `fleet hub set fleet.task_runner.bucket <bucket>` and
   `fleet hub set fleet.task_runner.bucket_region <region>`. Unset: outputs stay in Postgres (small).
7. **Back** — `fleet hub set fleet.task_runner.<principal> ""` (their pod's road again) or
   `fleet hub set fleet.task_runner off` (everyone; the routes answer 503, queued turns wait).
   For everyone at once see «Everyone: `fleet.task_runner=all`» below.

Check the first turn end to end: `sessions_list` shows `rt<n>` working → idle; the hub's audit has
`task.runner.claim` / `task.runner.end`; the credential proxy's log has the person's principal with
`worker_id runner/rt<n>`. If the person has a machine allowlist, it must name `task-runner`.
The subscription policy reads the pass as machine `task-runner`: `fleet.cred_allow.node.task-runner`
narrows it when set; unset, only the person's own list and pools apply (like a person's own pod),
even while other machines have lists.

## Scale to zero — turning it on

What sleeps: the aws pool's runner only (`fleet-workers/tokenman-runner`, 0 ↔ 1). The hub wakes it
from `session_new` / `session_say` / a schedule's fire / an escalation (`taskRunnerNudge`, off the
caller's path — the turn waits queued, nothing fails) and the leader puts it to 0 once nothing in
the aws pool has been queued or running for `fleet.task_runner.idle_minutes`. While it sleeps its
light engine still counts (`runnerLightLive` looks back 7 days with autoscale on), so a light turn
waits for the wake instead of being run on the full engine or moved by the engines sweep.

The mainland runner (`tokenman-runner/tokenman-runner-ack`) is NOT scaled: it lives in its own
namespace in the ACK cluster, where the provisioner's Role and `policy-task-runner.yaml` allow only
`fleet-workers/tokenman-runner`, and its spot node runs either way. It keeps the operator's replica
(1). A Codex turn placed on ack while it is down falls back to aws after `cn_wait_seconds`.

The provisioner runs the node image's seed copy of `bin/fleet-provisioner.py` (and
`bin/fleet_cluster_ticket.py` · `fleet_admin_ticket.py` · `fleet_ed25519.py`), so these are in
`conf/pod-image-inputs.list`: a release that changes them builds a node image (and rolls the
people's pods whose image is behind). Before they were listed a release re-tagged the old image and
the provisioner never learned `wake-task-runner` / `sleep-task-runner`.

1. A release with the provisioner ops in its node image (`release-images what=node` after the
   train), and the provisioner rolled onto it; its Role + `policy-task-runner.yaml` applied
   (`kubectl apply -k deploy/k8s/overlays/aws-k3s/workers` or the provisioner dir). Check:
   `kubectl -n fleet-workers exec deploy/fleet-provisioner -- grep -c wake-task-runner
   /opt/claude-fleet/seed/current/bin/fleet-provisioner.py` ≥ 1.
2. `fleet hub set fleet.task_runner.cluster aws-k3s`, then `fleet hub set fleet.task_runner.autoscale on`
   (`fleet.task_runner.idle_minutes`, default 10).
3. Watch: the audit `task.runner.scale` (`ok` · `wake-task-runner` / `sleep-task-runner`); after the
   idle time `kubectl -n fleet-workers get deploy tokenman-runner` shows 0/0; one `session_new` brings
   it to 1/1 and the turn answers (first turn after a sleep: the pod's start, ~10–30 s).
4. A manifest re-apply writes the Deployment's `replicas` back — re-applying while autoscale is on is
   fine (the next queued turn or the idle sleep corrects it).

Back: `fleet hub set fleet.task_runner.autoscale off` (the replicas stay as they are), then
`kubectl -n fleet-workers scale deploy/tokenman-runner --replicas=1`.

## Everyone: `fleet.task_runner=all` (P2)

`on` routes only the people named `fleet.task_runner.<principal>=on`. `all` routes **every** person
except those named `fleet.task_runner.<principal>=off` — the internal people, whose conversations
stay on their own machines. For a person `all` routes:

- MCP session tools and schedules go to the runner (their schedules on a pod move to it on the
  next runner tick, `schedule.runner.bind` in the audit);
- sign-in / first login / `fleet.auto_assign` open **no** login or pod (`placePrincipalRuntime`);
  the client's account state is `none` with a bilingual why (conversations are internal-only,
  tasks run over MCP);
- a trial claim answers `halted`; no sleeping pod of theirs is woken (`wakeUserPod`) — the old pods
  stay asleep until they are retired.

Switch-over (P2), in this order — back up `fleet_settings` first:

1. `fleet hub set fleet.task_runner.<principal> off` for every internal person (anyone who keeps
   their own machine or pod). Check: `SELECT key,value FROM fleet_settings
   WHERE key LIKE 'fleet.task_runner.%'`.
2. `fleet hub set fleet.task_runner all`.
3. Watch: `schedule.runner.bind` audits for every external schedule; `sessions_list` of an external
   person shows runner rows; new sign-ins record no account.
4. Then retire their pods (archive homes, delete pods) — nothing wakes them any more.

Back: `fleet hub set fleet.task_runner on` (only `=on` people routed again; everyone else's
schedules return to their pods on the next tick — only while those pods still exist).

## Sites — the aws pool and the Codex-only ack pool

Runners live in two pools: **aws** (the AWS k3s cluster — Claude and Codex) and **ack** (the
Shenzhen ACK cluster — **Codex only**). Each task says where it wants to run; the hub places each
queued turn in one pool, and a runner takes only its own pool's turns. Code:
`tokenledger/hub/api/task_runner_sites.go`, `store/runner_sites.go`.

- **The task's word.** `session_new` items and `schedule_create` / `schedule_update` take an
  optional `site`: `auto` (default; a call without it is unchanged) · `cn` · `global`. `cn` is for
  Codex only: `agent claude` with `site cn` is `INVALID_ARGUMENT`. A schedule stores `cn` /
  `global` in its spec (`auto` is stored as nothing). On a person's pod the word is not used (an
  item with `cn` says so in its `note`).
- **Placement** (at `session_new`, at each `session_say` turn, at each scheduled run):
  Claude → aws, always. Codex `global` → aws. Codex `cn` → ack. Codex `auto` → ack if an ack
  runner able to run Codex claimed within `fleet.task_runner.ack_live_minutes` (default 5), else
  aws. With `fleet.task_runner.sites=aws` (the default) everything is aws, and a `cn` task says
  so in its note. `session_new` answers each item's `site` (`cn` / `global`).
- **Full turns and a light-only ack pool.** The engine is picked in the pool placed; a **full**
  turn then leaves ack at once when the ack runners live within `ack_live_minutes` all run light
  only (`TASK_RUNNER_ENGINES=light` — today's ACK nodes cannot start a shell sandbox) — `auto`
  and `cn` alike, `cn` saying so in its note («the mainland runners take light … turns only»).
  The sweep does the same for a full turn already queued in ack, and an ack light turn that
  escalates moves to aws in the same request. With no ack runner live at all the
  `cn_wait_seconds` fallback below applies unchanged; it counts only ack runners able to run the
  turn's own engine. Test `TestTaskRunnerACKLightOnly`.
- **Fallback.** The leader's sweep moves a queued ack turn to aws when no ack runner has claimed
  within `fleet.task_runner.cn_wait_seconds` (default 60) since it was placed — or at once when
  the ack pool is switched off — and adds a `note` event to the task («no mainland runner
  answered within 60 s; this turn runs in the global cluster instead»), audit
  `task.runner.site.fallback`. A live ack runner that is only busy keeps its queue.
- **The runner's word.** A claim carries `site` (`aws` | `ack`, from the runner's
  `TASK_RUNNER_SITE`) and `agents` (`TASK_RUNNER_AGENTS`). An old claim with neither is aws, both
  agents. The hub records each runner's last claim in `runner_sites` (owner, site, agents, seen).
- **The hard rule, in the hub.** Claude never runs inside ACK, whatever a runner or a manifest
  says:
  - a runner is ack when it says `ack` **or** its service principal is listed in
    `fleet.task_runner.ack_runners` (give the ACK runner its own token, `svc:tokenman-runner-ack`,
    and list it: a leaked ACK token that claims to be aws is still ack);
  - an ack runner's agents are cut to Codex whatever it says;
  - a Claude row is never placed on ack: refused at the argument, at the store's insert and
    follow-up (`ErrRunnerClaudeInACK`), at `PlaceRunnerTask`, and the claim's own `UPDATE` moves a
    row for an ack claim only `WHERE agent = 'codex' AND placed = 'ack'`;
  - a non-Codex turn an ack claim ever returned is re-queued, never handed out (audit `refused`).
  - Tests: `TestTaskRunnerClaudeNeverReachesACK`, `TestTaskRunnerCNFallsBackToAWS`,
    `TestTaskRunnerSiteAutoAndValidation`; BREAK-IT `task-runner-claude-in-ack`.
- **Scaling.** The aws scaler counts only aws-placed turns; the ack Deployment's replicas are the
  operator's.

### The ACK runner (`deploy/k8s/overlays/ack-sz-cn/task-runner/`)

**How it reaches the hub and the model — the answer.** Both over the AWS hub's public address,
`https://core.tokenman.io`, which is already how the ACK cluster reaches the hub (its
`fleet-credproxy` and provisioner use it, `../README.md`):

- **Hub:** `TASK_RUNNER_HUB_URL=https://core.tokenman.io` — the claim / heartbeat / events routes
  under the runner's own service token (`svc:tokenman-runner-ack`, scope `tasks:run`).
- **Model:** `TASK_RUNNER_CREDPROXY=https://core.tokenman.io` — the runner points Codex at
  `…/v1/proxy/codex`, the hub's public Ingress path to the AWS cluster's `fleet-credproxy`
  (`--direct`). The key is the **per-person pass** the claim hands out for each turn (the task
  owner's `fcp-h*` session pass, providers = `codex`, revoked at the turn's end) — the same pass
  and the same metering as on the aws runner; only the proxy's address differs.
- **Why not the other roads.** The 活页 codex-lane / report-worker reach Codex through the hub's
  `svc` pass (`/v1/svc/pass`, `codexTarget`) — a **service** principal's pass, metered to the
  service, not to a person: wrong for a person's task. The ACK cluster has no credential proxy of
  its own any more (the mainland people's pods use the hub's central proxy too,
  `ack-sz-cn/README.md` «The central route»); the runner stays out of `fleet-workers`.
  If the public path from Shenzhen to the AWS hub proves slow or blocked, the mainland entry the
  活页 workers use is the alternative for both URLs (same routes, same passes) — one env change.

**What keeps Claude out (compliance), layer by layer:** the image (`--target codex`: every
`@anthropic-ai` package deleted, the build fails if anything named `anthropic` / `claude` is
left), the runner (`TASK_RUNNER_SITE=ack` cuts its agents to Codex and never builds the Claude
agent), the hub (the hard rule above — placement, claim, `ack_runners`), and the token (its own
principal, listed in `fleet.task_runner.ack_runners`).

**Its network.** ACK's flannel enforces no NetworkPolicy, so the wall is the pod's
`egress-guard` init container (root with `NET_ADMIN`/`NET_RAW` only, the runner itself has no
capability): its own iptables, nft else legacy, and the pod does not start when neither takes the
rules. Out: the cluster DNS (kube-dns's ClusterIP, port 53) and the public internet. Refused: the Aliyun
metadata address `100.100.100.200`, `10.0.0.0/8` (the VPC — nodes, RDS, Redis: the 活页
databases), `172.16.0.0/12` (the cluster's pod and service ranges both sit in it — every
other namespace, 活页's included), `192.168.0.0/16`, `100.64.0.0/10`, `169.254.0.0/16`; IPv6 out is
dropped. `networkpolicy.yaml` (default deny + DNS + public) says the same for a CNI that enforces
it. The pod sits on the idle node pool (`alibabacloud.com/nodepool-id`
`npd2dc6ce9873c4afea0d28d60ca835bd9`), replicas 0, in namespace `tokenman-runner`.

**Prod steps (each the operator's, in order).** Variables as in `../README.md`:

```sh
NODE_REPO=$(gh variable get NODE_IMAGE_BUILD_REPO)   # ACR VPC endpoint, …/fleet-managed-node
ACR_PUSH=$(gh variable get HUB_PUSH_REPO)            # ACR public endpoint, …/ccquota
SHA=$(git rev-parse --short=12 HEAD)
```

1. **Image** — `gh workflow run release-images.yml -f what=task-runner-codex -f sha=<40-hex>`
   (fleet-ack's buildkitd, the `node-image` role's ACR login, which may push only
   the node image's repository and `TASK_RUNNER_CODEX_REPO`; the run's summary prints the
   digest). By hand instead: build `--target codex` and push to the ACR namespace the cluster already pulls
   from (a pushing ACR login: `docker login "${ACR_PUSH%%/*}"`):
   `docker buildx build --platform linux/amd64 --target codex -t "${ACR_PUSH%/*}/task-runner-codex:$SHA" --push extras/task-runner`
   — or, from the `fleet-ack` runner set, the same build on its in-cluster buildkitd
   (`BUILDKIT_HOST`, `buildctl build --frontend dockerfile.v0 --local context=extras/task-runner
   --local dockerfile=extras/task-runner --opt target=codex --output type=image,name=…,push=true`).
   Read the digest back (`docker buildx imagetools inspect`); the cluster pulls it through the VPC
   endpoint: `IMAGE=${NODE_REPO%/*}/task-runner-codex@sha256:<digest>`.
2. **Identity** — on the hub: `ccquota svc create tokenman-runner-ack --scopes tasks:run`, then
   `ccquota svc token issue tokenman-runner-ack` into a file (printed once).
3. **Namespace + pull Secret** — `kubectl apply -f deploy/k8s/overlays/ack-sz-cn/task-runner/namespace.yaml`;
   add `tokenman-runner` to the ACR password-free plugin's watched namespaces (its
   `acr-configuration` ConfigMap, `watch-namespace`) and check
   `kubectl -n tokenman-runner get secret acr-credential-6731ef77d88edc24b279ebf20860f30f` (a
   hand copy would expire with its token).
4. **Token Secret** — `kubectl -n tokenman-runner create secret generic tokenman-runner-ack --from-file=token=<file>`
   (the file, never a command line), then delete the file.
5. **Apply** —
   `DNS=$(kubectl -n kube-system get svc kube-dns -o jsonpath='{.spec.clusterIP}')` (the egress
   guard's `GUARD_DNS`), then
   `kubectl kustomize deploy/k8s/overlays/ack-sz-cn/task-runner | sed -e "s#acr.invalid/fleet/task-runner-codex:set-by-person\$#$IMAGE#" -e "s#value: set-by-person\$#value: \"$DNS\"#" > /tmp/tr-ack.yaml`,
   check no `set-by-person` / `acr.invalid` is left, `kubectl apply --dry-run=server -f /tmp/tr-ack.yaml`, then
   `kubectl apply -f /tmp/tr-ack.yaml`. Check first that the pool's nodes carry no taint the pod does
   not tolerate (`kubectl describe node` on the two pool nodes).
6. **Settings** — `fleet hub set fleet.task_runner.ack_runners svc:tokenman-runner-ack` FIRST,
   then `fleet hub set fleet.task_runner.sites aws,ack` (optional
   `fleet.task_runner.cn_wait_seconds`, `fleet.task_runner.ack_live_minutes`).
7. **Start** — `kubectl -n tokenman-runner scale deploy/tokenman-runner-ack --replicas=1`; the
   init log says `egress-guard: nft rules in place`, the runner's `(site ack: codex · engines full,light) claiming from …`. Check the wall from the pod:
   `kubectl -n tokenman-runner exec deploy/tokenman-runner-ack -- curl -sS -m 3 http://100.100.100.200/`
   must fail, `curl -sS -m 5 https://core.tokenman.io/healthz` must answer.
8. **First task** — a `session_new` with `agent codex`, `site cn` for an opted-in person: the
   item says `site: cn`, the audit's `task.runner.claim` names `site ack`, and the credential
   proxy's log shows the person's principal with `worker_id runner/rt<n>`.
9. **Back** — `fleet hub set fleet.task_runner.sites aws` (queued cn turns move to aws at once,
   saying so), then scale to 0.

The aws runner's image needs no rebuild for this: a claim with no `site` is aws (both agents).
Rebuild it at the next release so its claims say `site aws` too.

## Engines — full and light

Two engines per turn. **Full** is the road above: the agent's CLI in a throwaway HOME and
directory, its shell in a sandbox. **Light** is for search / fetch / write / deliver work: the
agent's SDK runs **in the runner's own process** — no shell, no files, no sandbox, no directory
for Codex — so one runner takes many at once (`TASK_RUNNER_LIGHT_CONCURRENCY`, default 16, beside
the full slots). Code: hub `tokenledger/hub/api/task_runner_engine.go`, runner
`extras/task-runner/src/light.ts`, `src/ssrf.ts`, `src/fetch.ts`.

- **Light Codex** — `@openai/agents-core` + `@openai/agents-openai` (pinned 0.21.0, not the
  `@openai/agents` umbrella: no realtime package), the Responses API on the Codex subscription
  through the credential proxy's codex road (`<credproxy>/v1/proxy/codex`, the turn's pass as the
  key — the same road and pass as full Codex), `store:false`, streaming. Tools: the hosted
  `web_search`, `web_fetch`, `final_answer`, `escalate` — nothing else. The model class fills the
  Codex backend's empty final output from the streamed items (the 活页 report worker's
  `CodexResponsesModel`, copied) and meters usage. Runs on aws and ack (the codex image carries
  it). Model: the task's, else `TASK_RUNNER_LIGHT_CODEX_MODEL`, else `TASK_RUNNER_CODEX_MODEL`,
  else `gpt-6-sol`.
- **Light Claude** (aws only) — the Claude Agent SDK with our own short `systemPrompt` string (not
  the `claude_code` preset), `settingSources: []`, an empty working directory and config
  directory (removed after), `tools: [WebSearch, WebFetch]`, `allowedTools` those two plus our
  `mcp__light__final_answer` / `mcp__light__escalate` (an in-process MCP server,
  `strictMcpConfig`), `disallowedTools` Bash, Write, Edit, Read, Glob, Grep, NotebookEdit, Task, …,
  and `canUseTool` denying anything off the list. No sandbox: there is no shell to put in one.
  Claude never runs on ack — the rule is the agent's, so it holds for light unchanged (a light
  Claude turn, escalated or not, stays in the aws pool).
- **web_fetch** (Codex's; Claude's WebFetch is Claude Code's own, behind the aws runner's
  NetworkPolicy) — a copy of the 活页 report worker's guarded fetch: http(s) only, no
  `user:pass@`, internal names (`localhost`, single-label, `*.svc`, `*.cluster.local`,
  `*.internal`, …) and non-public literals (private, loopback, link-local incl. 169.254.169.254,
  shared 100.64/10 incl. Alibaba's 100.100.100.200, reserved; IPv6 only 2000::/3) refused before
  any lookup; the name is resolved in the request's own `lookup`, so the addresses checked are the
  ones connected to (DNS rebinding has no gap) and ANY non-public answer refuses; every redirect
  hop is checked again (≤ 4), 15 s, ≤ 2 MB, its own HTTP agents (never a proxy-swapped
  `globalAgent`). The text (≤ 12000 characters) is cached in-process for 30 minutes under the
  normalized URL. ≤ 20 fetches a run.
- **Escalate.** A light run that finds it needs a shell or files calls `escalate` with a reason:
  the run ends, the result carries `escalate`, and the hub puts the SAME turn (words, pool) back
  in the queue on full (`EscalateRunnerTask`: only a running light row, only
  `escalations < 1`), adds a `note` event «the light engine handed this turn to the full engine:
  <reason>» and the light run's `usage` event, revokes the pass, audit `task.runner.escalate`. A
  second escalate in the same turn fails it (`escalate_refused`). A follow-up turn starts at 0.
- **Classification** (hub, at `session_new`, each `session_say` turn, each scheduled run; schedules
  also at create / update): `engine` named by the caller (`auto` · `light` · `full`, an optional
  argument of `session_new` items, `session_say`, `schedule_create` / `schedule_update`) wins;
  else a rule on the words — `python`, `pip`, `script`, `code`, `.py`, `file`, `repo`, `git`,
  `shell`, `bash`, `terminal`, `csv`, `excel` / `xlsx`, `spreadsheet`, `akshare`, `pandas`, `sql`,
  `database`, `pdf`, `chart`, `download`, 代码 / 脚本 / 文件 / 仓库 / 表格 / 数据库 / 下载 / 画图 /
  运行 … ⇒ full; otherwise light. A schedule with a `repo` is full. A schedule stores the answer
  in its spec (`engine`, `engine_set` when the person named it — then a new prompt keeps it).
- **The switch.** `fleet.task_runner.engine` = `full` (default — nothing changes: every turn full,
  an unnamed agent is Claude) · `light`; `fleet.task_runner.engine.<principal>` overrides it for
  one person (`""` removes). Light applies only where the person's switch is light. Then an
  unnamed agent is **Codex** (so the task may run on ack) — a schedule's named agent is kept.
- **No light runner, no light.** A turn the rule calls light runs full when no light-capable
  runner of its pool and agent claimed within `fleet.task_runner.ack_live_minutes` (it says so in
  a note). The leader's sweep moves a queued light turn to full at once when the person's switch
  goes back to full, and after `fleet.task_runner.cn_wait_seconds` with no light runner live
  (`task.runner.engine.fallback`).
- **The runner's word.** A claim carries `engines` (`TASK_RUNNER_ENGINES`, default `full,light`;
  `light` alone = a runner whose node has no shell sandbox — it builds no full agent and has no
  full slots, so every claim says `engines: [light]` (the ACK runner); none = an older runner:
  full only) and `max_full` (its free full slots; none free ⇒ it claims
  `engines: [light]`). A light-capable claim may take up to 32. `runner_sites.engines` records it.
  The claimed turn carries `engine`, and a light turn after the first carries `history` (the
  conversation's last 8 lines and answers: a light run keeps no thread).
- **Usage.** Every result's `usage` becomes one `usage` event (`kind usage`, JSON with `engine`,
  `agent` and the numbers: Codex `input_tokens` · `cached_input_tokens` · `output_tokens` ·
  `model_calls` · `searches` · `fetches`; Claude its result's usage) — so light and full can be
  compared per run: `SELECT text FROM runner_task_events WHERE kind = 'usage'`.
  **My usage** and the team summary count shared tasks from the gateway ledger.
  Each row must match the person and the task's `runner/rt<n>` worker id.
  A remote gateway can take one ledger sync to appear. Input, cache writes and
  output count toward the total. Cache reads are excluded. Never add SDK usage
  events to the ledger. Personal nodes keep their existing transcript totals.
- Tests: hub `task_runner_engine_test.go` (`TestTaskRunnerEngineClassify`,
  `TestTaskRunnerEngineOffAddsNothing`, `TestTaskRunnerLightCodexTurn`,
  `TestTaskRunnerLightClaudeNeverOnACK`, `TestTaskRunnerEscalate`,
  `TestTaskRunnerLightFallsBackToFull`, `TestTaskRunnerEngineSettings`,
  `TestTaskRunnerScheduleEngine`); runner `test/light.test.ts` (SSRF: literals, a private
  answer among public ones, a redirect to metadata, DNS rebinding against a live local server;
  light Claude has no Bash when the prompt asks for it; escalate / final on both; the two slot
  pools) and `test/light-sdk.test.ts` (the real Agents SDK against a fake Responses endpoint;
  skipped without node_modules). BREAK-IT `task-runner-light-escapes`; the
  `task-runner-crosses-people` drill runs one light Codex and one light Claude turn.

### Turning light on

1. Roll the runner images that carry it (both: the aws `full` target and the ack `codex` target).
   Their start line says `engines full,light`.
2. `fleet hub set fleet.task_runner.engine.<principal> light` for one person first; check a
   search-type task opens with `engine: light`, an `rt<n>` `usage` event says `"engine":"light"`,
   and a code-type task opens `engine: full`. **A full turn's check must prove a command ran**,
   never arithmetic a model does in its head: ask for the output of `uname -m` and
   `cat /proc/sys/kernel/random/boot_id`, and look for its `tool` event (a Claude `Bash …` step)
   — a turn whose sandbox failed answers anyway, saying so in words. Escalate the same way: a
   light turn told it must run a shell command hands over (`note` «the light engine handed this
   turn to the full engine»), and the full turn's answer carries the command's real output.
3. Backfill: nothing to run by hand — with the switch light for a person, the leader's schedule
   pass gives each of their runner-bound schedules that has no `engine` the rule's answer (spec
   revision unchanged, audit `schedule.runner.engine`). To see it:
   `SELECT id, json_extract(spec,'$.engine') FROM fleet_schedules WHERE endpoint = 'task-runner'`
   (Postgres: `spec::json->>'engine'`).
4. Everyone: `fleet hub set fleet.task_runner.engine light`. Back: `fleet hub set
   fleet.task_runner.engine full` (queued light turns move to full at once, saying so).

## Not in P1

Moving people off their pods, deleting pods, billing changes.

## Risks

- A task's shell runs as the runner's uid. The runner's service token is read from a file at
  start and is never in a child's environment; the Claude sandbox and Codex's bwrap sandbox put
  the shell in its own PID namespace (no `/proc/<runner>/environ`) and the Claude sandbox
  denies reading the token's mount. Where the node has no user namespaces the sandbox cannot
  start and the runner refuses Claude/Codex shell work rather than run it unsandboxed
  (`TASK_RUNNER_REQUIRE_SANDBOX=1`, default).
- A token leak lets its holder claim (and so read) queued tasks: the token's only scope is
  `tasks:run`, it is revocable at once (`ccquota svc revoke`), and every claim is one audit row.
