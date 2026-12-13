# A second, internal hub for conversations (Tokenman P3 «conversations go home»)

The cloud hub becomes a **task hub**. It keeps the API, MCP, OAuth, sign-in,
payments, the task runner, schedules, service tenants with their model passes,
and the credential proxy. Conversations move to an **internal hub** on the
owner's always-on Mac: the fleet client, the web chat, the terminal attach and
the ssh relay. Only two people use conversations: the owner and one member.

This page has two parts:

- **The code**, already merged. `CCQUOTA_PROFILE=task` on the cloud hub
  (`tokenledger/hub/api/hub_profile.go`).
- **The runbook.** Steps are ordered so the owner's daily fleet never stops,
  and each step can be undone on its own.

Names used below are placeholders, because this repo is public. The operator's
own values are listed in the plan page (Tokenman plan, P3).

| Placeholder | What it is |
|---|---|
| `$CLOUD` | the cloud hub's URL (`https://core.<domain>`) |
| `$HUB_MAC` | the always-on Mac that hosts the internal hub. A managed machine: at step 6 the whole machine, every login on it included, joins `$INTERNAL`. |
| `$TEST_MAC` | the second Mac: managed, with the owner's login, and no service login |
| `$LAPTOP` | the owner's laptop: a client only |
| `$INTERNAL` | the internal hub's URL: `https://<HUB_MAC>.<tailnet>.ts.net`, reachable on the tailnet only |
| `$OWNER` | `gh:2718137` — the owner. Two logins: the Mac login and the laptop login. |
| `$MEMBER` | `gh:2987262` — the member. One login on `$HUB_MAC`; today their home is cloud pod `u-uhrd2v5y5s` (login `fleetu23`). |
| `$SVC_LOGIN` | the service login on `$HUB_MAC` (`fleetsvc1`). It served `svc:*` runs for `$CLOUD`; it does not stay there once `$HUB_MAC` moves (step 6). |
| `$PROBE` | `p:d0ff3f93-6801-43e1-8006-2921f17ada00`, the status page's probe person |

## End state

```
                 cloud hub ($CLOUD, CCQUOTA_PROFILE=task)
   MCP · OAuth · sign-in · pay · task runner · schedules · svc tenants · credproxy
        │ ops link (unchanged)
        ▼
   k3s: task runner, fleet-credproxy
        (+ svc:* runs, if they are wanted back: in the cluster, CCQUOTA_FLEET_SVC_CLUSTER)

                 internal hub ($INTERNAL, full profile, tailnet only)
   fleet client · webchat · attach · ssh relay · entry homes · its own pool
        │ machine link                              │ machine link
        ▼                                           ▼
   $HUB_MAC (whole machine)                     $TEST_MAC (whole machine)
     owner login, member login (account adopt)
        ▲
        └── clients: $LAPTOP, the owner's other devices, the member's device
```

No Mac stays enrolled in `$CLOUD`.

The rule: **one machine belongs to one hub, and every login on it follows.**
A managed Mac has one machine agent, so it has one hub. A login is never moved
on its own. To move a login, move its whole machine
(`sudo fleet node install --join <code> --hub <url>`), then `account adopt` the
login. A login's own `fleet node join` to a hub other than its machine's is
refused (`machine_hub_guard` in `bin/fleet-node-join.sh`, PR #5849, BREAK-IT
`login-hub-split`).

Why: on 2026-12-04 step 6 released two logins from `$HUB_MAC`'s machine agent
and joined each one to `$INTERNAL` on its own, while the machine stayed on
`$CLOUD`. This broke four things:

- **Schedules.** A hub sends schedules only to a link that says `schedule_v1`.
  Only a tenant of a machine agent says it: `serviceLogCapable()` and a
  non-empty `ServiceCtl`, which only `node_machine.go` sets. So the two logins
  sat at `pending · runtime upgrade pending` on `$INTERNAL`. Meanwhile the
  machine agent, still on `$CLOUD`, kept running their scheduled jobs. Each job
  did its work, then failed to report: exit 2, and a `service_failed` alert on
  `$CLOUD`.
- **Resident services.** Their services kept restarting in the machine agent
  (rc=2).
- **The entry port.** The entry port stopped accepting them.
- **Records and task numbers.** The copied `fleet_ids` named the old endpoint
  ids, so every update was refused (`refused:DUPLICATE_ID`). Both hubs issued
  task numbers, and two of them collided.

