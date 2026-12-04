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
| `$HUB_MAC` | the always-on Mac that hosts the internal hub. It is also the managed machine whose service login serves `svc:*` runs. |
| `$TEST_MAC` | the second Mac: managed, with the owner's login, and no service login |
| `$LAPTOP` | the owner's laptop: a client only |
| `$INTERNAL` | the internal hub's URL: `https://<HUB_MAC>.<tailnet>.ts.net`, reachable on the tailnet only |
| `$OWNER` | `gh:2718137` — the owner. Two logins: the Mac login and the laptop login. |
| `$MEMBER` | `gh:2987262` — the member. One login on `$HUB_MAC`; today their home is cloud pod `u-uhrd2v5y5s` (login `fleetu23`). |
| `$SVC_LOGIN` | the service login on `$HUB_MAC` (`fleetsvc1`) |
| `$PROBE` | `p:d0ff3f93-6801-43e1-8006-2921f17ada00`, the status page's probe person |

## End state

```
                 cloud hub ($CLOUD, CCQUOTA_PROFILE=task)
   MCP · OAuth · sign-in · pay · task runner · schedules · svc tenants · credproxy
        │ machine link (unchanged)                   │ ops link (unchanged)
        ▼                                            ▼
   $HUB_MAC machine agent ── $SVC_LOGIN          k3s: task runner, fleet-credproxy
   (+ its shared cred proxy, updater)

                 internal hub ($INTERNAL, full profile, tailnet only)
   fleet client · webchat · attach · ssh relay · entry homes · its own pool
        │ per-login agents                        │ machine link
        ▼                                         ▼
   $HUB_MAC: owner login, member login        $TEST_MAC (whole machine)
        ▲
        └── clients: $LAPTOP, the owner's other devices, the member's device
```

The rule for each machine and login: **it belongs to the hub its agent links
to.** A managed Mac has one machine agent, so it has one hub. Moving a login on
`$HUB_MAC` without moving the machine means taking that login out of the
machine agent (`account release`) and giving it an agent of its own.

## What must stay enrolled in the cloud hub (critical)

| Need | Where it runs | Requirement | How this runbook keeps it |
|---|---|---|---|
| `svc:*` runs (Claude for service tenants) | `NodeSvcRunner` on `fleet.svc.logins` = `$HUB_MAC:$SVC_LOGIN` (`svc_runner_node.go`). Service passes are Claude only on a Mac. | `$HUB_MAC`'s **machine agent** and `$SVC_LOGIN` stay linked to `$CLOUD`. | `$HUB_MAC` never re-joins. Only the owner and member logins are released from it (step 6). |
| Model passes for service runs | the shared cred proxy of `$HUB_MAC`'s machine agent (`fleet-credsep.py`), resolving against `$CLOUD` | the machine agent stays on `$CLOUD` | same as above |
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

Every other `/v1/node/*` route stays, so `$HUB_MAC`'s machine agent and
`$SVC_LOGIN` work exactly as before.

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
  - Why: a released login on `$HUB_MAC` keeps the sshd trust its machine agent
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
| `fleet_worker_records` | `owner IN (…)` |
| `fleet_session_archives`, `fleet_history_hides` | `owner IN (…)` |
| `fleet_home_bases`, `fleet_person_bundles` | `principal IN (…)` |
| `fleet_entry_names` | `person IN (…)` |
| `fleet_team_bundles` | all rows (the team layer's versions) |
| `fleet_settings` | `key LIKE 'user.gh:2718137.%' OR key LIKE 'user.gh:2987262.%'`, plus each person's `fleet.machine_allow.*` / `fleet.reap*` keys |

Entry homes are **set**, not copied. The machine names change, and each step
below sets the home it moves to.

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

### 6. `$HUB_MAC`: the owner's and the member's logins move; the machine and `$SVC_LOGIN` stay

For each of the two logins:

1. Run `sudo fleet-node-supervisor.py account release <login>`. The login gets its own LaunchAgents back from the attic and its own copy of the runtime.
2. As that login, run `fleet node join --hub $INTERNAL` with a plain join code minted on `$INTERNAL`. That gives it a per-login agent and `node.env` linked to `$INTERNAL`, and its own cred proxy fed by `$INTERNAL`'s pool.
3. On `$CLOUD`, retire that login's endpoint only (`/nodes` → that login → 下线). Do **not** retire the machine.

Then set the owner's entry home back to `$HUB_MAC`/`<owner login>` if they want it there rather than on `$TEST_MAC`.

- **Check:**
  - `$CLOUD` `/nodes` still shows `$HUB_MAC` (machine) and `$SVC_LOGIN` online.
  - A `svc:*` test run completes. `fleet.svc.logins` is unchanged.
  - The task runner runs a task.
  - `$INTERNAL` `/nodes` shows the two logins.
  - `fleet doctor` as each login is green.
- **Undo:**
  1. As the login, run `fleet node leave` (it leaves `$INTERNAL`).
  2. Run `sudo fleet-node-supervisor.py account adopt <login>`. The login is back under the machine agent, which is still on `$CLOUD`.
  3. Re-enable it on `$CLOUD` (`/nodes`).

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
  - A `svc:*` run completes.
  - `/app/me/plan` loads and a WeChat Pay order can be created (not paid).
  - The status page is all green after 10 minutes.
  - `/nodes` still shows `$HUB_MAC` + `$SVC_LOGIN`.
- **Undo:** revert that PR. Or, at once, run `kubectl -n fleet-hub set env deploy/ccquota-hub CCQUOTA_PROFILE-` over SSM. The next train puts the overlay back the way the repo says.

### 10. Afterwards

- With the cloud on the task profile, the pods from steps 7 and 8 are no longer woken or rolled by anyone. Delete them once open decision 4 says so. Their snapshots stay.
- `fleet.spares` / `fleet.auto_assign` on `$CLOUD` may be set to `off`. With the profile on, they are already inert.

## Rollback in one table

| From | To get back |
|---|---|
| 9 | Drop `CCQUOTA_PROFILE`. The cloud is full again: routes, pods' sleep and wake. |
| 7 | Wake the pod and set the member's home back. Their client logs in to `$CLOUD`. |
| 6 | `fleet node leave` + `account adopt` per login, then re-enable on `$CLOUD`. |
| 5 | `fleet login --hub $CLOUD` on each client. |
| 4 | Re-join `$TEST_MAC` to `$CLOUD` with a code from there. |
| 3 | Reconnect the subscriptions on `$CLOUD`. |
| 1–2 | Stop and delete the internal containers and volume. |

## Open decisions (the owner's)

1. **Which subscriptions go home.** Each one lives in one hub only. Proposed: the owner's personal subscriptions go to `$INTERNAL`. The shared pool that serves the task runner and `svc:*` stays on `$CLOUD`.
2. **How the member reaches `$INTERNAL`.** Either add their device to the tailnet with a Tailscale share of the one machine (proposed), or publish `$INTERNAL` on a public name, which brings back the exposure P3 removes.
3. **When the member moves (step 7).** They use pod `u-uhrd2v5y5s` every day. The move needs a slot they agree to.
4. **Deleting the two cloud pods** after their snapshots are taken, and after how many days.
5. **Rotating the shared SSH CA** later, so the two hubs stop sharing a signer. Optional, because both are the owner's. Without it, a certificate `$CLOUD` still signs (`/v1/fleet/cert` stays open on the task profile) is accepted on the moved logins.
