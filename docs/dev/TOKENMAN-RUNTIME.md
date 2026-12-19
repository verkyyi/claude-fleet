# Cloud agent profiles and remote MCP

A signed-in member can prepare a connection on **My account → Agent → MCP services**, choose tools, and save a version under **Cloud agents**. An external agent can do the same through the hub's remote `/mcp`. Both paths use the same person record. A profile identifies an immutable set of execution preferences and tool grants, for example `daily@1`.

Profiles use the [shared task runner](TASK-RUNNER.md). Existing local machine schedules still use their assigned node. This feature does not mount a local home, repository or Skills directory. A personal LivePage account and direct private document operations are available independently of shared runner eligibility. Runner tasks use the existing model allowlist, person budget, concurrency controls and model pass. The preview checks the current placement and quota and reserves neither. No new pricing or model credentials are issued to external agents.

## Client contract

Both clients receive the same tiers. The `builtin` tier covers personal LivePage, Exa search and Firecrawl web reading. The `marketplace` tier provides other fixed endpoints. A user-supplied HTTPS address creates a `custom` connection. Built-in search and reading still require approval. The provider receives the query. No third-party tool is automatically enabled.

The browser reads `GET /v1/me/runtime` and posts same-origin JSON to that same path with `action` set to the tool name. The member view includes instructions, registered custom endpoints and up to ten confirmed page receipts for the currently linked workspace. These details are omitted from the connector list. Configuration, pending authorization and OAuth refresh material are sealed together per person. Updates compare the document revision before committing.

| Tool | Permission | Effect |
|---|---|---|
| `runtime_list` | `fleet:read` | Without a runtime grant, only the public catalog and upgrade instructions. With either grant, the person's redacted connections and profile versions. |
| `runtime_connect`, `runtime_test`, `runtime_confirm`, `runtime_disconnect` | `runtime:manage` | Prepare, check, approve a tool subset, or revoke a binding. |
| `runtime_save` | `runtime:manage` | Save a new profile version using the latest revision, starting with zero. |
| `runtime_preview` | `runtime:use` | Check a specific profile with optional task text. Returns the selected agent, model preference, region, engine and tools. |
| `livepage_save`, `livepage_status`, `livepage_read` | `runtime:use` | Use the corresponding tool from a built-in LivePage profile directly. |
| `session_new`, `schedule_create`, `schedule_update`, `schedule_run_now` | `worker:start` plus `runtime:use` for profiled work | Choose an immutable profile on an item or a schedule. A profile owns the model, engine and region. |
| `session_say` | `worker:message` plus `runtime:use` for a profiled task | Continue using the original profile. |

WorkBuddy and existing API keys retain their existing grants. The user must explicitly select **use** (`runtime`) and/or **manage** (`plugins`) in the connector authorization screen. A missing grant returns an insufficient-scope challenge. Granting use allows the agent to exercise tools selected by the person, including tools that write. Review these choices before enabling unattended work.

### Example using a public custom service

The objects below are MCP tool arguments. For a preset, supply `preset` instead of `url`. The fixed catalog is in [runtime_presets.json](../../tokenledger/hub/api/runtime_presets.json), including the provider docs, supported auth and service URLs.

1. Call `runtime_connect` with `{"id":"docs","url":"https://learn.microsoft.com/api/mcp","auth":"none"}`. The result contains a short-lived ticket and a catalog. Review the service, descriptions and schemas as untrusted data. After the person chooses the search tool, call `runtime_confirm` with `{"ticket":"<ticket>","tools":{"microsoft_docs_search":"<digest returned for this tool>"}}`. Test with `runtime_test` and `{"id":"docs"}`.
2. For an authenticated service, open its `continue_url` as the same signed-in person. Enter a key only in the browser or proceed through OAuth. Confirm the exact tool subset there. The ticket expires after ten minutes. The connection becomes usable only after confirmation.
3. After activating LivePage, call `runtime_save` with the following arguments.

```json
{
  "name": "daily",
  "revision": 0,
  "agent": "codex",
  "engine": "auto",
  "site": "auto",
  "instructions": "Cite the source. Save the result to this task's private page.",
  "tools": {
    "docs": ["microsoft_docs_search"],
    "livepage": ["save_private_page", "page_status", "read_page"]
  }
}
```

4. Call `runtime_preview` with `{"profile":"daily@1","text":"Summarize Azure Functions documentation"}`. Then pass either of the following to the respective tool.

```json
{
  "items": [{"profile":"daily@1","text":"Summarize Azure Functions documentation"}],
  "idempotency_key": "docs-once-1"
}
```

```json
{
  "name": "Daily documentation digest",
  "prompt": "Review Azure Functions documentation and update the private report.",
  "cron": "0 8 * * *",
  "timezone": "Asia/Shanghai",
  "profile": "daily@1",
  "delivery": {"livepage":true,"wechat":false},
  "idempotency_key": "docs-daily-1"
}
```

For a trial, add `"start_paused": true` to `schedule_create` with a profile. This saves a paused schedule in one operation. Set `delivery` explicitly for a private report. Omitted delivery on a paused trial stays in the app. Use `schedule_run_now` for a single run, then `schedule_update` with `resume` only when ready for automatic runs.