## What must stay enrolled in the cloud hub (critical)

| Need | Where it runs | Requirement | How this runbook keeps it |
|---|---|---|---|
| `svc:*` runs (Claude for service tenants) | today: `NodeSvcRunner` on `fleet.svc.logins` = `$HUB_MAC:$SVC_LOGIN` (`svc_runner_node.go`) | a runner linked to `$CLOUD` | **Not kept on a Mac.** `$HUB_MAC` moves to `$INTERNAL` as a whole machine (step 6), and `$SVC_LOGIN` goes with it. On `$CLOUD`, `fleet.svc.logins` is cleared and the service login is retired; `fleetsvc1` had run no service task in 40 days. To bring service runs back, run them in the cluster: set `CCQUOTA_FLEET_SVC_CLUSTER=<cluster>` and drop `CCQUOTA_FLEET_SVC_RUNNER=node`, because the hub refuses to start with both (docs/dev/FLEET-HUB.md «A service run's environment»). The cluster's egress must be one Claude allows; that is why the runs went to a Mac in the first place («On the Mac mini's service logins»). **Never split a machine to keep them.** |
| Model passes for service runs | today: the shared cred proxy of `$HUB_MAC`'s machine agent (`fleet-credsep.py`), resolving against `$CLOUD` | follows the runner | in the cluster, the run's pass goes through the in-cluster credential proxy, the same way as the task runner's. Nothing on-prem. |
| Model passes for the task runner | the in-cluster `fleet-credproxy`, resolving `/v1/fleet/credproxy/resolve` on `$CLOUD` (docs/dev/TASK-RUNNER.md «The model pass») | nothing on-prem | none needed. The profile leaves the ops link and the task runner untouched. |
| Status page: vantage probes | `bin/fleet-vantage-probe.py` POSTs `/v1/health/vantage` with an agent key | nothing enrolled | none needed |
| Status page: `relay` component | `$CLOUD` dials its own `ReachCanaryPath` | that route is served | the profile does **not** close `/v1/node/peer-relay-canary` (`TestTaskProfileGate`) |
| Status page: `schedules` component | real scheduled runs of `$PROBE`. `fleet.task_runner.$PROBE=off`, so they start on a node, today a login on a cloud-enrolled machine. | the login that runs them stays on `$CLOUD` | step 0b moves `$PROBE` onto the task runner, so it needs no node at all |
| Subscription refresh | the hub's vault (relay or admin node where egress is refused) | `$CLOUD` keeps every subscription the runner and the service runs use | see «Subscriptions» below: a subscription lives in exactly one hub |

What the cloud hub stops serving once `CCQUOTA_PROFILE=task` is set (step 9):

- **Person pods:**
  - No spares are kept and no pods are provisioned (`sparesOn` is false, which also closes `placeOnCluster`).
  - Nothing is put to sleep, woken, rolled to a new release, or moved along the release channel.
- **Routes** (they answer `404 {"error":"task_profile"}`):
  - web chat: `/v1/chat/*`, the chat relay's data half, chat timing
  - the terminal: `/v1/term/*`, the attachment connect, and their data halves
  - the ssh relay: `/v1/ssh-relay/connect`, `/v1/node/ssh-relay`, `/v1/node/peer-relay`, `/v1/fleet/ssh-relays`
  - the door's node routes: `door-home`, `door-session`, `entry-routes`
  - the pods' admin routes: `user-pods/wake|sleep`, `pod-channel`
- **Other:** the door's DNS records and the park census in the machine views.

Every other `/v1/node/*` route stays. A machine still enrolled in `$CLOUD`
keeps working exactly as before; after step 6 there is none.

## The internal hub

- **Program.** The same `ccquota` as `$CLOUD`, from the **stable** commit. Run
  it as a container in the Mac's existing Docker VM. Build the image with
  `bin/fleet-client-pack.sh && docker build -t ccquota:<sha7> tokenledger/`
  from a checkout at `refs/tags/stable`. The image carries the client pack and
  the node dist, so `/install` and `fleet node join` work. A plain `go build`
  does not: `/install` answers 503.
- **Database: its own Postgres 16**, as a sibling container with a named
  volume, bound to the Docker network only. Postgres rather than SQLite because
  the data copy below is Postgres → Postgres with `\copy`, in the same dialect
  as `$CLOUD`. Back it up nightly with `pg_dump -Fc`, kept 14 days, into the
  home folder that is synced off the machine.
- **Address.** The hub listens on `127.0.0.1:8787`.
  `tailscale serve --bg --https=443 http://127.0.0.1:8787` publishes it as
  `$INTERNAL`, with a real certificate, on the tailnet only. Set
  `CCQUOTA_FLEET_PUBLIC_URL=$INTERNAL`.
- **Releases.** Set `CCQUOTA_FLEET_UPSTREAM_HUB=$CLOUD`. Machines joined here
  follow the same signed stable that `$CLOUD` publishes, so the internal hub
  holds no signing key. Leave `CCQUOTA_FLEET_RELEASE_KEY` and `_ROOT` unset.
- **SSH CAs: reuse `$CLOUD`'s.** Mount the same user CA
  (`CCQUOTA_FLEET_SSH_CA_KEY`) and host CA (`CCQUOTA_FLEET_SSH_HOST_CA_KEY`)
  key files, copied out of the `$CLOUD` Secret into a 0600 directory on
  `$HUB_MAC`.
  - Why: `$HUB_MAC` and `$TEST_MAC` keep the sshd trust their machine agents
    wrote from `$CLOUD`. With one CA, certificates from either hub are accepted
    everywhere, `known_hosts` entries stay valid, and moving back needs no key
    change.
  - A later rotation is optional. See «Open decisions».
- **Sign-in.**
  - Create a GitHub OAuth app whose callback is `$INTERNAL/auth/github/callback`.
  - Set `CCQUOTA_GITHUB_CLIENT_ID`, `CCQUOTA_GITHUB_CLIENT_SECRET` and
    `CCQUOTA_GITHUB_ADMINS=<owner's GitHub login>`.
  - The member signs in with GitHub too. Their principal is the same
    `gh:2987262`.
  - No WeChat and no payments here.
- **Session keys.** Give it its own `CCQUOTA_SESSION_SECRET`,
  `CCQUOTA_FLEET_SESSION_CRED_KEY` and `CCQUOTA_FLEET_ACCOUNT_KEY`. Generate new
  ones; never copy them from `$CLOUD`. Passes from one hub then mean nothing to
  the other.
- **Profile.** Leave `CCQUOTA_PROFILE` unset. This is the full hub.
- **Settings to put first:**
  - `fleet.auto_assign=off` (no pods here)
  - `fleet.spares=off`
  - `fleet.task_runner=off`
  - `user.<id>.machine_login` for both people

### Subscriptions

**A subscription lives in exactly one hub.** Two hubs that refresh the same
OAuth refresh token rotate it out from under each other. The internal hub
starts with an **empty pool**.

The owner connects the subscriptions meant for conversations on `$INTERNAL`
(`/app/me` → 我自己的订阅, in their own browser). Then they remove those same
subscriptions from `$CLOUD`'s pool. Everything the task runner and the service
runs use stays on `$CLOUD`.

Which subscriptions go home is the owner's call (open decision 1).

### Data copied from `$CLOUD` (one snapshot, read-only on `$CLOUD`)

**Nodes, certificates and devices are not copied:** machines and clients enroll
fresh, so nothing links to two hubs at once. Credentials, pods, service and
runner rows, payments, usage and alerts are not copied either.

Only the two people's own records are copied, so the `T<n>` and `ids` stamped
on their windows resolve on the new hub. The reapers read «closed» from the
record (`fleet_task_closed`): an unknown `T<n>` must not look closed.

| Table | Filter |
|---|---|
| `fleet_tasks` | `owner IN ($OWNER,$MEMBER)` |
| `fleet_ids` | `owner IN (…)` |
| `fleet_id_natives`, `fleet_id_results` | `id IN (SELECT id FROM fleet_ids WHERE owner IN (…))` |
| `fleet_schedules`, `fleet_schedule_runs` | `owner IN (…)` |
| `fleet_worker_records` | `owner IN (…)` |
| `fleet_session_archives`, `fleet_history_hides` | `owner IN (…)` |
| `fleet_home_bases`, `fleet_person_bundles` | `principal IN (…)` |
| `fleet_entry_names` | `person IN (…)` |
| `fleet_team_bundles` | all rows (the team layer's versions) |
| `fleet_settings` | `key LIKE 'user.gh:2718137.%' OR key LIKE 'user.gh:2987262.%'`, plus each person's `fleet.machine_allow.*` / `fleet.reap*` keys |

Entry homes are **set**, not copied. The machine names change, and each step
below sets the home it moves to.

**Endpoint ids.** Three copied columns name the endpoint that owns a row:
`fleet_ids.endpoint_id`, `fleet_tasks.execution_endpoint` and
`fleet_schedules.endpoint` (and `fleet_schedule_runs.endpoint` for its
history).

- **Preferred: keep the ids.** A login that `account adopt` takes back keeps
  its own token, so it keeps its endpoint id, and the copied rows stay valid.
- **If a node registers with a new endpoint id,** rewrite those columns from
  the old id to the new one on `$INTERNAL` before the node's first push. If you
  don't, the hub refuses every update to those records
  (`store.ApplyFleetIDEvents` → `ErrIDDuplicate`, audited as
  `refused:DUPLICATE_ID`). The records stop moving, and the reapers read stale
  state.

How to copy:

1. Run `ccquota hub --check` once against the empty internal database. That
   creates the schema.
2. On `$CLOUD`'s box (SSM), run one
   `psql "$DB_URL" -c "\copy (SELECT * FROM <t> WHERE <filter>) TO STDOUT WITH CSV HEADER"`
   per table.
3. Carry the CSVs over, then load each with
   `\copy <t> FROM '<file>' WITH CSV HEADER`.
4. Move every serial past the copied ids:
   `SELECT setval(pg_get_serial_sequence('<t>','id'), (SELECT max(id) FROM <t>))`
   for each table with an `id` serial (`fleet_tasks` and `fleet_ids` at least).
5. Check that the row counts match the `SELECT count(*)` of the same filters.

Take the snapshot **after** the switching window has opened (below). A task or
schedule run created on `$CLOUD` after the snapshot is lost.

## The switching window

The switching window opens before step 2 and lasts until both people's
clients and nodes are on `$INTERNAL`, which is after steps 5–7.

**During the window, only one hub may issue task numbers for these two
people.** `T<n>` is each hub's own serial. Two hubs that both take new tasks
hand out the same numbers to different tasks, and on 2026-12-04 `T1657` and
`T1658` collided. So:

- **Freeze `$CLOUD` for the two people.** No new tasks for them there: their
  devices don't dispatch to it, and nobody starts work for them on it. Their
  schedules on `$CLOUD` are disabled; they run from `$INTERNAL` once copied.
  The hub has no switch for this, so it is the operator's discipline, and it
  is why the window should be short.
- **Leave a gap in the serial.** At copy step 4, set `fleet_tasks`' serial well
  past `$CLOUD`'s current maximum, for example `max(id) + 1000`. Then a task
  that slips through on `$CLOUD` still cannot collide.
- **Close the window** only after every client of both people and every node
  that runs their sessions links to `$INTERNAL`. Then run «After the switch:
  checks».

## The steps

The owner's fleet keeps working at every step:

- Before step 5, everything is on `$CLOUD`, unchanged.
- From step 5 on, the owner works through `$INTERNAL` with sessions on
  `$TEST_MAC`.
- From step 6, sessions are on `$HUB_MAC` too.

Each step lists how to check it and how to undo it.

### 0. Merge the profile (this PR). The cloud keeps its full profile.

- `CCQUOTA_PROFILE` is unset everywhere, so nothing changes (`TestTaskProfileOffAddsNothing`).
- **Undo:** none needed.

### 0b. Put the status probe on the runner

- **Do:** delete the `fleet.task_runner.$PROBE=off` override, so `fleet.task_runner=all` covers it.
- **Check:** the status page's `schedules` component stays green across two schedule periods.
- **Undo:** set the override back to `off`.

### 1. Stand up `$INTERNAL`, empty

- **Do:**
  - Start the Postgres and hub containers (both with `--restart unless-stopped`).
  - Run `tailscale serve`.
  - Sign in as the owner. Put the first settings in place.
- **Check:**
  - `curl $INTERNAL/version` names stable's commit.
  - `/install` answers 200.
  - From another tailnet machine, `/healthz` answers ok.
- **Undo:** `tailscale serve --https=443 off`, then stop both containers. Nothing else knows it exists yet.

### 2. Copy the people's records

- **Do:** the snapshot above.
- **Check:** the row counts match.
- **Undo:** drop and recreate the internal database. `$CLOUD` was only read.

### 3. The internal pool

- **Do:**
  - The owner connects the conversation subscriptions on `$INTERNAL`.
  - Then remove them from `$CLOUD` (`/admin` → 订阅 → 断开).
- **Check:**
  - `$INTERNAL` `/admin` shows each subscription's window.
  - `$CLOUD` still answers a task-runner run and a service run. Both use what is left there.
- **Undo:** disconnect on `$INTERNAL`, reconnect on `$CLOUD`.

### 4. `$TEST_MAC` joins `$INTERNAL` as a whole machine

1. On `$CLOUD`, mark it: `fleet-node-maintenance.sh enter --reason 'moving to internal hub'`.
2. Evacuate its sessions to `$HUB_MAC`: `fleet-evacuate.sh` per login. Wait until `/nodes` shows none, or only working sessions.
3. Mint a 托管 join code on `$INTERNAL` `/nodes`, then run
   `sudo fleet node install --join <code> --hub $INTERNAL`. The install converges in place: a new machine token, the same runtime.
4. Set the owner's login on it as their machine login on `$INTERNAL`.
5. On `$CLOUD`, retire the old enrollment: `/nodes` → 下线, or `POST /v1/fleet/nodes/retire`.

- **Check:** `$INTERNAL` `/nodes` shows `$TEST_MAC` online and managed, and the doctor is green.
- **Undo:** run `sudo fleet node install --join <code from $CLOUD> --hub $CLOUD` again, then `fleet-node-maintenance.sh leave`.

### 5. The owner's clients move to `$INTERNAL`

- **Do:**
  - On `$LAPTOP`, run `fleet logout --keep-node`, then `fleet login --hub $INTERNAL`. This rewrites `FLEET_HUB_URL` in `fleet.conf` `[common]`, and `fleet.conf.bak` is kept.
  - On `$INTERNAL`, set the owner's entry home to `$TEST_MAC`/`<owner login>`.
- **Check:**
  - `fleet` opens the list.
  - A new session starts on `$TEST_MAC`.
  - `/app` web chat answers on `$INTERNAL`.
  - `fleet connect --proxy` (the ssh relay) works with the tailnet route pinned off: `fleet route $TEST_MAC relay`.
  - The owner's sessions on `$HUB_MAC` are still reachable through `$CLOUD` from any device not yet moved.
- **Undo:** `fleet logout --keep-node && fleet login --hub $CLOUD`. `$TEST_MAC` can go back with step 4's undo.

### 6. `$HUB_MAC` joins `$INTERNAL` as a whole machine

This is the same road as step 4. Its logins come along under the machine
agent. **Do not release a login and join it on its own.** That road is refused
now (see «End state»), and it is what broke on 2026-12-04.

1. On `$CLOUD`, mark the machine: `fleet-node-maintenance.sh enter --reason 'moving to internal hub'`.
2. Stop service runs on `$CLOUD`: clear `fleet.svc.logins`. `$SVC_LOGIN` will not be on `$CLOUD` any more. To get service runs back, run them in the cluster (see «What must stay enrolled»).
3. Mint a 托管 join code on `$INTERNAL` `/nodes`, then run
   `sudo FLEET_ADMIN_KEY_REPIN=1 fleet node install --join-file <file with the code> --hub $INTERNAL`
   (`--join <code>` works too).
   - Why `FLEET_ADMIN_KEY_REPIN=1`: the 管理员座位 step pins the hub's account key once, and `$INTERNAL` has its own (see «Known traps»).
   - The install converges in place: a new machine token, the same runtime.
4. Take the logins back under the machine agent:
   `sudo <root>/current/bin/fleet-node-supervisor.py account adopt <owner login>`, then the same for `<member login>`.
   - `account adopt` keeps each login's own token, so it keeps its endpoint id.
   - A login whose link the hub refuses shows `lane <login> 令牌失效` in the daemon's `status`. Give it a new token with `account adopt <login> --rejoin`. Then its endpoint id is new: rewrite the copied rows («Endpoint ids» above).
5. Set the owner's entry home to `$HUB_MAC`/`<owner login>` on `$INTERNAL` if they want it there rather than on `$TEST_MAC`.
6. On `$CLOUD`, retire the old enrollments: the machine, its login endpoints and `$SVC_LOGIN` (`/nodes` → 下线). Then deactivate `$SVC_LOGIN`.

- **Check:**
  - `$INTERNAL` `/nodes` shows `$HUB_MAC` online and managed, with both logins online under it, and the doctor is green.
  - Their schedules show `synced` on `$INTERNAL`, not `pending · runtime upgrade pending`.
  - The daemon's `status` has no `lane … 令牌失效` and no account task failing with rc=2.
  - `$CLOUD` `/nodes` no longer shows `$HUB_MAC`, and no `service_failed` alert arrives there.
  - The task runner still runs a task on `$CLOUD`.
  - Then everything in «After the switch: checks».
- **Undo:** step 4's undo for this machine. Run `sudo FLEET_ADMIN_KEY_REPIN=1 fleet node install --join <code from $CLOUD> --hub $CLOUD`, `account adopt` both logins again, set `fleet.svc.logins` back, then run `fleet-node-maintenance.sh leave` on `$CLOUD`.

### 7. The member moves off cloud pod `u-uhrd2v5y5s`

The member still uses this pod, so this step needs a slot they agree to (open
decision 3).

1. **Snapshot the pod's disk.** Take a PVC snapshot or a tar through the ops link: `kubectl -n fleet-workers exec u-uhrd2v5y5s -c fleet -- tar czf - -C /home/fleetu23 .claude/projects <worktrees>`. Do this **before** anything else.
2. Unpack it into the member's login on `$HUB_MAC`: `~/.claude/projects/` under the new path's encoded name, and the worktrees re-cloned from origin with their branches. Their open conversations resume there with `claude --resume <id>`, the same recipe as a cross-machine move.
3. On `$INTERNAL`, set the member's entry home to `$HUB_MAC`/`<member login>`.
4. The member runs `fleet login --hub $INTERNAL` on their device. Their device must be on the tailnet (open decision 2).
5. Leave the pod **asleep**, not deleted: `user-pods/sleep` on `$CLOUD` while the full profile is still on.

- **Check:** the member opens their resumed sessions and a new one from their device.
- **Undo:** wake the pod on `$CLOUD`, set their entry home back to `u-uhrd2v5y5s`/`fleetu23`, and they log in to `$CLOUD` again.

### 8. The owner's asleep pod `u-ibf4zwpn8k`

- **Do:**
  - Snapshot its disk as in step 7.1 and keep the snapshot.
  - Leave the pod asleep. Deleting it (`sendClusterDestroy` from `/admin` 机器) waits for open decision 4.
- **Undo:** the pod is still there; wake it.

### 9. Turn the cloud into the task hub

This step comes only after steps 5–7: no person's client, home or chat points
at `$CLOUD` any more.

- **Do:** one PR adds
  `- { name: CCQUOTA_PROFILE, value: task }` to
  `deploy/k8s/overlays/aws-k3s/hub/deployment-env.yaml`. The train ships it.
  The hub logs `profile task (CCQUOTA_PROFILE): …` at start.
- **Check:**
  - `$CLOUD/v1/chat/x` answers 404 `task_profile`.
  - MCP `session_new` runs through the task runner.
  - If service runs were brought back in the cluster, a `svc:*` run completes.
  - `/app/me/plan` loads and a WeChat Pay order can be created (not paid).
  - The status page is all green after 10 minutes.
- **Undo:** revert that PR. Or, at once, run `kubectl -n fleet-hub set env deploy/ccquota-hub CCQUOTA_PROFILE-` over SSM. The next train puts the overlay back the way the repo says.

### 10. Afterwards

- With the cloud on the task profile, the pods from steps 7 and 8 are no longer woken or rolled by anyone. Delete them once open decision 4 says so. Their snapshots stay.
- `fleet.spares` / `fleet.auto_assign` on `$CLOUD` may be set to `off`. With the profile on, they are already inert.

## After the switch: checks

Run these once both people's clients and nodes are on `$INTERNAL`, and again
the next day:

- [ ] **No live session closed by mistake.** As each login on each machine,
  `fleet-id.sh live --dry` reports 0 closes.
- [ ] **No refused records.** `fleet_audit` on `$INTERNAL` has no new
  `refused:DUPLICATE_ID` since the switch. One means a node pushed under an
  endpoint id the copied rows do not name: see «Endpoint ids».
- [ ] **Schedules synced.** Every `fleet_schedules` row of both people on
  `$INTERNAL` is `synced`. A `pending` row's node is not a machine agent's
  tenant.
- [ ] **Credentials leased.** The node log on each machine has
  `credentials: leased claude=… codex=…` from `$INTERNAL`.
- [ ] **The list matches the machines.** Each row in `fleet ls` matches a real
  tmux window, and each fleet window shows up in `fleet ls`.

## Known traps

- **The 管理员座位 step needs `FLEET_ADMIN_KEY_REPIN=1`.** It pins the hub's
  account key (`/v1/fleet/account-key`) once. `$INTERNAL` has its own account
  key, so a machine moving to it refuses that step unless the install runs
  with `FLEET_ADMIN_KEY_REPIN=1`. Moving back to `$CLOUD` needs the same.
- **A `PUT` of the desired state is not read until the installer runs again.**
  `<state>/expected.json` is written by `fleet node install`'s 期望状态 step
  only. After a `PUT` of a machine's desired state on the hub (accounts,
  release), run `sudo fleet node install --hub <url>` again. With a token the
  hub still accepts, no code is needed.

## Rollback in one table

| From | To get back |
|---|---|
| 9 | Drop `CCQUOTA_PROFILE`. The cloud is full again: routes, pods' sleep and wake. Merging back into one hub for good: see «Merging back into one hub». |
| 7 | Wake the pod and set the member's home back. Their client logs in to `$CLOUD`. |
| 6 | Re-join `$HUB_MAC` as a whole machine to `$CLOUD` (`FLEET_ADMIN_KEY_REPIN=1`), `account adopt` both logins, then set `fleet.svc.logins` back. |
| 5 | `fleet login --hub $CLOUD` on each client. |
| 4 | Re-join `$TEST_MAC` to `$CLOUD` with a code from there. |
| 3 | Reconnect the subscriptions on `$CLOUD`. |
| 1–2 | Stop and delete the internal containers and volume. |

## Merging back into one hub (the reverse)

When `$INTERNAL` is retired and `$CLOUD` becomes the only hub again, undo the
split in this order:

1. **Machines.** On each machine, `sudo fleet node install --join <code from $CLOUD> --hub $CLOUD`
   (a trusted, managed code; `FLEET_ADMIN_KEY_REPIN=1` on a machine with an admin
   seat). The machine vouches for its own logins' move (`account follow-hub`), so
   no login needs a browser. A key `$CLOUD` still holds for an earlier endpoint is
   set aside and replaced (`key_taken`). An earlier root endpoint still live there
   is a twin: retire it first (see CREDGATE-CUTOVER «回退»).
2. **People's records.** Stop `$INTERNAL`'s hub container, then
   `ccquota db move-principals --from <internal db> --to <cloud db> --principal … --machines …`:
   a dry run first, then `--yes`, then `--yes` again.
3. **The profile.** Drop `CCQUOTA_PROFILE` from
   `deploy/k8s/overlays/aws-k3s/hub/deployment-env.yaml` (at once:
   `kubectl -n fleet-hub set env deploy/ccquota-hub CCQUOTA_PROFILE-`). The
   conversation routes come back on `$CLOUD`.
4. **People's pods stay off** through the fleet setting `fleet.spares=off` on
   `$CLOUD`, not through the profile.
5. **Credential proxies.** On each machine whose shared credential proxy was
   started before step 1, run
   `sudo fleet-credsep.py machine reload`. A proxy reads its central address
   (`FLEET_CRED_CENTRAL_URL`, else the login's `node.env` hub) once, at start.

Keep `$INTERNAL`'s containers and volume until the checks above pass on `$CLOUD`.

## Open decisions (the owner's)

1. **Which subscriptions go home.** Each one lives in one hub only. Proposed: the owner's personal subscriptions go to `$INTERNAL`. The shared pool that serves the task runner and `svc:*` stays on `$CLOUD`.
2. **How the member reaches `$INTERNAL`.** Either add their device to the tailnet with a Tailscale share of the one machine (proposed), or publish `$INTERNAL` on a public name, which brings back the exposure P3 removes.
3. **When the member moves (step 7).** They use pod `u-uhrd2v5y5s` every day. The move needs a slot they agree to.
4. **Deleting the two cloud pods** after their snapshots are taken, and after how many days.
5. **Rotating the shared SSH CA** later, so the two hubs stop sharing a signer. Optional, because both are the owner's. Without it, a certificate `$CLOUD` still signs (`/v1/fleet/cert` stays open on the task profile) is accepted on the moved logins.
