# Native handoff for cold sessions

An optional Hub capability lets a person resume a parked Codex task on its original node. The node keeps the existing worktree and native conversation. See [how to review an invitation and return to Classic](CLIENT.md#native-接回冷停放的-codex-会话).

## Owner decisions from a terminal

An owner can review one pending request on the Hub page or sign that exact decision with the existing Fleet connection certificate. A signed review uses the regular Fleet write client and `native_handoff_review`. The input is a JSON object with `task`, `provider`, `node`, `login`, `workspace` (the original absolute path), `id` (Fleet UUID), `native`, `run` and `action` (`approve` or `decline`). The client sets the idempotency key to the run UUID. Sign only after comparing those fields with the original task.

The Hub verifies the person, current start permission, login assignment and original cold record. The normal handoff transition and a `fleet.native_signed_review` audit entry commit together. A successful response identifies the operation, task, provider and decision. A lost response must be resolved by checking the same run on the node. The operator, worker, node and browser credentials cannot be used for this signed write. No new credential or lasting delegation is created. Older Hubs reject the tool and retain the web flow.

## Claude execution approval

The administrator can opt one cold Claude task into `fleet.native_claude_handoff_id`. The original node requests approval at the existing node handoff endpoint. The owner reviews the original project, native ID and device on the Hub. A matching approval is consumed once in a transaction. The node holds the Classic wake lock during execution. Only an explicit exit receipt releases the claimed row, even when the switch is off or the deadline has passed.

The new provider column defaults older records to Codex. The selectors and node operations are independent. The Claude control path never creates a provider login or starts model billing. The node must check its model integration separately. Before rolling back, close admission and confirm handback of all active Claude runs on the new version. Keep the additive column in place.

## Codex rollout and rollback

Use the regular Hub release train. This change adds one table and an index. It leaves the task ledger and existing subscription settings intact. The node launcher and the terminal preview are separate installations. The Hub alone will never start a process.

An administrator who owns the task can follow the client's link to `/v1/fleet/settings/native-handoff?task=T123` using the actual task reference. The Hub returns to that task after browser sign-in. Review the machine, login and original session before selecting the task. The page looks up the original Fleet ID. The save action checks the current role and task again and cannot replace another selection. The browser never passes its login to the terminal. Visiting the page does not change the setting. Saving it does not approve or start a run.

An independent administrator can still open **Settings → Native Codex handoff** (`/admin/settings/fleet.native_handoff_id`) in the console. The field appears only when the Hub supports it. Check that it is off, paste the original Fleet UUID and select **Save**. To close admission, choose **Off** and **Save**. The normal admin controls and audit apply to both changes.

1. Check the Hub release, the original node's assigned owner, a fresh cold-park record, a single unambiguous native ID and the installed launcher's protocol. Select an inactive task with no pending work. Keep other nodes and active sessions running.
2. Read `fleet hub get fleet.native_handoff_id`. The default is `off`. Keep any existing rollout intact. An administrator can enable one original task with `fleet hub set fleet.native_handoff_id <fleet-id>`. The setting accepts a Fleet UUID or `off`. It does not accept a worker nickname, account or wildcard.
3. Request the handoff from the node. A Fleet ID only selects a candidate. The signed-in owner reviews the original node, worktree, native ID and launch request on the confirmation page or in a compatible Fleet client. Review expires in ten minutes and a confirmed request can be used once within two minutes. The page shows the standard execution limit of four hours. The node uses the earlier of its device deadline and the execution deadline reported by the Hub. There is no automatic renewal. Expiry alone cannot return the workspace to Classic.
4. Verify origin, single-writer exclusion, native input and same-ID reconnect. The person sends the first message and decides on tool requests. Check the existing Hub usage attribution before declaring the real route ready.
5. To close admission, set `fleet.native_handoff_id` to `off`. A running session can drain. Disconnect the UI and use the launcher's idle stop, wait for process exit, revocation and the matching Hub receipt before waking Classic. Verify an ordinary Classic resume separately. Never infer exit from a disconnect, passage of time or loss of a report.

A rejected request, changed task, stale snapshot, missing worktree or ineligible subscription blocks launch. After an uncertain start, check the original node and the `native_handoff` audit events for that run. Preserve its history and local lock. An unconfirmed execution cannot be replaced with a new request. Treat a Hub binary rollback separately from feature rollback and drain before removing the exit endpoint.

## Responsibilities

- The launcher must hold the same per-task wake lock as Classic from before launch through child exit, check the local cold record and the original worktree, and use the existing Fleet connection. It may never send a prompt on resume.
- The Hub checks the enrolled device, active personal assignment, task attempt, original worker, revision and provider. It admits one reviewed run and uses the ordinary CRED service. Account selection and quota handling stay there. The setting grants no subscription or general device permission.
- The controller records a transition with metadata only. It delivers neither a transcript nor a provider login to the browser or client. An authenticated exit must match the original device and the exact revoked execution even when the feature has been turned off.
- Codex owns the conversation, status and approvals. Fleet handles identity, transport, placement, review and handback. There is no new scheduler, permanent background service or default change to the Classic client.

The device can read the allocation mode without retrieving an account name. The gateway checks for conflicting owners and endpoints. A parked worker can retain a same-owner assignment. The Native execution has its own reviewed lifecycle and must return its own revocation receipt. A prior assignment cannot close it.

The optional usage check reports only whether the owner’s Codex worker recorded subscription output inside the execution window. It excludes the ambiguous launch and release seconds. A missing or late ledger entry remains unconfirmed. Confirm the actual reply in the client before calling a migration complete.

## Design review

| Question | Decision |
|---|---|
| Reliability | A lost terminal connection can be recovered on the project node. Validate this on real network links before expanding. |
| Native capabilities | The launcher uses the official Codex server and its original thread. |
| Default installation | Optional. A compatible launcher, admin selection and the owner's confirmation are all required. |
| Maintenance | Reuse the device registry, task ledger, subscription service, audit log and release train. |
| User control | The owner sees the exact destination before approving. The source stays in place and the operator can close admission independently. |