Use the existing `session_new` and `schedule_create` tools respectively. Verify job and delivery states separately. To move a schedule to a newer version, call `schedule_get` then `schedule_update` with its current `id`, `revision`, `action: "update"`, `profile` and a fresh `idempotency_key`. Replacing or removing a connection invalidates dependent versions, including queued work. Explicitly select tools again and save a new version. Disconnecting a third-party OAuth service removes the local grant. Also revoke at the provider if needed.

### Connection and execution limits

- Custom servers use Streamable HTTP on a public HTTPS address at port 443. Use `none`, `bearer`, `x-api-key`, or `oauth`. Credentials in the URL, query parameters, redirects, private addresses, HTTP, local stdio and legacy SSE-only endpoints are unsupported. DNS is checked at dial time. Restrict outbound traffic at the network layer as well.
- OAuth for custom endpoints needs same-host issuer and endpoints, dynamic client registration, and PKCE S256. Only specific built-in providers have pinned alternative hosts. An application that requires static registration needs a provider integration. Operator setup is described below.
- Each person can have 32 connections and 12 pending setups. Each approval selects up to 64 tools. A profile can select 32 tools from up to eight connections. The runtime rechecks the description, schema, read-only hint and name digest on each call. Changed tools require review. A provider's read-only hint by itself is no authorization boundary.
- Supported agents are `claude` and `codex`. The engine can be `auto`, `light` or `full`. The site can be `auto`, `global` or `cn`. Explicit `cn` requires Codex light and a suitable pool. Regional placement applies to execution. Remote tools run through the hub and their providers may process data elsewhere.
- Only a worker advertising `runtime_v1` may claim a profiled task. A per-turn lease fences tool discovery and invocation by task, worker, attempt, generation, cancellation and deadline. The hub holds the remote credentials. Light workers bind approved tools in process. Full workers expose a transient loopback endpoint for the SDK and remove it at turn end. See [Codex configuration](https://developers.openai.com/codex/config-reference/) and [Claude MCP](https://code.claude.com/docs/en/mcp).
- An in-flight request may already have been processed when a connection is revoked. Check the provider before repeating an unconfirmed operation. A profiled task does not automatically escalate or replay tools after a lost lease. The lease cannot make arbitrary third-party side effects idempotent.

## A task's result page

`fleet.schedule_artifact` (`off` by default · `on` · principals) makes every scheduled task's result a page: one private LivePage page per task in the owner's personal space, a new version per succeeded run (`fleet_schedule_artifact.go`). Nothing is asked of the person: with no LivePage connection the hub opens one on the signed channel (`runtimeSignup`, paused by `fleet.runtime_signup=off`), and reopens it before the 90-day key runs out. The page is the result rendered from its Markdown (escaped first), the task's name, this run and the next, and the credit `Tokenman`. The WeChat card waits for the page: its line is the result's first line, its link `/app/r/<task>`, which signs the person in (silently inside WeChat) and opens the page with LivePage's one-time owner code. A page not confirmed after the notice's retries still sends the card, with the console's link. A task on a cloud profile keeps its own delivery. The legacy «private live page» checkbox is shown only for profiled tasks.

A run on the shared task runner that ends on its own with nothing to say — a watch whose condition did not trip, often because its own words ask for silence — or with only «本期无变化：…» is a silent run (`runSilent`, `fleet_schedule_push.go`): it succeeds as unchanged (`delivery.changed = false`; an empty answer is kept as «本期无变化»), is not tried again, sends no card whatever the push mode and leaves the page as it was. Before, it failed, was tried twice more at once and then sent a «运行失败» card. A turn the runner reports failed, stopped or refused is still a failure.

## Private LivePage documents

For a cloud task using the LivePage tools, each item from `session_new`
keeps its own page across turns. An idempotency key such as
`schedule:report` works for immediate tasks too. Only runs dispatched by
the scheduler share the page for a schedule.

For single-account activation, call `runtime_connect` with `{"id":"livepage","preset":"livepage","auth":"tokenman"}`, then complete browser consent. To link an existing account choose `oauth` instead, review the workspace and choose tools. The built-in profile is versioned and reserves the name `livepage`. Private pages are visible to the target workspace's members. Changing accounts never transfers pages.

A connector with a finished report can call `livepage_save` without starting a model run.
For a personal workspace, open a receipt from **Recent private pages** in the
signed-in browser. The home button in the author toolbar opens the same
workspace. The browser handoff uses LivePage's public web origin. Keep
signed service requests pinned to the regional partner endpoint.

```json
{"profile":"livepage@1","title":"Research","html":"<h1>Research</h1>","idempotency_key":"research-01"}
```

Preserve the returned `page_ref` and `version_id`. Query with `livepage_status` or `livepage_read` using that profile and page reference. For an update include `page_ref`, `expected_version` and a new idempotency key. Use the same key to recover an acknowledgement for the same operation. Direct calls cannot address a task's page or an arbitrary workspace page. Runtime tools address only the current task or scheduled series. The first write per turn wins. A scheduled delivery reuses a write by the agent in that same occurrence. The hub checks the provider's current and latest versions before updates and sends `base_version`. Provider-side atomic conflict checking depends on incremental publishing support in the workspace.

Only a confirmed private `published` result counts as published. Processing, held and ambiguous writes must not be treated as successful. The owner link for single-account pages requires the original Tokenman login. Document content, partner keys and one-time owner codes are absent from the recent list. Existing documents stay with their workspace after disconnection. A Tokenman-created partner grant currently expires after 90 days. Reconnect the same personal space in the console to renew. Existing-account OAuth uses refresh when offered by the provider.

## Operator setup and rollback

1. Configure the hub's existing person sealer. Remote credential-gate installations need the hub seal key. Set a canonical HTTPS origin with `CCQUOTA_FLEET_PUBLIC_URL` and configure `CCQUOTA_MCP_PUBLIC_URL` if different. Check both browser login and `/v1/me/runtime/callback` on the chosen issuer. Keep OAuth query strings and authorization headers out of ingress logs.
2. Install LivePage’s personal-space verification endpoints first. For cross-region grants use a dedicated Ed25519 PKCS#8 DER signing key via `CCQUOTA_RUNTIME_SIGN_KEY_FILE`. The optional hub-only volume references `ccquota-runtime-partner` key `key.der`. Share only the public key in Base64 SPKI DER with the verification service. The signer targets the fixed China endpoint, with no redirects. It covers the action, timestamp, nonce, bearer digest and body digest. It never signs legacy trial or WeChat account operations. A co-located deployment can use the existing internal `CCQUOTA_LIVEPAGE_PARTNER_URL` and `CCQUOTA_LIVEPAGE_PARTNER_KEY_FILE` instead. When configured the signer takes precedence, and a failed signature never retries via the internal channel. Verify activation, personal workspace pinning, linking, page privacy and revocation on a test account.
3. For [Google Workspace](https://developers.google.com/workspace/guides/configure-mcp-servers/) and [Slack](https://docs.slack.dev/ai/slack-mcp-server/connect-to-harnesses/), configure an approved OAuth app with the exact public callback. Set `CCQUOTA_RUNTIME_GOOGLE_CLIENT_ID` and `CCQUOTA_RUNTIME_GOOGLE_CLIENT_SECRET_FILE`, or the matching `SLACK` pair. A direct `_CLIENT_SECRET` is also supported. Enable the relevant Google APIs and Google AI agent client setting. Review provider scopes and distribution requirements before rollout. Without a complete pair, these presets show `setup_required`. The application secret stays at the hub. Only the user grant is sealed in a member's document.
4. Deploy compatible workers before admitting profiled work. Deploy hub and console together. Use the existing `fleet.task_runner=on` per-person allowlist for initial testing. The runtime switches default to `on` and still require the underlying infrastructure. Set `fleet.runtime_signup`, `fleet.runtime_remote`, or `fleet.runtime_cloud` to `off` to pause single-account onboarding, third-party connections and calls, or profiled cloud execution respectively. Keep direct access to existing LivePage documents and the ability to disconnect available. Ordinary tasks and legacy delivery keep their own controls.
5. Before a binary downgrade, stop profiled work, pause its schedules and drain or cancel affected tasks. Older hubs do not understand the profile fields. Keep the additive storage and sealed documents intact. Reconcile outstanding external writes before resuming.

Admin **Usage → Tasks & MCP** uses `GET /v1/fleet/runtime-demand?days=7` or `28`. It groups shared runner tasks by creation time in complete UTC days. Scenario keywords use stored titles, can overlap, and do not measure all demand. Preset counts come from attempted tool calls, once per task and service. All custom services share one key. Scenario success means a completed idle task. Service success means at least one confirmed call in a task. Groups below five people are omitted. Small scheduled or successful counts are suppressed as `-1`. The response omits people, raw text, hostnames and user-defined labels. Usage events are pruned with the 30-day schedule history. This view excludes direct saves and local-node jobs.

## Verification

From the repository root, build the console and run `bin/web-console-pack.sh` and `bin/fleet-client-pack.sh`. Run `bin/task-runner-selftest.sh` and `python3 bin/fleet-schedule-selftest.py`. In `tokenledger/hub` run the following.

```sh
go test ./api ./store ./mcp ./cmd/ccquota ../shared/schedule -count=1
go test -race ./api ./store ./mcp -run 'TestRuntime|TestOAuthWorkBuddy' -count=1
```

The default suite runs offline on both database backends. For the integration suite, use `go test -tags=runtime_integration -v -count=1 ./api -run '^TestRuntime'` with the relevant environment values. `TOKENMAN_TEST_LIVEPAGE` must name a loopback, in-memory partner fixture. `TOKENMAN_TEST_BROWSER=1` uses the built web bundle and Playwright from the browser transport package. `TOKENMAN_TEST_WORKER=1` uses installed runner SDKs and scripted model responses. `TOKENMAN_TEST_PUBLIC_MCP=1` adds anonymous provider requests, including a public documentation search when the fixture is available. Check the verbose output for skipped prerequisites. Use a separate production acceptance run for deployment, user authorization, real model billing and delivery.
