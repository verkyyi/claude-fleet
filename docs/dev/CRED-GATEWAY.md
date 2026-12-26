# 凭据网关（credgate）— 给「凭据与记账」划边界

P1 的设计依据。P1 分四步，每步一个 PR（③ 拆成 ③a、③b、③c 三个）：

| 步 | 内容 | 状态 |
|---|---|---|
| ① | 本文 + 不改行为的代码接缝（`hub/credgate`、`Server.cred()`、守卫测试） | 已合并（#5858） |
| ② | 核心自己的存储接口和库表 | 已合并（#5859） |
| ③a | 核心的判定逻辑从 hub/api 搬进 `hub/credgate`，仍只有内嵌接法 | 已合并（#5865） |
| ③b | 守卫 (a) 组剩下的核心逻辑搬完，仍只有内嵌接法 | 已合并（#5868） |
| ③c | 远程实现：核心单独起进程，hub 经 HTTP 接它（默认关） | 本 PR（§7 ③c） |
| ④ | 同一套测试对内嵌、远程两种接法都跑 | 待派 |

P2 才真正部署和迁移，不在本文范围内。

---

## 0. 名字和一句话

**凭据网关**（credential gateway），Go 包名 `credgate`，下文简称「核心」。

核心只做一件事：**转接请求**。

- 一个**调用方** = 一把 key + 它允许用的上游来源 + 一份预算。
- 核心不问调用方是谁家的，也不问是对内还是对外。hub 只是调用方的一种。
- hub 不持有任何凭据。它替某个人、某个会话向核心要短期通行证，请求里带上签了名的**声明**。核心只认声明，不回头查 hub 的表。
- 实例之间互相独立：各有各的库、key 和账本。一个实例要用另一个实例的上游，就是普通调用方，拿一把 key 去调。不共用数据库。
- **内嵌是默认值。** 只有一个 hub 的自建用户什么都不用多部署：核心跑在 hub 进程里，行为就是今天的行为。

术语：

| 词 | 意思 |
|---|---|
| 来源（source） | 核心能用来出门的一份上游凭据：订阅（OAuth）、setup-token、API key、Bedrock key，或者「另一个实例的某个来源」（借用）。今天是 `fleet_credentials` 的一行。 |
| 通行证（pass） | 会话拿着去找凭据代理的短期凭证，今天是 `fcp-h1.` / `fcp-h2.`。 |
| 租约（lease） | 核心交给机器本地代理的短期 access token。只有可信机器能拿。 |
| 声明（claims） | 调用方签名后随请求带来的事实：是谁、在哪台机器、信任级别、能用哪些来源、记到哪个任务、受哪些预算约束。 |
| 主体（subject） | 预算和来源策略挂在哪个名字上。字符串由调用方决定，核心不解释其含义，例如 `p:<pid>`、`org:<id>`、`svc:<name>`、`svc:<name>/<tenant>`。 |

---

## 1. 边界：哪些属于核心，哪些留在 hub

判断规则：**碰到上游凭据明文、决定用哪份凭据出门、记录或判定用量**的，属于核心。**决定人和机器是谁、能不能用、该给多少额度**的，属于 hub。hub 把决定结果以声明或推送规则的形式交给核心。

### 1.1 Go 包

| 包 | 归属 | 说明 |
|---|---|---|
| `tokenledger/hub/credvault`（credvault.go、refresh.go、upstream.go、kms.go、envelope.go、identity.go、browser_import.go） | 核心 | 保险库、加密、KMS、续期、租约、借用（upstream）。② 起 `Vault.Store` / `Envelope.Store` 是核心自己的存储接口，不再 import `hub/store`。 |
| `tokenledger/hub/credgate`（① 新增） | 核心的门 | `Core` 接口、内嵌实现 `Embed`、对外词汇（类型别名、常量、错误）。② 加 `Store`（别名）、`StoreOf`、`PolicySource` / `BudgetSource`。③ 加 `Remote` 和 HTTP 服务端。 |
| `tokenledger/hub/credgate/corestore`（② 新增） | 核心的存储契约 | `Store` 接口和它说的行类型（从 `hub/store` 搬来，`hub/store` 里留同名别名）。叶子包，不 import hub 的任何包：保险库要持有它，而 `credgate` 又 import 保险库，接口只能放在这里。 |
| `tokenledger/shared/credproxy` | 核心的一部分（无状态） | 中心凭据代理。远程接法下直接回调核心，见 §5.4。 |
| `bin/fleet-cred-proxy.py`（机器本地代理） | 机器侧 | 不搬。它经 hub 拿租约、报用量，见 §5.5。 |

### 1.2 `hub/api` 里的文件（不含测试）

**核心逻辑，迁进核心**（②/③ 搬走；守卫豁免名单 (a) 组）：

| 文件 | 行 | 内容 |
|---|---|---|
| fleet_creds.go | 853 | 机器租约 `/v1/node/credentials`；凭据增删改列 `/v1/fleet/credentials*`；审计；撤销。⚠️ 里面的 `nodeIdentity`、`joinDetail` 是 hub 的通用函数，搬之前要先挪出去。 |
| fleet_session_cred.go | 905 | 通行证签发、续期、校验、吊销、列表 |
| fleet_session_cred_target.go | 75 | 签发前预检 |
| fleet_credproxy.go | 514 | resolve、会话绑定、`sessionBindChoices` |
| fleet_credproxy_selection.go | 393 | Codex 选号（`codexSelect`） |
| fleet_credproxy_limits.go | 276 | 429 换号（rebind）、`credAtLimit`、`limitMemo` |
| fleet_credproxy_affinity.go | 64 | Codex 续写亲和 |
| fleet_credproxy_capacity.go | 27 | Claude 池空判定 |
| fleet_codex_capacity_policy.go | 83 | 容量策略 |
| fleet_capacity_admin.go | 167 | 套餐容量目录、预览 |
| fleet_capacity_node.go | 114 | `/v1/node/codex-capacity` |
| fleet_bedrock_fallback.go | 227 | Bedrock 回落 |
| fleet_credential_quota.go | 137 | 单凭据额度读数 |
| fleet_hub_quota.go | 524 | hub 自己读池子额度 |
| fleet_node_pool.go | 107 | `/v1/node/pool` |
| fleet_node_pool_quota.go | 189 | 机器代理交来的额度读数 |
| fleet_person_budget.go | 668 | 预算判定、`/v1/fleet/credproxy/usage`、`/v1/node/usage`（hub 只留接收和转交） |
| fleet_relay_cred.go | 454 | 转发机通行证（frl1）、`/v1/relay/check` |
| fleet_relay_frl2.go | 232 | frl2 / fcp-h2 签名钥匙 |
| fleet_relay_refresh.go | 101 | hub 自己的转发通行证 frh1（续期走转发机） |
| fleet_oauth_refresh.go | 205 | `REFRESH_VIA=node`（远程接法下的去向见 §5.6） |
| svc_pass.go | 307 | `/v1/svc/pass`（会被取代，§6） |
| svc_creds.go | 118 | `/v1/svc/credentials`，借给别的 hub（会被取代，§6；远程接法下转给核心借） |
| svc_usage.go | 538 | 服务预算 + `/v1/svc/usage`（账本读数归核心，运行统计留 hub） |
| admin_subs.go | 340 | 管理员往池子里导订阅 |
| me_subs.go | 661 | 个人自带订阅的登录、暂停、删除 |
| pool_reauth.go | 280 | 「需要重新登录」的判定归核心，通知的投递留 hub |

③a 之后：fleet_session_cred.go、fleet_session_cred_target.go、fleet_credproxy.go、fleet_credproxy_selection.go、fleet_credproxy_limits.go、fleet_credproxy_affinity.go、fleet_capacity_admin.go 只剩 hub 的认证和转发，判定在 `hub/credgate`；fleet_codex_capacity_policy.go、fleet_credproxy_capacity.go 已删。其余文件为什么还在，见 §7 ③a「留下的」。

③b 之后：上表其余文件的核心判定也搬进了 `hub/credgate`（§7 ③b）；守卫 (a) 组只剩 svc_pass.go、svc_creds.go。**③c 不删它们**（发起方定）：核心已经有了取代它们的两条路（§6.1 `remote` 来源、§6.2 `pass:self` key，都有测试），但还在用这两个接口的调用方没迁，删了就断。它们留着、调用方不用改；远程接法下这两个接口由 hub 认证、判定，再转给核心答（服务门，§6.1、§6.2「远程接法下」）——原来由 `credRemoteGate` 答 503 `credgate_remote`，云端第一次切换因此回退（§5.8）。svc_creds.go 只经 `s.cred()` 读写，已出守卫 (a) 组；svc_pass.go 内嵌那一支仍直接写库，留在 (a) 组。删除挪到 P2「调用方迁完之后」，顺序见 §6.1、§6.2。

**hub 的规则，留在 hub，产出声明或推送规则**（豁免名单 (b) 组里的规则文件）：

| 文件 | 交给核心的是什么 |
|---|---|
| fleet_cred_policy.go（814）、fleet_cred_policy_migration.go（150）、fleet_cred_pod.go（165）、fleet_org_pools.go（178） | 来源策略（§3.2） |
| fleet_trial_cred.go（129）、fleet_trial_sources.go（178）、fleet_spare_cred.go（87） | 并进来源策略 |
| fleet_member_limits.go（414）、fleet_org_budget.go（192）、tm_plan.go、wxpay.go | 预算规则（§4） |
| fleet_trust.go | 声明里的 `trust` |
| fleet_creds_push.go（89） | 「凭据变了」的推送：hub 收到核心的变更通知后再推给节点 |

**明确不属于核心**（名字像，其实不是）：

- `client_budget.go`：按来源限速的通用工具。
- `fleet_try_budget.go`：试用的 15 分钟 / 20 条计时。
- `fleet_relay.go`：会话之间的消息转发。
- `fleet_upstream.go`：跟随另一个 hub 的发布版本。
- `lease.go`：collector 的轮询租约。
- `fleet_leases.go`：仓库和 issue 的工作租约。

此外还有套餐和收款、试用规则怎么定、人和登录、机器和节点、会话、定时任务、任务运行器。

**会读核心数据的 hub 文件**，改成调用核心接口：

- me_quota.go、me_usage.go、admin_usage.go、admin_orgs.go、admin_views.go、admin_people.go
- fleet_trial_spend.go、fleet_pool_usage_silent.go、fleet_usage_silent.go、fleet_working_limit.go
- fleet_node_agents.go、fleet_recycle.go、fleet_node_revoke.go、svc_runner.go、task_runner.go
- console_ticket.go、node_identity.go、fleet_join.go、fleet.go
- fleet_write.go：写预算和策略相关的设置键时，额外推给核心

逐个文件的计数见豁免名单。

### 1.3 路由

**核心路由**。远程接法下由核心进程提供；内嵌时仍由 hub 提供，行为不变。

| 方法 | 路径 | 处理函数 |
|---|---|---|
| POST | `/v1/node/credentials` | handleNodeCredentials（fleet_creds.go） |
| GET | `/v1/node/pool` | handleNodePool |
| GET | `/v1/node/codex-capacity` | handleNodeCapacity |
| POST | `/v1/node/relay-credential` | handleNodeRelayCredential |
| GET/HEAD | `/v1/relay/check` | handleRelayCheck |
| GET/POST | `/v1/node/usage` | handleNodeUsage（带 `quota` 读数） |
| GET/POST | `/v1/fleet/credentials` | handleFleetCredentials |
| POST | `/v1/fleet/credentials/revoke` | handleFleetRevoke |
| GET | `/v1/fleet/credentials/audit` | handleFleetCredAudit |
| GET/PUT/POST | `/v1/fleet/cred-policy` | handleCredPolicy（规则归 hub，生效在核心） |
| POST/GET/DELETE | `/v1/fleet/session-cred[/verify\|inspect\|renew\|bind\|target\|<id>]` | handleSessionCred |
| POST | `/v1/fleet/credproxy/resolve` | handleCredProxyResolve |
| POST | `/v1/fleet/credproxy/rebind` | handleCredProxyRebind |
| POST | `/v1/fleet/credproxy/fallback` | handleCredProxyFallback |
| POST | `/v1/fleet/credproxy/usage` | handleCredProxyUsage |
| POST | `/v1/fleet/credproxy/preview` | handleCodexPreview |
| GET/PUT | `/v1/fleet/plans/capacity` | handlePlanCapacities |
| GET | `/v1/fleet/person-usage` | handleFleetPersonUsage |
| POST | `/v1/admin/subscriptions/login`、`/login/finish`、`/token`、`/refresh` | admin_subs.go |
| GET | `/v1/admin/subscriptions/reauth` | handleAdminSubsReauth |
| GET | `/v1/me/subscriptions` | handleMeSubs |
| POST | `/v1/me/subscriptions/login`、`/login/finish`、`/pause`、`/delete` | me_subs.go |
| POST | `/v1/svc/pass`、`/v1/svc/pass/renew` | svc_pass.go（会被取代；远程接法下 hub 判服务、核心签 / 续） |
| POST | `/v1/svc/credentials` | svc_creds.go（会被取代；远程接法下 hub 判服务、核心借） |
| GET | `/v1/svc/usage` | svc_usage.go |

**跨界路由**。hub 继续提供，但数据来自核心：

| 路由 | 说明 |
|---|---|
| `/v1/me/usage` | 核心账本 + hub 的会话记录账本 |
| `/v1/me/quota` | 核心读数视图 |
| `/v1/admin/usage`、`/v1/admin/usage/trial` | 读账本 |
| `/v1/fleet/orgs*`、`/v1/fleet/pools*` | 组织预算、池子成员 |
| `/v1/fleet/settings` | 写预算和策略键时同时推给核心 |
| `/v1/fleet/machine-policy` | — |
| `/v1/node/agents` | — |
| `/v1/fleet/client-settings` | 池子的上限和暂停 |
| `/v1/relay/revocations`、`/v1/node/revocations`、`/v1/fleet/revocations` | 通行证吊销和证书吊销混在一张单里，拆成两段：核心那段由核心给 |
| `/v1/limits`、`/v1/limits/history`、`/v1/quota/history`、`/v1/account-usage`、`/v1/collectors` | 读 `limit_snapshots` / `quota_snapshots` |

### 1.4 库表

**核心拥有**：

| 表 | 说明 |
|---|---|
| fleet_credentials | `pool_id` 由 hub 的组织池子写，改成核心接口「把来源放进池子」 |
| fleet_credential_quota | — |
| fleet_cred_audit | — |
| fleet_cred_revocations | — |
| fleet_cred_key | — |
| fleet_pool_login_used | — |
| fleet_codex_affinity | — |
| fleet_session_creds | 通行证登记 |
| fleet_session_binds | 会话绑定 |
| fleet_person_usage | 预算桶 |
| pool_usage | **用量账本** |
| subscription_capacity_head、subscription_capacity_revisions | — |
| credgate_callers、credgate_caller_keys | ② 新增。调用方和它的 key（§5.2）。只有远程核心读；内嵌实例建了留空。 |
| credgate_policies、credgate_budgets | ② 新增。推送来的来源策略、预算规则（§3.2、§4），按键整份替换，版本只增。只有远程核心读。 |
| credgate_events | ② 新增。事件出口（§2.11、§5.7）。只有远程核心写。 |

**共用，归属已定（§8 第 6 条）**：池子账号的读数归核心，collector 采的读数留 hub；区分靠给 `quota_snapshots` / `limit_snapshots` 加 `source` 列。加列要改已有表，② 不做，留到 ③（§7 ②「留到 ③」第 3 条）。

| 表 | 说明 |
|---|---|
| quota_snapshots、limit_snapshots、model_claims、accounts | 核心写池子账号的读数；hub 的 collector 和看板也写、也读。见 §8 第 6 条。 |
| subscription_plans | 价格。核心用它算 Bedrock 花费上限，Review 也用。 |
| fleet_revocations | 和证书吊销共用，见 §1.3 |

**hub 拥有、今天被核心直接读**（声明替换的对象，见 §3）：

| 表 | 核心读它做什么 |
|---|---|
| fleet_settings | 策略、暂停、预算、Bedrock 回落设置 |
| fleet_principals、fleet_accounts | — |
| endpoints（及 fleet_join_codes） | 信任级别 |
| fleet_leases | 给用量行盖仓库 / issue 戳 |
| hub_orgs、hub_pools | — |
| svc_principals、svc_tokens、svc_runs | — |
| fleet_cluster_pods | — |
| tm_token_grants、tm_usage_cursor | 套餐的已授 / 已用 |

**hub 拥有、被核心写**：

- fleet_audit、fleet_alerts、hub_notify_outbox：改成核心发事件、hub 落表，见 §2.11。

**不是核心**：

- hub_partner_creds（LivePage 的伙伴 key）
- fleet_relays（消息转发）
- usage_events、usage_hourly（会话记录账本，不是计量）
- fleet_trials*

### 1.5 环境变量

**核心的**。远程接法下由核心进程读；内嵌时由 hub 读，和今天一样：

| 变量 | 意思 |
|---|---|
| `CCQUOTA_FLEET_CRED_KEY[_FILE]` | 保险库封存钥匙 |
| `CCQUOTA_FLEET_CRED_KMS_KEY_ID`、`_KMS_ENDPOINT`、`_KMS_REGION`，以及 KMS 身份变量（`ALIBABA_CLOUD_*`） | 用 KMS 包住数据钥匙 |
| `CCQUOTA_FLEET_CRED_MIN_TTL` | 租约剩余寿命低于它就先续期 |
| `CCQUOTA_FLEET_CLAUDE_TOKEN_URL`、`CCQUOTA_FLEET_CODEX_TOKEN_URL` | OAuth 换令牌地址 |
| `CCQUOTA_FLEET_OAUTH_REFRESH_VIA` | direct · node · relay |
| `CCQUOTA_FLEET_CRED_RELAY_URL` | 转发机。hub 的 GitHub 登录也用它，所以 hub 也留一份。 |
| `CCQUOTA_FLEET_CRED_UPSTREAM_URL`、`_TOKEN_FILE` | 借用（会被取代，§6） |
| `CCQUOTA_FLEET_HUB_QUOTA`、`_INTERVAL` | 读池子额度 |
| `CCQUOTA_FLEET_SESSION_CRED_KEY[_FILE]`、`_KEY_PREV[_FILE]` | fcp-h1 签名；也派生 frh1 / frq1 |
| `CCQUOTA_FLEET_SESSION_CRED_VERIFY_TOKEN[_FILE]` | 准许调 verify |
| `CCQUOTA_FLEET_RELAY_SIGN_KEY[_FILE]`、`_PREV[_FILE]` | fcp-h2 和 frl2 的 Ed25519 种子 |
| `CCQUOTA_FLEET_CREDPROXY_TOKEN[_FILE]` | 中心代理调 `/v1/fleet/credproxy/*` 的 bearer。远程接法下变成核心的一把调用方 key。 |
| `FLEET_POOL_USAGE_SILENT_ALERT_SECS` | 跨界：账本静默告警的阈值。判定在核心，告警落 hub。 |

**中心代理的**（`shared/credproxy/main.go`）：

- `CCQUOTA_CREDPROXY_LISTEN`
- `_HUB_URL`：远程接法下指向核心，见 §5.4
- `_RELAY_URL`、`_DIRECT`
- `_ANTHROPIC_URL`、`_CODEX_URL`、`_DEEPSEEK_URL`
- `_CACHE`、`_STALE`
- `_SESSION_PUB`
- `_BEDROCK_URL`
- `_ANTHROPIC_ALLOW`
- `CCQUOTA_FLEET_CREDPROXY_TOKEN[_FILE]`
- `_CLAIMS_KEY[_FILE]`、`_CALLER`、`_CORE_ID`（⑤a）：直连核心时签回调声明的钥匙、它在核心上的调用方 id、核心的 id（默认 `credgate`）。三者都不设 = 不签，指向 hub 时就是这样；只设一半拒绝启动。见 §5.4。

**不是核心**：

- `CCQUOTA_FLEET_UPSTREAM_HUB`：跟随发布版本。
- `CCQUOTA_FLEET_ACCOUNT_KEY`。
- `CCQUOTA_FLEET_REVOCATIONS_TOKEN`：跨界，吊销单拆开后两边各一。
- 预算和策略不是环境变量，而是 `fleet_settings` 的键：
  - 预算（`credgate.BudgetKeyPrefixes`）：`fleet.person_budget.`、`fleet.member_limits.`、`fleet.org_budget.`、`fleet.svc_budget.`、`fleet.svc_tenant_budget.`。
  - 来源策略（`credgate.PolicyKeyPrefixes`）：`fleet.cred_allow.{node,user}.`、`fleet.cred_policy.mode`、`fleet.cred_pod_providers[.<cluster>]`、`fleet.trial.cred_allow`、`fleet.trial.sources`、`fleet.spare.cred_allow`、`pool.paused.`、`own.paused.`、`fleet.fallback.bedrock*`、`fleet.svc.<name>.{tenants,yield_pct}`。（① 的清单漏了 pod / 试用 / 备用那四个，② 补上。）

**③ 新增的**（本步不加）：

| 变量 | 意思 |
|---|---|
| `CCQUOTA_FLEET_CREDGATE_URL` | hub 侧。不设 = 内嵌，这是默认值。 |
| `CCQUOTA_FLEET_CREDGATE_KEY_FILE` | hub 作为调用方的 key |
| `CCQUOTA_FLEET_CREDGATE_SIGN_KEY_FILE` | hub 签声明的 Ed25519 种子 |
| `CCQUOTA_CREDGATE_LISTEN`、`CCQUOTA_CREDGATE_DB` | 核心进程侧，外加上面「核心的」那些 |

---

## 2. 接口：调用方对核心的全部调用

每条接口写清输入、输出和失败语义。总则：

- **「判定」和「答不了」分开。** 判定类答案在远程接法下是 200 + `valid:false` / `ok:false`。非 200 只表示「核心答不了」，调用方按缓存或重试处理，和今天中心代理对 hub 的约定一致。
- **核心关闭**（没有钥匙）⇒ 503 `vault_off` / `session_cred_off` / `credproxy_off`，沿用今天各路由的错误码。
- **KMS 锁住** ⇒ 503 `vault_locked`。

### 已在 Go 接口里的（①，`credgate.Core`，20 条）

内嵌实现每条都原样转给 `credvault.Vault` 的同名方法：

| # | 方法 | 输入 → 输出 | 失败 |
|---|---|---|---|
| 1 | `On()` | → 是否配置了核心 | — |
| 2 | `Locked()` | → `*LockState` | nil = 可用 |
| 3 | `CredentialID(c)` | 来源 → 跨实例稳定的凭据身份 | 读不出来 = "" |
| 4 | `AccountUUID(c)` | 来源 → 上游账号 UUID | "" |
| 5 | `PlanMetadata(c)` | → 套餐名、来源 | — |
| 6 | `PlanTier(c)` | → 档位 | — |
| 7 | `PlanRegistration(c)` | → 登记的套餐、档位 | — |
| 8 | `BedrockKey(c)` | → AWS key | 解封失败 |
| 9 | `UpstreamPaused(c)` | → 借来的来源是否被出借方暂停 | — |
| 10 | `Lease(ctx, owner, provider, account)` | → `Access`（短期 token） | `ErrReauthRequired`、`ErrLocked`、`ErrRefreshUnavailable`、刷新失败；有仍有效的缓存时返回缓存 |
| 11 | `LeaseProbe(...)` | 同上，但对标了「需要重新登录」的 setup-token / API key / 额度读被拒行照样租出 | 同上 |
| 12 | `Put(owner, provider, account, secret)` | 存或换凭据 | 封存失败、锁住 |
| 13 | `BindAccountUUID(...)` | 绑定上游账号 UUID | — |
| 14 | `SetPlan(...)` | 登记套餐 | — |
| 15 | `ImportBrowser(ctx, owner, provider, account, token, again, validate)` | → 行、是否重复 | `ErrImportExists`、`ErrImportMissing`、validate 的错 |
| 16 | `RejectUpstream(owner, provider, account, fp, code, by)` | 上游拒了这张 token → 是否丢弃缓存 | — |
| 17 | `SealNote(note, principal, kind)` | 登录半程状态 → 密文 | 锁住 |
| 18 | `OpenNote(blob, &note, principal, kind)` | 密文 → 状态 | 篡改、过期、主体不符 |
| 19 | `CanRefresh()` | → 是否配置了续期器 | — |
| 20 | `Refresh(ctx, provider, secret)` | 只验证、不存 → `Access`、新 `Secret` | `*ProviderRefusal`（<500 = token 无效）、网络错 |

### ②/③ 要加进接口的（今天还是 `hub/api` 里的处理函数）

下面每条的 HTTP 形态都是 ③ 的线上形态，路由见 §5.1。③a 已经把 2.1–2.7 和 2.15 的 `Capacity` 落成 Go 方法，粒度和下文不全一样，以 §7 ③a「Core 的方法」为准；2.8–2.17 的其余各组由 ③b 落成 Go 方法（以 §7 ③b「Core 的方法」为准），线上形态在 ③c。

**2.1 要通行证 `MintPass`**

- 输入：声明（§3）+ `{kind: fcp-h1|fcp-h2, ttl, providers}`。
- 输出：`{cred, id, principal, worker_id, machine, providers, issued_at, expires_at, renew_after}`，与今天 `SessionCredResponse` 字段一致。
- 失败：
  - 声明验不过 → 401 `unauthenticated`
  - 主体或机器被吊销 → 403 `revoked`
  - 机器策略为空 → 403 `machine_off`
  - 服务的租户不在名单 → 403 `tenant_not_allowed`
  - 没有可用来源 → 403 `no_credential`（只对服务通行证检查，今天如此）
  - 服务预算超 → 429 `quota_exceeded` / `tenant_limit`
- 不变：签发时**不**检查个人预算。今天如此，预算在 resolve 时判。

**2.2 续期 `RenewPass`**

- 输入：`{cred}` + 声明（签发端身份）。
- 输出：同一个 id，新的 `exp`。
- 失败：
  - 不是签发端 → 404
  - 超过 7 天宽限，或已吊销 → 403 `invalid`
  - 主体变了 → 403 `no_principal`

**2.3 通行证解析 `Resolve`**（中心代理用）

- 输入：`credproxy.ResolveRequest {cred, provider, rejected?, codex?, codex_record?}`。
- 输出：`CredProxyResolve`。
- 判定（都是 200 + `valid:false`）：
  - 通行证无效：`reason`
  - 预算：`person_budget_exceeded` / `org_budget_exceeded`
  - 没有来源：`no_credential`
  - Claude 池空：`claude_pool_unavailable`
  - 续写不到：`codex_continuation_unavailable`
- 答不了：503 `vault_locked`、5xx。

**2.4 校验 `VerifyPass`**

- 输入：`{cred, principal?, provider?}`。
- 输出：恒为 200 `SessionCredView{valid, reason, …}`。

**2.5 吊销 `RevokePass` / `Revoke`**

- 按通行证 id，或按主体 / 机器吊销（今天的 `fleet_cred_revocations`）。
- 输出：吊销单增量。核心的通行证吊销单由核心提供给转发机和节点。

**2.6 会话绑定 `GetBind` / `SetBind`**

- 输入：`worker_id`，PUT 时加 `{provider, account, owner}`。
- 失败：
  - 没有该会话的有效通行证 → 404
  - 账号不在可选范围 → 404

**2.7 换号 `Rebind`（429）**

- 输入：`{cred, provider, account, owner?, reset_at?, credential_id?}`。
- 输出：`CredProxyResolve` + `rebind_from`。没有可换的号时返回原号，`rebind_from` 为空。
- 语义：比较后交换。并发的 429 只换一次。

**2.8 回落 `Fallback`**

- 输入：`{cred, provider: claude, model}`。
- 输出：`credproxy.Fallback`。
- 判定（`ok:false`）：`provider` · `off` · `pass` · `trial` · `budget` · `cap` · `no_key`。
- 试用判定（`trial`）改由声明里的 `trial: true` 给出，见 §3。

**2.9 租令牌 `LeaseForMachine`**（机器本地代理，经 hub 转交）

- 输入：声明（必须 `trust: trusted`）+ `{upstream_rejected[]}`。
- 输出：`NodeCredentialsResponse {principal_id, issued_at, credentials[], withdrawn[], recheck_secs}`。
- 失败：
  - 没有核心 → 503 `vault_off`；锁住 → 503 `vault_locked`
  - 拒绝：`compute_off`、`no_principal`、`revoked`、`untrusted_node`、`not_separated`，都是 403
- 不检查预算。机器本地代理按 §2.10 返回的预算状态自己判定。
- **租出去的 Claude 凭据一定带 `expires_at`。** 节点只在有到期时间时才写 Claude 凭据文件（节点代理的 `writeClaudeCred`、机器的 pool-sync 都是）。订阅的是访问令牌的到期；setup-token 是这一行写明的到期（`secret.expires_at`）；**存的时候没写到期的 setup-token**（`put` 没带，或在核心自己记到期之前「用 Token 接入」的）核心并不知道它哪天失效，租约写的是租约自己的到期：从这次租约起一年（`SetupTokenLife`，setup-token 最长的寿命），每次租约顺延（`sources.go` 的 `setupLeaseEnd`）。这样：
  - 节点上读这个时间的地方（下一次租约的时刻、`fleet account list` 的状态、账号检查）都不会把一个核心还在发的令牌看成过期或快到期，节点下一次租约仍按自己的节奏（6 小时内）来。机器的共享池按令牌本身的键只存一次，所以池文件里留的是第一次写入那条租约的到期，不随后面的租约顺延——仍然不早于令牌的真实到期；
  - 这一行、审计、池清单 `GET /v1/node/pool` 和金库自己的 `Lease`（中心代理用的那条）仍然不带到期——核心不知道的事不写成事实，所以管理页、`cred_setup_token` 提醒、pool-sync 的 `expiring` 都不会因为这个猜出来的时间报「快到期」；
  - 令牌真失效（比这个时间早得多也一样）由上游拒绝判定：`RejectUpstream` / 额度读取把这一行标成 `reauth_required`，之后这条租约对它答 `state: reauth_required`、不带令牌。租约上的到期不参与任何判断。
  - 不用这一行的时间推（`created_at` 在同名换令牌后还是第一次的时间，`updated_at` 每次改套餐、改来源、标重新登录都会动）：哪个都不是「这枚令牌存进来的时刻」，推出来可能比真实到期早。
  - 兼容：这是老节点本来就认的字段。新核心 + 老节点：立刻能写入；老核心 + 新节点：和以前一样不写入，但 pool-sync 的备注说的是「the hub leased it with no expiry」，不再是「no login here leases it」。

**2.10 报用量 `ReportUsage`**

中心代理：

- 输入：`{cred, principal?, worker_id?, provider, owner?, account?, model?, in, cache_write, cache_read, out, source?}`。
- 输出：`PersonBudgetState`。
- 失败：
  - 计数越界 → 400
  - 通行证验不过 → 403 `pool_usage_refused`。请求发出之后才过期或被吊销的照收。

机器本地代理：

- 输入：`{usage[], quota[]}`（经 hub 转交）+ 声明（端点）。
- 输出：`PersonBudgetState`。
- 额度读数不合格的静默丢弃，不连累用量。

**2.11 事件出口 `Events`**

核心不写 hub 的表。下面这些事以事件形式交给 hub：

- 审计（今天写 `fleet_audit`）
- 告警（`fleet_alerts`）
- 需要重新登录的通知（`hub_notify_outbox`）
- 「凭据变了」（今天的 `BroadcastCreds`）

形态：

- 内嵌：Go 回调。
- 远程：hub 拉 `GET /v1/gw/events?after=<cursor>`，至少一次投递，事件带 id，hub 按 id 去重。

**2.12 查预算 / 写预算**

- `PutBudget(subject, rules)`：整份替换，带版本号。
- `GetBudgetState(subjects[])` → `PersonBudgetState`。
- `DeleteBudget(subject)`。
- 见 §4。

**2.13 来源策略**

- `PutPolicy(key, policy)`、`DeletePolicy(key)`。
- `PausePool(account)` / `PauseOwn(owner, account)`。
- `SetSourcePool(source, pool)`。
- 见 §3.2。

**2.14 读账本**

- `Ledger(after, limit)` → 行 + 游标。给套餐扣量、组织用量、管理页、静默告警用。
- `UsageSince(subjects, since)`：今天的 `PersonUsageSince` / `OrgUsageSince` / `SvcUsageSince`。

**2.15 管凭据**

| 接口 | 今天对应 |
|---|---|
| `ListSources(filter)` | `/v1/fleet/credentials` GET |
| `PutSource` / `DeleteSource` / `BindAccountUUID` / `SetPlan` | 同上 POST |
| `ReauthList` | `/v1/admin/subscriptions/reauth` |
| `QuotaRead(source)`、`QuotaRefresh(source)` | fleet_credential_quota.go |
| `Capacity` 的读写 | `/v1/fleet/plans/capacity` |
| `CredAudit` | `/v1/fleet/credentials/audit` |

**2.16 订阅登录流程**（个人自带的，或管理员导入池子的）

- `LoginStart(owner, provider, account, again)` → `{authorize_url, note}`。note 由核心封存（今天的 `SealNote`）。
- `LoginFinish(owner, note, code)` → 来源。
- `ImportToken(owner, provider, account, token, again)` → 来源。贴进来的 Claude setup-token 不带到期时间，页面上也没有这一栏：核心按接入时刻 + 一年记到期（`credvault.ConnectedSetupToken`，内嵌接法的 `validateAdminToken` 同一个函数）。令牌是在接入之前签发的，所以真实到期只会更早，早的那段由上游拒绝 → `reauth_required` 兜住；记下的到期让这一行和写明到期的行一样被租给机器、提前 30 天被提醒、到点后不再发。同一枚令牌再贴一次是重复（`duplicate`），不改这一行。
- 失败：
  - note 过期、被篡改或主体不符 → 400
  - `ErrImportExists` / `ErrImportMissing` → 409
  - 上游拒了 → 400
  - 网络错 → 502
- `LoginStart` 时 hub 提供「主体」（个人或池子），核心不判断这个人能不能导入；能不能导入是 hub 的规则，hub 判过了才调用。
- 实现（P2b）：Go 接口定为 `LoginStart(kind, principal, provider, account, again)`、`LoginFinish(ctx, kind, principal, flow, paste)`、`ImportToken(ctx, owner, provider, account, token, again)`，另加 `PutChecked(ctx, principal, provider, account, secret)`；路由 `/v1/gw/logins`、`/logins/finish`、`/logins/token`、`/sources/put-checked`（`sources:admin`）。失败码见 §5.8 那一条。

**2.17 转发机通行证 `RelayPass`**（frl1/frl2）

- 输入：声明（`trust: trusted`）。
- 输出：通行证。
- 转发机的 `/v1/relay/check` 改为问核心。

合计：Go 接口今天 20 条；②/③ 再加 2.1–2.17 共 17 组，约 40 个方法。2.12–2.16 每组含若干方法，② 写 Go 接口时逐个定下来。

---

## 3. 声明：缠绕点怎么解开

### 3.1 声明的格式

- 写法：`fga1.<b64url(claims JSON)>.<b64url Ed25519 签名>`，签名覆盖 `"fga1." + claims`。
- **谁签**：调用方。hub 用 `CCQUOTA_FLEET_CREDGATE_SIGN_KEY_FILE` 的种子签。核心在调用方记录里登记了 hub 的**公钥**。
- 用 Ed25519 而不是 HMAC 的理由：核心伪造不了 hub 的声明；只泄露 bearer key 也伪造不出声明。
- **核心怎么验**：
  1. 用调用方登记的公钥验签。
  2. `aud` 必须是本实例 id。
  3. `iat ≤ now ≤ exp`，`exp - iat ≤ 120s`，允许 30 秒时钟偏差。
  4. `jti` 在 2×TTL 内不得重复（内存里的重放缓存，多副本时放进核心库）。
  5. `act` 必须是这次调用的动作。
  6. 声明里的每个主体都必须落在调用方被允许的范围内：调用方记录上写着它能替哪些主体前缀签，例如 hub 可签全范围 `p:*`、`svc:*`、`m:*`、`org:*`（四条都要有，`ccquota credgate caller add --full-range` 一次写全）；别的服务只能签它自己。远程核心上，不是全范围的调用方只能调一张短名单上的路由（§5.2）。
- **有效期**：一次请求，≤ 2 分钟。声明不落库，只把从中得到的事实写进核心自己的记录（通行证行、审计行、账本行）。
- **内嵌接法**：不签名。hub 在进程内把同一个 `Claims` 结构体交给核心，信任边界就是进程。

```json
{
  "iss": "<caller id>",
  "aud": "<core instance id>",
  "iat": 0, "exp": 0, "jti": "<random>", "act": "mint|renew|lease|usage|relay|bind|revoke",
  "sub": "p:<pid>",
  "worker_id": "<fleet uuid>/<fleet id>",
  "machine": "<machine>", "endpoint": "<endpoint id>", "trust": "trusted|untrusted",
  "lease_providers": ["github"],
  "policies": ["p:<pid>", "m:<machine>"],
  "budgets": ["p:<pid>", "org:<id>"],
  "task": "T<n>", "repo": "<owner/repo>", "issue": 0,
  "trial": false,
  "svc": "<name>", "tenant": "<tenant>"
}
```

### 3.2 每个缠绕点

| 今天核心直接读的 | 改成 | 谁签 / 谁写 | 有效期 |
|---|---|---|---|
| `fleet_principals`、`fleet_accounts`：principal 是谁、启用没有 | 声明 `sub`。停用一个人 = hub 调 `Revoke(subject)`，立即生效。 | hub 签 | 一次请求 |
| `endpoints` + 信任级别（`fleet_trust.go`） | 声明 `machine`、`endpoint`、`trust`。核心只在**租约**和**转发机通行证**时要求 `trusted`（今天也只在这两处要求，签发通行证不要求）。 | hub 签 | 一次请求；租约本身最长 `MinTTL` |
| `fleet_settings` 的 `fleet.cred_route.<machine>`（`fleet_cred_route.go`，机器走中心路） | 声明 `lease_providers`：只在设了 `central` 的机器的租约里出现（`["github"]`），核心只租这些来源；不设就不带这个字段，声明逐字节照旧。老核心拒认不认识的字段（整个租约失败，GitHub 行也没了），所以 hub 写 `central` 前先问核心 `/version` 的 `caps` 有没有 `lease_providers`，没有就拒写（409）、问不到就 503。整台机器的所有登录一起切。本机代理从 M2 起读它；hub 的开关 `credRouteNodeReads` 已打开（关上时 hub 拒绝设 `central`），切换前先看这台机器跑的是带 M2 的版本。租约每次都再问核心（缓存一分钟）：核心退回老版本时声明不带这个字段、由 hub 自己只留 GitHub 行。 | hub 签 | 一次请求 |
| `fleet_settings` 的 `fleet.cred_allow.{node,user}.*`、`fleet.cred_policy.mode`、pod providers、试用 / 备用叠加、组织池子可达性 | **推送的来源策略** + 声明里的引用 `policies`。见下文。 | hub 推送，核心存 | 推送到撤回为止 |
| `pool.paused.<acct>`、`own.paused.<owner>.<acct>` | 核心状态：`PausePool` / `PauseOwn` | hub 调用 | 持久 |
| `hub_orgs`、`hub_pools`：池子成员、组织 | 池子成员改成核心状态（`SetSourcePool`）；组织到预算的映射由声明 `budgets` 带 | hub 调用 / 签 | 持久 / 一次请求 |
| `fleet_session_binds` | **核心自己持久化**。它是选号状态，不是 hub 的事实。 | 核心 | 持久 |
| `fleet_session_creds`（通行证登记）、`fleet_codex_affinity`、`fleet_cred_revocations` | 核心自己持久化 | 核心 | 持久 |
| `fleet_leases`：给用量行盖 repo/issue | 声明 `task` / `repo` / `issue`，签发通行证时写进通行证行。用量行从通行证行取，不再查工作租约。 | hub 签 | 通行证寿命 |
| `svc_principals`、`svc_tokens`：服务通行证要求签发它的 token 仍然有效 | 服务直接成为核心的调用方（§6），token 有效 = 调用方 key 有效 | 核心 | — |
| `fleet.svc.<name>.tenants` | 调用方记录上的租户名单 | 核心管理员 | 持久 |
| `fleet.fallback.bedrock*` | 调用方记录上的回落配置（开关、档案、月度上限） | 核心管理员 | 持久 |
| 试用判定（`trialIdentity`） | 声明 `trial` | hub 签 | 一次请求 |
| `fleet_cluster_pods`（pod 主人继承机器策略） | hub 把它折进 `m:<machine>` 策略 | hub 推送 | — |
| 在线节点连接（`REFRESH_VIA=node`、`/v1/node/usage` 交读数） | 见 §5.5、§5.6 | — | — |

**为什么来源策略用推送，不全塞进声明**：

- 今天改了允许名单，下一次 resolve 就生效。
- 如果名单只在声明里，要等通行证续期（最长 4 小时）才生效，这是行为退步。
- 所以 hub 把「谁能用哪些来源」整理成**按键推送的策略**：
  - `p:<pid>`：个人允许名单、有序的可达池子、试用 / 备用叠加。
  - `m:<machine>`：机器允许名单，pod 主人继承也折在这里。
  - 全局 `mode`。
- 声明只引用这些键。核心的选号 = 主体自己的来源 ∪ 可达池子里的来源（按顺序），再与每条策略的允许名单取交集。这正是今天 `credPolicyFor` + `Pools.order` 的算法，只是换了输入来源。
- 键对核心来说是不透明的字符串，核心不知道「人」「机器」「组织」是什么。
- 声明里也可以直接内联一份来源清单（`sources`）。这给没有推送能力的简单调用方用，例如一个只用自己那几个来源的服务。

**核心必须自己持久化的**：

- 来源及其密文、钥匙
- 通行证登记、吊销
- 会话绑定、Codex 亲和
- 额度读数、容量目录
- 账本、预算桶
- 推送来的策略和预算规则
- 调用方及其 key
- 审计
- 事件游标

**每次由调用方带的**：

- 主体、会话、机器、端点、信任级别
- 策略和预算的引用
- 任务归属、试用标记

---

## 4. 预算的归属

**hub 定规则，核心执行。** hub 决定：

- 试用给多少（`fleet.apply.trial` → `fleet.member_limits.<pid>`）
- 买了多少（套餐 `tm_token_grants`）
- 个人限额（`fleet.person_budget.<pid>`）
- 组织限额（`fleet.org_budget.<org>`）
- 服务限额（`fleet.svc_budget.<name>`、`fleet.svc_tenant_budget.<name>[.<tenant>]`）

hub 把这些规则翻译成**与人和钱无关的通用规则**，推给核心。核心在 resolve、fallback、签服务通行证和报用量时求值，并在报用量的回答里返回状态。

`PutBudget(subject, {version, rules[]})`，每条规则：

```json
{"window": "rolling", "span": "5h|24h|7d|month", "limit_tokens": 0, "limit_usd": 0, "code": "person_budget_exceeded"}
{"window": "fixed", "since": "<RFC3339>", "until": "<RFC3339>", "limit_tokens": 0, "limit_usd": 0, "code": "person_budget_exceeded"}
{"window": "allowance", "granted": 0, "used_before": 0, "cursor": "<ledger cursor>", "code": "person_budget_exceeded"}
```

| hub 的规则 | 主体 | 翻译成 |
|---|---|---|
| 个人限额 `5h=,week=` | `p:<pid>` | 两条 rolling |
| 试用 `until=,tokens=,usd=,since=` | `p:<pid>` | 一条 fixed。`sessions=` 管的是同时开几个会话，**留在 hub**（放置时判）。 |
| 套餐：剩余 = 已授 − 已用 − 游标之后的账本 | `p:<pid>` | 一条 allowance。核心按「granted − used_before − sum(账本 after cursor)」求值，与今天 `applyTmPlan` 的公式一致。管理员豁免 = hub 不推这条。 |
| 组织 `5h=,week=,month=` | `org:<id>` | rolling，`code: org_budget_exceeded`。服务主体不挂组织 = hub 不在它的声明里放组织主体。 |
| 服务 `day=,week=` | `svc:<name>` | rolling，`code: quota_exceeded` |
| 服务租户 | `svc:<name>/<tenant>` | rolling，`code: tenant_limit` |

**两边之间传的东西**：

- **hub → 核心**：
  - 规则（推送，带版本号，整份替换）
  - 声明里的 `budgets` 主体列表：这次请求受哪些主体约束，例如一个人 + 他的组织
- **核心 → hub**：
  - 状态：`{over, code, reason, windows[{span, used, limit}]}`，就是今天的 `PersonBudgetState`
  - 账本游标。hub 拉账本给套餐扣量（今天的 `DrainTmUsage`）。扣完后推一条新的 allowance（`used_before` 加上、`cursor` 前移）。两步之间核心照旧按旧游标求值，不会重复扣。

**不变的**：

- 多条规则命中时，第一条超的胜出，顺序同今天：个人 → 试用 → 套餐 → 组织。
- 预算读失败时不拒绝任何请求，同今天。
- 机器本地代理的预算判定在 600 秒后失效，也就是失败时放行。

---

## 5. 远程接法的线上形态（③）

### 5.1 核心进程的路由

- 同一个 `ccquota` 二进制，子命令 `ccquota credgate serve`，不加新镜像。
- 新的管理面都放在 `/v1/gw/` 下。
- 中心代理和转发机用的路径**保持原样**，换个主机名就能接上。

| 路由 | 鉴权 | 对应接口 |
|---|---|---|
| `POST /v1/gw/passes` · `POST /v1/gw/passes/renew` · `POST /v1/gw/passes/verify` · `DELETE /v1/gw/passes/{id}` | 调用方 key + 声明 | 2.1 · 2.2 · 2.4 · 2.5 |
| `POST /v1/gw/revocations` · `GET /v1/gw/revocations` | key + 声明 · key | 2.5 |
| `GET/PUT /v1/gw/binds/{worker}` | key + 声明 | 2.6 |
| `POST /v1/gw/leases` | key + 声明（trusted） | 2.9；借用也走这里，见 §6 |
| `POST /v1/gw/usage` | key + 声明 | 2.10（机器代理那一半，经 hub 转交） |
| `POST /v1/gw/relay-passes` | key + 声明（trusted） | 2.17 |
| `PUT/GET/DELETE /v1/gw/budgets/{subject}` · `POST /v1/gw/budgets/state` | key（`budget:write` / `budget:read`）。`budgets/state` 也给窄调用方，只读它自己（⑤a，§5.2） | 2.12 |
| `PUT/DELETE /v1/gw/policies/{key}` · `POST /v1/gw/sources/{id}/pause` · `PUT /v1/gw/sources/{id}/pool` | key（`policy:write`） | 2.13 |
| `GET /v1/gw/ledger?after=` · `POST /v1/gw/usage/since` | key（`ledger:read`） | 2.14 |
| `GET/POST/DELETE /v1/gw/sources[...]` · `/v1/gw/sources/{id}/quota` · `/v1/gw/capacity` · `/v1/gw/audit` · `/v1/gw/reauth` | key（`sources:admin`） | 2.15 |
| `POST /v1/gw/logins` · `POST /v1/gw/logins/finish` · `POST /v1/gw/logins/token` | key + 声明（主体） | 2.16 |
| `GET /v1/gw/events?after=` | key（`events:read`） | 2.11 |
| `POST /v1/fleet/credproxy/{resolve,rebind,fallback,usage}` | key（`proxy`）+ 声明（代理自己的钥匙签，绑方法、路径、请求体，防重放；⑤a）。中心代理今天的 bearer 换成一把核心 key。 | 2.3 · 2.7 · 2.8 · 2.10 |
| `GET/HEAD /v1/relay/check` | 转发机 | 2.17 |
| `GET /healthz` · `GET /version` | 无 | — |

hub 自己的对外路由（`/v1/node/credentials`、`/v1/fleet/session-cred` 等）**一个都不改**：hub 收到请求，照旧认证节点、人和会话，然后带着声明调核心，再把核心的回答原样交回。

### 5.2 调用方 key

| 项 | 规定 |
|---|---|
| 形态 | `fgk_<8 位前缀>_<随机>`，与服务 token `fcs_` 同一写法。库里只存整串的 sha256 和前缀。 |
| 记录 | 调用方 = `{id, 名字, 公钥（可选，签声明用）, 可签的主体前缀, scopes, 自有来源 / 池子, 自有上限, 租户名单, enabled}`。自有上限（`caller add --budgets 5h=…,7d=…`，跨度 5h / 24h / 7d / 30d，各一条）是这个服务自己的滚动上限，和 hub 推来的 `svc:<id>` 文档同时生效、取更严，签发、resolve、Bedrock 兜底三条路都算；记录上的上限读不出或格式坏，一律当超限（⑤a）。回落配置删了（⑤a：没有一条窄路由读得到它），`caller add --fallback` 拒绝。 |
| 签发 | 核心管理员在核心机器上运行 `ccquota credgate caller add` / `key mint`。明文只显示一次。`pass:self` 的调用方没有自有上限时，`caller add` 和 `key mint` 都拒绝，除非写明 `--no-budget`（⑤a）。`caller add` 写的是整行：对已存在的 id 拒绝，除非加 `--replace`（整行替换，改了哪些字段逐条列在标准错误上）；改启用状态用 `caller enable` / `disable`。id 不许带 `/`、`*`、空白、控制字符（⑤a 审查）。 |
| 吊销 | `key revoke` 立即写库。各副本的认证缓存 ≤ 30 秒。 |
| 有效期 | 默认不过期，可设 `--expires`。每个调用方同时最多两把有效 key，用于轮换。 |
| scopes | `pass:mint`（代人签）、`pass:self`（只给自己签）、`lease`、`usage:write`、`proxy`、`relay`、`budget:read`、`budget:write`、`policy:write`、`ledger:read`、`sources:admin`、`events:read` |
| hub 的那把 | 全部 scope。全范围：可签 `p:*` `svc:*` `m:*` `org:*`——`caller add --full-range` 写的正是这四条，少一条就不是全范围。全范围的调用方只该有一个：已有一个启用的时，`caller add` 写出全范围的行（按最终的主体列表判断，`--full-range` 或 `--subjects` 写满四条都算）、`caller enable` 一个停用的全范围调用方，都要加 `--another-full-range`；库里启用的全范围调用方多于一个时 `credgate serve` 启动就打一行 WARNING 列出它们（⑤a）。 |
| 全范围之外 | 远程核心上只能调短名单：`Locked`、`PassOn`、`PassPub`、`PassPubPrev`、`ParsePass`、`VerifyPass`、`MintPass`（只给自己签，要 `pass:self`）、`Lease` / `LeaseProbe` / `LeaseIdentified`（只限记录上出借的账号）、`EvalBudgets`（只读自己，要 `budget:read`；⑤a）、中心代理的四条回调（要 `proxy`；⑤a）。其余路由答 403 `full_range_only`（`credgate/server/subjects.go`；名单写死在 `TestNarrowCallerRefused`）。 |

### 5.3 hub 的 `credgate.Remote`

- 实现同一个 `Core` 接口。每次调用都签一份声明、带上 key、发 HTTP。
- 超时：租约 30 秒，其余 10 秒。
- 网络错映射成和内嵌一致的错误值：锁住 → `ErrLocked`，答不了 → `ErrRefreshUnavailable` 风格的「暂时不可用」。所以 hub 的处理函数不用区分两种接法。

### 5.4 中心代理直接回调核心

- `CCQUOTA_CREDPROXY_HUB_URL` 指向核心，`CCQUOTA_FLEET_CREDPROXY_TOKEN` 换成核心的 `proxy` key。
- **代理是窄调用方**（⑤a）：`caller add --id credproxy --scopes proxy --public-key <公钥>`，不给主体、不要全范围。这把 key 在 `/v1/gw/` 上一条也调不到（403），只开四条回调。
- **四条回调和 `/v1/gw/` 过同样的四道关**：key → scope（`proxy`）→ 声明（代理用 `CCQUOTA_CREDPROXY_CLAIMS_KEY` 签，`iss` = 它的调用方 id（`_CALLER`），`aud` = 核心的 id（`_CORE_ID`），`act: proxy`，`bh` 绑方法、路径和请求体，寿命 60 秒）→ 重放。请求体上限 64 KiB（超了 413）；resolve 一条是 `credproxy.ResolveBodyMax`（1 MiB）——它带着 Codex 会话的续接引用，最多 `MaxCodexReferences` 4096 条（≈ 275 KiB），hub 内嵌的同名路由读同一个上限（XK5S，BREAK-IT `credgate-resolve-body-cap`）。签名的代码在 `shared/credproxy/coreclaims.go`（这个模块引不到 hub 的，几行重写一遍，`TestProxySignerInterop` 让核心用它签的声明去打）。
- **指向 hub 时什么都不变**：三个变量不设就不签，回调只带 bearer，和今天逐字节一样（`TestCoreSignerOffByDefault`）。
- 核心不在时，代理照今天的约定用缓存撑过去（`STALE` 15 分钟），撑不过就答 503。
- `session_pub` 由核心在 resolve 回答里给。

**代理的 key 加一张会话通行证能拿到什么**（`TestProxyKeyAndOnePass`、`TestProxyCallbackGates`）：人和会话只从验过的通行证里来，请求体里别的字段只能在它之内挑。

| 回调 | 请求体里调用方说的 | 到得了的 |
|---|---|---|
| `resolve` | 通行证、provider | 这张通行证的人、这个会话能用的一份凭据（选号走核心推来的策略和预算，核心的时钟） |
| `rebind` | 通行证、provider、刚 429 的 owner / account / credential_id | 只挪这个会话的绑定，挪到这个人能用的账号；点名的账号不是这个会话现在绑着的（别人的、自己没绑的、会话还没绑过），409 `rebind_not_bound`，什么都不标、不挪（⑤b，`TestProxyRebindNotBound`） |
| `fallback` | 通行证、provider、模型 | 这个人的 Bedrock 兜底（开关、上限、profile 从核心存的推送设置读，不用调用方的）——交出去的是池子的 AWS 密钥对，见下面的例外；核心没有这个人的推送文档时拒绝（⑤b：分不出试用和正式成员） |
| `usage` | 通行证、provider、owner / account、用量、source | 只记到这张通行证的人和会话；点名别的人或别的会话 403。过期超过 `UsageGrace`（90 分钟）403 `usage_pass_expired`；通行证、人或机器被吊销超过 `UsageGrace`（从最早的那次吊销起，核心的时钟；库里没写时间的吊销从核心第一次看到起）403 `usage_pass_revoked`——请求中途吊销的照收、照计预算，和内嵌一样；账号不是会话现在绑的、也不是这张通行证在这个 provider 下解析 / 换绑时拿到过的 403 `usage_account_not_bound`；`source=bedrock` 而这张通行证没在那个账号上批过兜底 403 `usage_not_fallback`；每个数上限 200 万、每个词 256 字节，超了 400 `usage_out_of_range`（⑤b，`TestUsage*`） |
| 任何一条 | 无效 / 吊销 / 过期的通行证 | 什么都没有；不记账 |

**例外**（如实写；和今天经 hub 的同一路由一样）：

- **`fallback` 交出池子长期有效的 AWS 密钥对**：开关开着时，任何有效、未过期、不是试用、没超额的 Claude 通行证都拿得到（`credgate/bedrock.go`）。这是兜底本来的样子——代理要拿这对密钥去调 Bedrock——但它不属于「那个人和那个会话」：拿着代理的 key、声明钥匙和任意一张合格的通行证，就拿到了池子的密钥对。
- ~~**`rebind` 先标到限、后核对绑定**~~ ⑤b 关（核心那一边）：`credgate/resolve.go` 的顺序是内嵌共用的、不改；核心的 rebind 回调在调它之前先读这个会话现在的绑定（`SessionBindFor`），点名的 (owner, account) 不是它就 409 `rebind_not_bound`，什么都不标。内嵌接法（代理指向 hub）照旧：那条路仍是先标后核，这条例外在那里仍然成立，和今天一样。代价：同一会话两个 429 几乎同时到时，第二个到的时候绑定已经挪走，它被拒，那一个请求把原来的 429 交给客户端（代理拿不到新答复就原样回 429，`credproxy/rebind.go`），下一个请求走新绑定。
- ~~**`usage` 收过期、吊销的通行证，数量是请求说的**~~ ⑤b 关：见上表 `usage` 一行；宽限 `UsageGrace` 的理由写在 `credgate/server/usage.go`（一次请求最长能跑多久）。仍然成立的：宽限之内、账号对得上、数在上限之内的一次上报，数量是代理说的——代理本来就是量用量的那一方。吊销和过期同样处理（独立审查改正，见 §7 ⑤b）：吊销之后 `UsageGrace` 之内的上报照收，否则一个会话在请求中途吊销自己的通行证就能不计量。

  **上报不重试，核心一时不可用就少算**：代理对一次请求的用量只发一次（10 秒超时，后台发），核心拒了（4xx）或一时答不了（5xx、429、连不上、超时）都只记一行审计 `credproxy_usage`（带错误类别）就丢掉——核心短暂不可用的那段时间，用量（个人、组织预算和 Bedrock 月上限）少算。内嵌接法一样：两条路是同一段代理代码（`shared/credproxy/usage.go` 的 `Proxy.report` → `HubResolver.ReportUsage`），只是地址不同，所以这不是远程接法带来的新缺口。要补上得在代理里加一个有上限的重发队列，属于 P2。

### 5.5 机器交读数和用量（`POST /v1/node/usage`）：**经 hub 中转**

结论：机器只认识 hub。hub 认证节点后带声明（`endpoint`、`sub`）转给核心的 `POST /v1/gw/usage`，再把预算状态交回机器。

理由：

1. 节点的身份（节点 token、签名）只有 hub 能认。直连核心就得把节点认证搬进核心或者复制一份，这违背「核心不认识机器」。
2. 核心可以只开在内网，机器不需要能连到它。
3. 读数的合格判定「1 小时内这个端点被租出过这个账号」用的是核心自己的审计：核心在租约时记下了声明里的 `endpoint`。所以中转不需要 hub 额外提供事实。
4. 机器租约（`/v1/node/credentials`）和转发机通行证也走同一条路：机器 → hub → 核心。

### 5.6 `REFRESH_VIA=node`：**远程接法不支持；内嵌照旧**

结论：

- 远程核心只支持 `direct` 和 `relay`。
- `node` 只在内嵌接法下存在。
- 要上远程的部署，先把 Claude 的续期也接到转发机上：转发机加一条只开 Claude 换令牌路径的路由，和今天 `/openai-auth/` 的做法一样。

理由：

1. `node` 的意思是「把带 refresh token 的表单交给一台在线节点代发」。远程接法下这条线只能经过 hub 的节点连接，refresh token 会以明文穿过 hub 的内存，正好违背「hub 不持有凭据」。
2. 让核心自己连节点，会把机器、节点身份、控制协议整套搬进核心，耦合比今天还深。
3. 这条路存在只是为了出口地域。转发机已经解决了 Codex 的同一问题（CRED-RELAY.md「入口自己刷新 OpenAI 凭据」）。Claude 补一条路由，代价最小。

过渡：③ 里核心启动时如果配了 `node` 且是远程模式，就拒绝启动并说明原因，不悄悄降级。

hub 自己读池子额度（`CCQUOTA_FLEET_HUB_QUOTA`）同理：远程接法下由核心进程读（P2b）。现状：

- 核心设 `CCQUOTA_CREDGATE_QUOTA=direct`（`_INTERVAL` 默认 5 分钟、至少 1 分钟）：`credgate.QuotaReader` 每一轮读保险箱里每个来源（GitHub、DeepSeek、暂停的池子账号和本人暂停的订阅照 hub 的规矩跳过，暂停读核心收下的推送文档），读法和 hub 的 `direct` 一样（Claude 一次一 token 的探测、Codex 的 `wham/usage`）。读数进**核心的库**（`FileLimits` / `FileQuota`，端点 `hub:quota`），核心自己的选号（`AtLimit` / `Peak` / Codex 的挑号、`SvcYield`）按它判；读的结果记在核心（`NoteQuotaRead`）。
- 每次读完一个 `quota_read` 事件（§2.11）交给 hub：结果和读数本身，**不带令牌，错误只是固定的词**（上游的状态码、「upstream unreachable」「reauth_required」这类，不带上游的正文，⑤b「错误原文过线」的同一条规矩）。
- hub 设 `CCQUOTA_FLEET_HUB_QUOTA=core`（远程接法下只有它和 off；`direct` / `relay` 拒绝启动并说该在核心上设什么；内嵌接法下 `core` 拒绝启动）：拉到事件后把读数照自己读的样子写进**自己的库**（凭据身份一行、已知账号 UUID 一份），额度页、总览、`read_status` / stale、节点的池子视图（`pool.skip_pct` → 节点的 `FLEET_ACCOUNT_CEILING`）都不用改就读得到；连续被拒照旧起 / 撤 `pool_relogin`、经核心标 / 撤重登、通知管理员。hub 自己不读、不签 `frq1.`、转发机核验答拒。没设 `core` 时读数照样归档，但不起告警（日志说一次）。
- 机器交来的池子读数（`/v1/node/usage`）在远程接法下原来只进了核心的库，现在 hub 的库里也留一份，额度页看得到。
- `relay` 在核心上不支持、拒绝启动：转发机核 `frq1.` 要问 hub（`/v1/relay/check`），远程 hub 已经签不出它；`/v1/relay/check` 搬到核心之后再开（留给 P2）。
- 测试：`TestCredgateCoreReadsQuota`（真核心带保险箱：一轮两份来源、核心的库有读数且选号看得到、hub 拉事件后额度页有读数、事件里没有令牌和上游正文；连续三次 401 起 `pool_relogin`、核心上标重登，读好了都撤）、`TestCredgateCoreQuotaHubSide`、`TestCredgateNodeReadingCopied`、`TestFleetHubQuotaRemote`、`TestCredgateQuotaEnv`；BREAK-IT `credgate-remote-quota-unread`。
- 事件至少投递一次：同一个 Claude 读数重投时 hub 多一行一样的读数（无害），Codex 的按主键忽略。
- **多副本**（#5903 核对第一轮）：
  - 核心多副本（同一个 Postgres）：读取器只在一个副本跑（`leader` 选主，任务 `credgate-quota`，领头的副本退出后另一个最多 5 秒接手）；核心的保险箱接上跨副本锁（`CrossLock`，和 hub 多副本时一样），两个副本不会同时续同一个 OAuth 来源。SQLite 只有一个核心，选主恒为自己。接线是一处：`credgate.WireReplicas`（`ccquota credgate serve` 调它；任务名 `credgate.QuotaJob`）。**保险箱锁着的副本不争读取器**（第二轮 L5）：它读不了任何来源，`Leader` 先看 `vault.Locked()`，锁着就放掉这个任务（`leader.Elector.Release`：服务端解锁、`Run` 不再去拿），能读的副本接手；解锁后下一轮再去要。测试 `TestCredgateCoreQuotaOneReader`（Postgres 下用两个真选主器和真任务名，SQLite 下只测钩子）、`TestCredgateCoreQuotaLockedReplica`（锁着的副本一份不读、交出任务，另一个接手；保险箱的 `CrossLock` 是选主器的，单核心不设）、`leader` 的 `TestReleaseHandsOver`。
  - hub 多副本：拉核心事件只在领 `alerts` 的那个副本做（和告警扫描、静默台账同一个副本），连续失败计数、`pool_relogin`、`HubQuota` 的读记录都在这一个副本的内存里，事件也不会被两个副本各拉一份。领头换人时计数从零开始（和 hub 重启一样）；**一个副本重新拿回 `alerts` 时也清掉它自己内存里的旧计数**（第二轮 L3，`credgateEventsLead`）：那是交出去之前数的，期间另一个副本在数，留着会让交回来后的第一次失败就提早起 `pool_relogin`。测试 `TestCredgateEventsOneHubReplica`（Postgres 下两个副本、跟随者先拉，第 3 次失败照样起告警）、`TestCredgateEventsRetakeResetsStreak`。
- **新鲜窗口**：hub 判「核心读数比机器读数新鲜」用 hub 间隔和事件里核心间隔两者的较大值（两轮、至少 10 分钟）；两边不一致时日志说一行。**每个 hub 副本一样判**（第二轮 H1）：`Fresh` 在任何副本的请求路径上读（额度页、总览、节点的池子视图），而事件只有领 `alerts` 的副本拉；所以拉事件的副本在核心间隔变了时把它写进库（fleet 设置 `credgate.quota.core_every`，单位秒；和事件游标一样登记在 `credDocsQuiet`，不唤醒推送、不动版本），每个副本每 5 秒的事件循环（领不领头都跑）从库里读回来（`coreQuotaEveryLoad`，直接读库、不走设置缓存）。核心改了间隔后，别的副本最多晚 5 秒跟上。测试 `TestCredgateQuotaFreshFollowsCore`、`TestCredgateQuotaFreshAcrossReplicas`（两个副本一个库：不拉事件的那个经它自己的事件循环按核心间隔判；核心又变快时两边都回到 hub 自己的）。
- **多副本已知、不改**（第二轮低危，只记）：L1 交接的那一轮里，旧领头已经开始的一轮会读完，新领头同一轮也可能读一次——同一个来源最多多读一次（只读额度，不续期、不轮换；续期由 `CrossLock` 管）。L2 拉事件的副本换人时，旧领头一批写完、游标还没写下，新领头已开始拉，同一批事件会归档两次——事件本来就是「至少一次」，读数多一行一样的、Codex 的按主键忽略；失败计数会多数一次，最多让 `pool_relogin` 早一次读起。L4 换人后，新领头的「核心沉默」检查从它开始领头时起算 3 个间隔，之前的读数它没见过：交接后头 3 个间隔内核心若本来就在沉默，这一行 WARNING 晚到；交接正好碰上核心慢一轮时可能多打一行（只有日志，不起告警）。
- **半配置的告警**：核心没设 `CCQUOTA_CREDGATE_QUOTA` 时启动打一行 `WARNING`；hub 设了 `core` 但三个间隔内没收到任何 `quota_read` 时打一行 `WARNING`（`TestCredgateQuotaSilentWarning`）；核心在读但 hub 没设 `core` 时，第一次收到读数打一行 `WARNING`。
- **已知、不改**：429 / 401 不退避，下一轮照读（和原来 hub 的读取器一样）。事件量：每个来源每轮一条，默认 5 分钟一轮，20 个来源一天约 5800 条，核心保留 7 天（约 4 万条）。
- 加池子订阅后管理员页面答 `quota: pending`：hub 设了 `core` 时不自己读，核心下一轮读到后页面就有。

### 5.7 事件

- 远程接法下 hub 每 5 秒拉一次 `GET /v1/gw/events?after=`，也可以长轮询。
- 拉到后写自己的 `fleet_audit` / `fleet_alerts` / 通知，再向节点推「凭据变了」。
- 核心不依赖 hub 在线：事件留在核心库里，hub 恢复后补拉。保留 7 天。

### 5.8 打开远程接法之前必须做完

③c 的独立安全审查（只读代码）里，下面这些不在 ③c 的 PR 里做。开关默认关，内嵌接法不受影响；**任何一处生产环境设 `CCQUOTA_FLEET_CREDGATE_URL` 之前，这一节必须清空**。

**⑤b 之后这一节清空过一次**，P1 验收（§7「P1 验收记录」）和它之后的独立审查又找出下面标「P1 验收」的几条。每条要么划掉、写明怎么关的和哪条测试管着，要么写明「已定」；没有划掉的就是还没做完。第一次在内部环境打开远程接法，照 §7 ⑤b 实现记录末尾的清单做。

- ~~**【云端切换】服务门在远程接法下不通**~~ 关（本 PR）：第一次在云端切到远程核心约 70 分钟后按 R2 回退。人的会话正常，服务账号（`svc:*`）三处不通——`POST /v1/svc/credentials`（借 Codex 给另一个 hub）503；`/v1/svc/pass` 和 `/renew` 503；切换前签的常驻通行证经中心代理用 Codex 被核心拒 403「its service key is not on record」（核心不知道服务 token，迁移过去的 `fcs:` 行判不了）。内部演练没暴露，因为那边没有服务流量；切换核对也只问人的会话。怎么关的见 §6.1、§6.2「远程接法下」；切换核对加了 `ccquota credgate svc-check`（`bootstrap.sh` 在代理挪走之前跑，不过就停，CREDGATE-CUTOVER.md）。测试：两种接法同一套断言 `TestSvcStandingPassBothWirings`、`TestSvcStandingPassFromBefore`、`TestSvcCredentialsBothWirings`，核对 `TestCredgateSvcCheck`；BREAK-IT `credgate-remote-svc-door`，集群那一半在 `credgate-remote-train-reverts`。
  - **#5924 第二轮核对留下的（已知、不改代码；切换手册里有对应的人工核对）**：
    - svc-check 的「借 Codex」一行是 `skip`（池子的 Codex 行全被 hub 自己的策略扣下）时也算「问过」：只有这种服务时打印 `0 ok, 1 skipped`、退出 0。手册：每个在用的服务都要有一行 `ok`，`skip` 当失败看、查清再往下（CREDGATE-CUTOVER.md A2 第 4 步）。
    - svc-check 撤销核对通行证用的是 `defer` 改返回值的副本：撤销失败不会显示在那一行里。手册：核对后在核心上确认没有留下还有效的核对通行证（吊销人 `svc-check`）。
    - svc-check 借 Codex 是真借：临近到期的来源会在核心续期、轮换核心那份的 refresh token。之后若 R1 / R2 回内嵌，必须 `migrate --back --prune` 把核心的来源带回，否则 hub 那份是已经用过的 refresh token（下次续期失败、要重新登录）。手册：R1 也照 R2 导回，核对来源的 version。
    - 运维 shell 里没有 `CCQUOTA_FLEET_CREDGATE_URL` 时，`ccquota svc token revoke` / `disable` / `enable` 不告诉核心、照样退出 0（它按内嵌接法处理）；核心要等 hub 推送器的下一轮才知道。手册：远程接法下在带这组变量的地方跑（hub 的 pod 里），或之后 `ccquota svc push <名>` / 管理路由 `{"op":"push"}`。
    - 低危：`svcCoreError` 遇到 `credStaleRefused`（共用文档被拒过久）时，把那份文档的键写进了给调用方的错误里；借号循环里核心中途断开时，已经借出的行在核心记了审计，调用方却只收到 503；svc-check 忽略 `VerifyPass` 的错误，核心答不了时可能把一张 hub 也不认的通行证报成「ended on both」；`ccquota svc` 先打印成功、再告诉核心（告诉不了时退出非 0，但成功那行已经打出来了）；`svcCheckStanding` 一次最多读 10000 张通行证，超出部分静默不查。

- ~~**【P1 验收】推送滞后：核心靠推来的文档判，有些写入只等 30 秒一次的对账**~~ 关（#5916 关掉最后四条）：第五轮独立核对找出 F2（一个被拒的共用文档让所有人的签发 503）、F1（ensure 相信本副本记得的「推过什么」，A→B→A 会漏）、F3（管理写入被不相干的被拒文档挡住），第五轮修了（下面「已定」1、4、5 和第五轮一段），第六轮独立核对确认 F1–F3 已关。仍不划掉：第六轮找出一条中危 M1（共用文档被拒时收紧不生效、没有时限）和若干低危，写在第五轮一段之后；#5894 关了 L2、L3、L5–L9 和 M1 经 hub 的那一半，#5896 关了 M1 剩下的一半（已经签出的通行证：在核心暂挂，不吊销）和 #5894 合并后核对出的 R1–R7；#5900 关了 #5896 第二轮核对的 M1、L1–L7；#5916 关了最后开着的 L1、L4（剩下的部分）、L10、L11，这一条划掉。原来只有设置、cred policy、machine policy 三条路径（`credPushPaths`）在写入的同一个请求里同步推；别的写入要等对账（`CredPushEvery`，30 秒），对账失败只记一行日志，滞后可以更久。内嵌接法这些都是立即生效。滞后期间的后果：
  - 新机器加入后核心里还没有它的 `m:<机器>` 文档，严格策略下一切来源被拒。唤醒不会重新登记：机器用存着的 token 重连，端点 id 不变；端点只在加入 / enroll 时新建，但机器名是第一次上报时才记下的，可能走 GET 的长连接。
  - 收紧的写入晚生效，这段时间是放行的：自己的订阅暂停（`me_subs.go`）、组织预算（`admin_orgs.go`）、试用上限（`fleet_member_limits.go`）。
  - 新的试用身份在推到之前走 `p:*` 模板：没有试用标记、没有预算文档。
  - 放宽的写入晚生效：付款解除试用上限（`tm_plan.go`）之后，付了钱的人还被拒。

  第一版的关法（#5881 第一轮：每个写请求在回答之前同步推、推失败答 503 并撤回设置）被两次独立审查否掉，换成下面的做法。第一版的问题：版本用进程内计数和墙钟，两个副本时落后的那份能盖掉或删掉新文档、同一个键撞 `ErrStaleDoc` 变成 503 加一次无关的撤回；「这个请求动没动」看的是全进程的计数，别人的写入能让无关请求 503、撤回别人的设置，撤回再连锁；付款回调推失败时撤回解除、给微信 503，重试时订单已是 paid，试用上限永远不解除；同步推在锁里等一个 30 秒才超时的调用，请求排队且等不可取消；GET / 3xx 的写不受管、失败只在日志里、一个键失败后面的都不推、`/inspect` 核心不在时答 403。

  **已定**（#5881 审查后的决定，理由在每条后面）：
  1. **请求路径上不同步推、不撤回、不因推送答 503。** `credPushWriter` / `credPushAnyWrite` / `undoOwnSettings` 删了。理由：hub 的库是这些事实的来源，写入成功就是成功；把核心的可用性加到每个写请求上，换来的是上面那串误撤回和连锁，而核心不在时它反正按最后收下的文档判。#5880 的三条 `credPushPaths`（设置、cred policy、machine policy）保持 #5880 的样子，不扩大。**它们原有的问题照记、这次不改**：推失败时整份撤回请求前的设置快照（`cloneSettings` / `undoSettings`），撤回的范围是「请求开始时的整张设置表」而不是「这个请求写的键」——两次写并发时，一个失败的撤回能把另一个成功写入的键也放回去。**撤回只为这次写入改动的文档**（第五轮 F3）：核心不可达照旧撤回、答 503；核心拒了文档时，只有写入前后翻译出来正文不同的那几份被拒才撤回、答 503（写入前的翻译读不出来就按全部算），不相干的被拒文档只记日志和 `/healthz` 计数（`pushForWrite` / `credRefusedTouched`）——原来任何一份被拒都让这三条路径上的每次写入撤回。
  2. **写入只唤醒推送。** 库里会改变推送文档的写入都动一下内存里的计数并唤醒推送循环（`Store.CredDocsWake`：`identityChanged` / `credDocsChanged`，一个设置走 `settingWritten`），推送循环把 50 毫秒内的一串唤醒合成一趟（`credPushDebounce`），在后台用短超时（每轮 5 秒）推，不在任何请求等着的时候拿锁；30 秒一次的对账照旧兜底。**不影响任何文档的写入不唤醒、不动版本**（第四轮 N1）：后台循环写的事件游标、清理游标、pod 通道状态、发布暂停（`credDocsQuiet`）登记为不读，`TestCredDocsQuietKeys` 逐个核对写它们翻译出来的文档不变；登记是「不读」的名单而不是「读」的名单，漏登一个键的代价是多推一次，不是少推。理由：毫秒级跟上写入，又不把核心放到请求路径上；原来每个副本每 5 秒的游标写入让版本一直在动，另一个副本上每次签发都跑全量翻译。
  3. **版本来自库，写入提交时就前进。** 版本是库里的一个计数（`credgate_push_seq`，远程 hub 启动时建，`CredRemoteInit`；两个副本同时启动在 Postgres 上撞 `CREATE TABLE IF NOT EXISTS` 时重试，推送和 ensure 也会再确认一次）。远程接法下每个改变文档的写入在提交后紧跟着让它加一（`store.SetCredDocsRemote`；第四轮 N2：原来只有写入方的推送器跑的时候才动它，写入方的推送器卡住、在退避、挂了，别的副本就看不到），在哪个副本写都一样。一轮推送先取版本、再不经缓存读库翻译（`FleetSettingsNow`，不读也不丢共享的设置缓存；pod 所在的簇也读库，`podClusterNow`——进程内缓存会让两个副本对 `m:<pod>` 各说各的，第四轮 N5），在版本 v 推出去的内容不比库在 v 时旧；核心答 `ErrStaleDoc`（或已有不低于 v、不同内容的）说明别的副本推过读得更晚的，就把版本推到它之上、重新读、重新翻译。删键也带这一轮的版本，**核心上同版本或更新的不删**（第四轮 N4：原来同版本也删，一趟读在新文档提交之前的推送能删掉另一趟刚推的），核心删除留墓碑（空正文、删除时的版本，读和 stamps 都看不见），不比墓碑新的推送答 `ErrStaleDoc`，晚到的旧推送不能把删掉的键建回来；核心自己也按 `>=` 拒删（第五轮：原来核心接受同版本的删除，只靠 hub 不发）。墓碑在核心每分钟的清理里过 7 天删掉（`TombstoneMaxAge`，`PruneCredgateTombstones`；第五轮 F6）：墓碑只需要比「读在删除之前、还在路上的推送」活得久，一趟推送在 30 秒的钟上、闸门里的那一趟在请求自己的 context 上、一次 ensure 在 5 秒的钟上、读到过期答案会重读，7 天后不存在还在路上的那种推送；万一有，也只是把文档带回来到下一趟推送再删。理由：落后的副本读得早，它的版本就小，到核心永远盖不过读得晚的那份。提交和加一之间有一个微秒级的窗口：这期间开始的调用看到的是加一之前的版本，它只保证「不比那个版本时的库旧」，写入方的唤醒和下一次版本前进会补上。**提交之后、加一之前进程死了**：版本不动，别的副本的 ensure 走快路径，按旧文档判，直到任何一个副本的下一趟对账（最多 30 秒）读库发现内容不同——核心那份的版本不低于这一趟时把版本推上去重读、重推。已知、接受：写入方进程正好死在这个微秒级窗口里的概率，换不来每次签发都读一遍文档。内嵌接法不建这张表、写入不多一次库读写（`SetCredDocsRemote` 只在远程接法下调，`TestCredPushEmbeddedNothing`）。
  4. **用之前先推（只在经 hub 的调用上）。** `MintPass` / `Preflight` / `LeaseForMachine` / `RenewPass` 之前，保证这次调用要判的文档在核心里**不比调用开始时库里的旧**（`ensuringCore` → `credDocsEnsure`，第四轮 N1 重写）：调用开始时取库的版本 s0；一次完整推送或本副本上一次同一组文档的 ensure 已经在 s0 或之后，就只花这一条查询；否则**只翻译这次调用依赖的几份**（`credDocsFor`：模式、人模板、这个人的 `p:` 和预算、组织的、这几台机器的 `m:`、关于这个人 / 这几台机器 / 全队的来源策略键——别人的 `own.paused.*` 不算；查询数不随人数、机器数增长，`TestCredEnsureUnderLoad` 数着），**然后问核心这几个键它现在持有什么**（按 key 读 stamps，`PolicyStampsOf` / `BudgetStampsOf`；老核心不认就读全部；本副本第一次看这一组时读全部，好删掉库里已经没有的键）——不信本副本记得的「上次推过什么」：别的副本或一趟推送可能已经删了、换了（第五轮 F1：暂停—取消—再暂停，取消那一步被推送在核心上删掉，再暂停的内容和记忆一样，原来就说「没变」，签发用的是已暂停的订阅）；核心持有的内容和翻译出来的一样，或已是不低于 s0 的版本，就不推；否则推在 s0，核心答 `ErrStaleDoc`（已有不低于 s0 的，或墓碑）也算到了；只把核心确认收下的记成「推过」；这几份里库已经没有的键在 s0 删掉。**核心拒绝一份文档，只有它是这个人 / 这几台机器自己的**（`credEnsureOwn`：`p:<人>`、他的预算、服务的和租户的预算、`m:<机器>`、关于这个人或这几台机器的来源策略键）**才让这次调用失败**；共用的（模式、人模板、`fleet.trial.*`、`pool.paused.*`、兜底、组织预算）被拒只记下（进 `/healthz` 的 `credgate_push_refused`、一行 WARNING），调用照过、核心按它现有的那份判——**但有时限（M1，#5894 关）：一份共用文档连续被拒超过窗口（`CCQUOTA_FLEET_CREDGATE_REFUSED_WINDOW`，默认 5 分钟），依赖它的调用 fail closed，答 503 `credgate_unavailable`、原因 `refused_stale`**（范围和理由见第六轮一段的 M1）；同一份正文被拒后 30 秒内 ensure 不再推（`credRefusedTTL`；核心那边已经持有这份正文就立刻清掉）。这 30 秒从核心那次回答算起：跳过不再记一次拒绝、不改原因（L3，#5894 关），过了 30 秒的第一次 ensure 再推一次；本人文档的一次偶发拒绝 = 这个人在这个副本上最长 30 秒都答 503（第五轮 F2：原来任何一个被拒的键都让所有人的签发 / 续期 / 预检 / 租约答 503，每次调用都重推一遍）。这次调用的机器文档第一次出现在核心上、又列着这次调用的端点时，ensure 把这个端点从核心上别的 `m:` 文档里拿掉（按 hub 自己的翻译重推那几份，没有别的端点了就删）；核心在一个端点被两份 `m:` 列着时取这次调用声明的机器那一份（BREAK-IT `credgate-machine-renamed`）。版本在翻译中前进不是失败。同一组 key 的并发调用合成一趟（一组一趟在飞，比它新的调用等它落地再飞自己的），这一趟跑在自己的 5 秒上，调用方最多等 2 秒或它自己的 context；推不过去，这次调用答 503 `credgate_unavailable`，什么都不撤。组织的预算（别人也用）只由后台推送删；这个人自己的或服务自己的预算被删掉（放宽）时，ensure 也会在核心上删（`credEnsureDroppable`，`api/cred_ensure.go` ~611-618）——删只会放宽，无害。`MintPass` / `RenewPass` / `Preflight` 的接口两种接法共用、没有 context：它们的等待只受 2 秒约束，客户端断开不提前结束——改接口就要动内嵌，代价比「最多多等 2 秒」大（第四轮自查 2）。理由：新加入的机器、刚建的试用身份、刚付了钱的人在第一次调用时就按对的文档判，不用等后台；别人的写入、游标写入不会让你的签发变慢或失败。**中心代理的直接解析不经 hub**（代理直接问核心），靠的是后台推送：写入之后到核心收到之间（通常几百毫秒；核心不在时直到它回来）代理按旧文档判。
  5. **失败看得见，只有核心不可达才算失败。** 只有取 stamps 失败、或一次调用没有得到回答（传输失败、超时、前面的代理答 502 / 503 / 504——`credgate.Unavailable.Status` 区分「核心答了」和「没人答」）才算这一趟失败、核心不可达（第四轮 N3：原来单个键的 4xx 也让整个推送器退避、`svcDispatch` 停掉所有服务运行、每次签发都去 ensure）；单个键被核心拒绝只记在那个键上，别的键照推，这一趟照样算成功、不退避、不停服务运行，被拒的个数进 `/healthz` 的 `credgate_push_refused`，键名在变化时进一行 WARNING。连续失败的次数、被拒的文档个数、最老一个没推上去的改动等了多久进 `/healthz`（远程接法下才有：`credgate_push` ok/behind、`credgate_push_failures`、`credgate_push_refused`、`credgate_push_behind_s`，只有数字）；从第二次失败起每次一行 `WARNING credgate push: N failed in a row since <时间> — the core judges by the documents it last took`，恢复时说一次；超时的一趟只记第一个没回答的调用，不把每个键都列一遍（第四轮 N6）。失败后从 1 秒起翻倍退避、最多 30 秒：**退避期间写入的唤醒不触发推送，记下来由结束退避的那一趟带上**——核心不可达时这段等待最长 30 秒，经 hub 的签发由 ensure 自己推（推不过去答 503），中心代理的直接解析这段时间按旧文档判；核心可达时的失败（单个键被拒）不再进退避。**翻译慢、库读失败不算核心不可达**（第五轮 F5）：一趟的翻译不占对核心调用的 5 秒——翻译受这一趟的 30 秒和进程的 context 约束（每个主体、每台机器之前查一次），对核心的调用另起 5 秒——对核心的每一次调用各有自己的 5 秒，不从这一趟的 30 秒派生（`credWireContext`：去掉期限、保留取消；L5，#5894 关）——翻译用掉整整 30 秒也只是这一趟翻译慢，不会被记成核心不可达；翻译超过 5 秒记一行；只有对核心的调用没得到回答才置「核心不可达」（`credDown`），原来翻译超时以 `DeadlineExceeded` 失败也被记成核心不可达，服务运行全停。**有文档被拒时**：`/healthz` 的 `credgate_push_refused` 是后台推送和 ensure 两边看到的被拒文档的并集；一个服务主体自己的文档被拒，调度器不起它的运行（`credRefusedFor`：它的签发反正会被拒，起了只会被放回、一路烧到第 9 次），别的服务照常（第四轮 N3 要的是「一个键被拒不停所有服务运行」，两条一起成立）。`ForgetPass` 照旧同步等核心回答（第五轮 F7 撤回了第四轮的 250 毫秒，回到 master 的样子）：吊销类写入要在核心丢掉判定缓存之后才返回。代价照记：核心挂住（连得上不回答）时，这类写入要等这次调用的全部尝试——默认超时 10 秒、幂等路由重试 2 次，验收环境实测一次组织创建 30.6 秒才答 200；核心关掉（连接被拒）时立即失败、写入照常返回。要缩短只能调 `CCQUOTA_FLEET_CREDGATE_*` 的超时 / 重试，不在这一轮改。签发前读版本走读连接、带调用的 context（第五轮 F4：原来走单条写连接，每次签发排在这个副本的写入后面）。这些数字现在没人告警：检查单第 9 步写成第一次打开前的必做项。
  6. **守卫。** `TestCredDocsWritesWakeThePusher`（store）：凡是写 `store.CredDocTables` 里的表的函数（表名是拼出来的也算），都要在函数顶层（`defer` 或直接调用，不在某个分支里）唤醒推送；例外按「函数 + 表」逐条写理由，写着的函数不存在了测试也红。`TestCredDocTablesPinned`（api）：翻译真正读到的表都在那张清单上，Postgres 那条腿上也跑。
  7. **付款回调**（`/pay/wx/notify`）：核心不可达时照样 204、订单 paid、试用上限解除，核心回来后文档由推送补到（`TestCredPushPayNotify`）。

  第四轮（#5881 第四次独立审查：N1 高、N2 / N3 中、几条低）的关法写在上面 2–5 条里；它要求的测试：`TestCredEnsureUnderLoad`（两个副本、事件游标在两边不停写、另一个人在另一个副本上反复切换暂停：签发 / 续期全部 200、这个人的文档一次都没重推、一次 ensure 在 3 个人和 43 个人时查询数一样，什么都没动时 1 条）、`TestCredEnsureOtherReplicaWrite`（A 的推送器不在，A 写一条收紧，B 的下一次调用已经按收紧后的判）、`TestCredPushKeyRefused`（核心拒一个键：别的照推、`refused=1 failures=0`、不退避、服务运行不停）、`TestCredPushTombstone`、`TestCredPushCoreHangs`（核心连得上不回答：后台推送超时放手只记一条错、hub 的写入和 `/healthz` 立即回答、签发约 2 秒 503、核心恢复后补齐）、`TestCredDocsQuietKeys`、`TestCredDocsForIsTheWhole`（一次调用的翻译和全量翻译逐字一样、范围内的键一个不少）、`TestPodClusterNowUncached`、`TestRemoteSvcReturnedToTheLast`；BREAK-IT `credgate-ensure-load`、`credgate-push-key-refused`、`credgate-push-tombstone`、`credgate-core-hangs`。核心挂住的测试找出一处同类问题：远程客户端的 `ForgetPass`（身份、组织、名单的写入之后让核心丢掉通行证的判定缓存）同步等核心的回答，核心挂住时每个这样的写入要等满 2 秒；第四轮改成最多等 250 毫秒、调用在后台继续；第五轮核对指出这让吊销类写入在核心忘掉之前就返回（F7，是第四轮新引入的），已撤回成同步等待。

  第五轮（#5881 第五次独立核对：F2 高、F1 / F3 中、几条低；只修单子上的，不改设计）的关法写在上面 1、3、4、5 条里。它要求的测试：`TestCredEnsureSharedKeyRefused`（fleet 级的 `fleet.trial.cred_allow` 被拒期间别人的签发 / 续期 200、`/healthz` 记着、同一份不重推）、`TestCredEnsureOwnKeyRefused`（本人的预算被拒：签发 503、不重推；服务自己的文档被拒：调度器不起它的运行，核心收下后照起）、`TestCredEnsureABA` / `TestCredEnsureABABudget`（暂停—取消—再暂停、预算收紧—放宽—再收紧，两副本和单副本：下一次签发按再暂停 / 再收紧判；在第四轮的 ensure 上红）、`TestCredPushGateUnrelatedRefused`、`TestCredPushSlowTranslation`、`TestCredEnsureMachineRenamed`、`TestPushedMachineOfPrefersClaimed`、`TestCredgateTombstonePrune`；第四轮的测试补了缺口：`TestCredEnsureUnderLoad` 里两个副本的推送器都在跑、签发的人自己在两次调用之间切换暂停（每次签发核心里的暂停都和刚设的一样），处理函数整次签发的查询数 3 人和 43 人一样；`TestCredEnsureOtherReplicaWrite` 走真的签发处理函数，写入方的推送器卡在一趟中间（对核心的调用挂住）；`TestCredPushKeyRefused` 加了键被拒期间的签发。BREAK-IT `credgate-ensure-shared-key-refused`、`credgate-ensure-aba`、`credgate-gate-unrelated-refused`、`credgate-push-translate-slow`、`credgate-machine-renamed`，`credgate-push-tombstone` / `credgate-core-hangs` 重新锚定。

  第六轮（#5881 第六次独立核对：内嵌不变，F1–F3 已关；一条中危、若干低危；那个 PR 只改了文档）的各条，#5894 分两轮改。第一轮之后的独立核对：内嵌不变；L2、L3、L5（推送那一趟）、L7、L8 已关；M1、L6、L9 只关了一部分；另有三条中危（M-a 重启清掉 M1 的钟、M-b fail closed 够不到在跑的会话、M-c 闸门外的写入在认证之前就全量翻译、每次写一趟不限的推送）。第二轮在同一个 PR 里改了下面这些。#5894 合并后的独立核对（内嵌不变，没有高危、中危）留下 M1 的在用通行证和 R1–R7 七条低危，#5896 改了；它的第一版用批量吊销关在用通行证，独立核对判为高危（H1：吊销之后节点的代理丢掉通行证、结束会话，核心收下文档也不会恢复），第二轮改成核心上可撤销、会自己到期的暂挂，另修了核对出的两条中危（M1：自己文档的钟写失败永远不补；M2：核心的 429 / 401 / 403 / 5xx / 入口的 413 被当成拒收）和几条低危。第二轮之后的独立核对（内嵌、中心代理线上的行为不变；H1、第二轮 M1、M2、R1、R5 / L1 已关）又找出一条中危和七条低危，记在 L11 之后「#5896 第二轮核对留下的」，那个 PR 只改了文档，#5900 关了它们。现在的状态：**M1 关**（#5896 关了 M-b，见下「在用通行证」；它的暂挂的 64 份上限饿死全队的键——第二轮核对 M1——#5900 关）；L2、L3、L5、L6、L7、L8、L9 关；R1–R7 关（M1 之后一段）；L1、L4、L10、L11 #5916 关。

  - ~~**M1（中危，挡第一次打开）：被拒的共用文档让收紧不生效，没有时限。**~~ #5894 关了经 hub 的签发 / 续期 / 预检 / 租约，#5896 关了已经签出的通行证（下面「在用通行证」）。共用 = `mode`、`p:*`、`org:<org>` 预算、`pool.paused.*`、`fleet.fallback.bedrock*`、`fleet.svc.<n>.tenants` / `.yield_pct`。怎么关的：
    - **有时限，钟在库里。** 每份文档被核心连续拒收的起点按键记在库里（`credgate_refused`：`hk`、`since`；和 `credgate_push_seq` 一样只在 `CredRemoteInit` 里建，内嵌接法没有这张表）：ensure 或推送看到核心拒了就记，**库里留两者中更早的那个**（另一个副本的、重启之前的；`CredRefusedMark` 是一句 upsert，`since = min(原有, 新的)`，SQLite 和 Postgres 同一句——R4，#5896：#5894 写的是「留着更早的」，代码其实是 `INSERT OR IGNORE`、留先写进去的，一个副本写失败后另一个补写更早的时间会被忽略；`TestCredRefusedMarkKeepsEarliest`）；**写库失败不重新起钟**（R1，#5896）：本副本还看到核心在拒（ensure 的拒绝没被收下、或最近一趟推送看到的）、内存里有起点而库里没有记录时，过窗口的那次读用本副本的起点再写一次，不当成「另一副本看到收下」清掉（`stillRefused`；`TestCredRefusedClockWriteFailed`）；那一读只在共用文档的调用上，所以每一趟推送之后的暂挂也补一次——本副本还看到在拒、库里没有的（自己的 `p:` / `m:` 也算），用本副本的起点写回（第二轮 M1，`credHoldPass` / `stillRefusedAll`；`TestCredHoldMarkRecovered`：每个副本的写都失败、库回来后下一趟补上）；看到核心收下或持有这个键现在的正文就清，**只清在这次读库之前记下的**（之后记下的可能是更新的正文被拒）——推送那一趟用它读库的时间，ensure 用它翻译之前的时间（R2，#5896：#5894 的 ensure 用的是清的那一刻，另一副本在中间记下的拒绝也被清掉；`TestCredTookKeepsNewerRefusal`）。每个副本在内存里留一份（`credEnsureState.since`，启动时从库里读满）只为快路径；**过了窗口才读一次库，按库里的判**：另一个副本已经看到核心收下的，这里不挡。这一读每个副本每秒最多一次、同时只一个在飞，其间的调用等它、用它的结果；本副本自己写库之后丢掉这份（R7，#5896：#5894 在事故里每次调用都读整张表；代价是另一副本清掉的记录这里最多晚 1 秒看到，晚的那一边是多挡，不是漏；`TestCredRefusedReadCached`）。表在 `CredRemoteInit` 里建，失败按 `EnsureCredDocsSeq` 一样重试 3 次（R6，#5896：几个副本同时启动时 Postgres 上并发的 `CREATE TABLE IF NOT EXISTS` 可能撞唯一约束；`TestCredRemoteInitConcurrent`——api 测试在 CI 的 tokenledger-pg 上也跑，重启、两副本、并发启动都在 Postgres 上跑过）。选「记下第一次被拒的时间」而不是「用最老的没送到的改动的提交时间」：窗口量的是核心拒了多久；提交时间会让一份写了一小时、刚被拒的文档立刻 fail closed，而「没送到」又是每个副本自己的记忆。一份共用文档被拒超过窗口（`CCQUOTA_FLEET_CREDGATE_REFUSED_WINDOW`，默认 5 分钟、**最多 1 小时**——更大的值 hub 拒绝启动，`Server.CredRefusedWindow` 给大了按 1 小时算：太大的窗口等于把 fail closed 关掉），依赖它的签发 / 续期 / 预检 / 租约 fail closed：503 `credgate_unavailable`，`message` 里是固定的原因词 `refused_stale`（`credStaleRefused`；`errors.Is(err, credgate.ErrUnavailable)` 为真，所以服务运行、托管任务按「核心问不到」放回、不算尝试），键名只进 hub 日志。重启（每次 `tokenledger/` 合并都重新部署 hub）、崩溃重启、换副本都不再把窗口清零。窗口取 5 分钟的理由：内嵌接法下中心代理的 30 秒缓存已经让吊销最多晚 30 秒生效；收紧晚几分钟是看得见的滞后，永远不生效才是事故；而核心今天只在空 key、空正文（#5900 起答 400 `args`，第二轮核对 L5）、key 超过 512 字节、版本超前它的钟 1 小时以上、正文超过 4 MiB 时拒单个键，都是要人处理的事，5 分钟够人看到告警、又不会让一次偶发拒绝就挡人。
    - **范围取最窄的、还能给出时限的**（`credStaleScope`，只看这次调用的翻译里有的共用文档）：`mode`、`fleet.cred_policy.mode`、池和池账号的暂停（`pool.paused.*`、`own.paused.pool/*`）、Bedrock 兜底这类全队都读的键——**每个调用**（一次暂停该挡谁要看核心选了哪个账号，hub 这边分不出来，只能全挡；理由同上：这种拒绝本身罕见，且挡之前有 5 分钟的告警）；`p:*`——只挡没有自己 `p:` 的（按模板判的人）；`org:<org>`——只挡这个组织的成员（翻译里本来就只有自己组织的预算）；`fleet.svc.<n>.*`——只挡 `svc:<n>`。**`fleet.trial.*`、`fleet.spare.cred_allow`、`fleet.cred_pod_providers` 不在范围里**（第二轮）：hub 把它们折进各人的 `p:` 和各机器的 `m:`，核心按它那份原始键什么都不判，拒了它挡人只是误挡；折进去的那几份是调用自己的文档，被拒时当场 503。快路径不变：没有任何文档被拒超过窗口时只多一次内存读；有的时候整趟推送的快路径不用（它不记每个键集读了什么），每个键集上次 ensure 记着它依赖的共用文档（`credEnsuredDocs.deps`），快路径照走、照判。**删掉一份共用文档被核心拒**（靠删除来收紧）不在范围里：今天到不了——共用的设置只经 `/v1/fleet/settings` 改，在闸门里，这次写入改的文档（删掉也算）被拒就撤回、答 503。
    - **一直响。** 有被拒的文档时，后台推送每一趟一行 `WARNING credgate push: the core refuses N document(s): <键> (<时长>), …`（`credRefusedWarn`，一趟一次）；`/healthz` 加 `credgate_push_refused_oldest_s`（最老的那份被拒了多久，远程接法下才有）；被拒满 min(60 秒, 窗口 / 2) 起 hub 告警 `credgate_push_refused`（P2b，阈值见检查单第 9 步）。
    - **闸门外能收紧共用文档的写入要告诉写的人。** 组织预算、组织、成员、池、池移动（`credAckPaths`：`OrgBudgetPath`、`OrgsPath`、`OrgMembersPath`、`PoolsPath`、`PoolMovePath`），2xx 改成 **202** 的条件：这次写入动了文档的表、而核心不可达、在请求开始后 2 秒内没答（`credEnsureTimeout`，处理函数自己等核心的时间算在里面，推送至少再等 200 毫秒、在后台继续）、或拒了一份写入之前它没在拒的正文；JSON 正文加 `credgate_warning`，另加头 `X-Credgate-Warning: not-at-core`。**第二轮（M-c）起处理函数之前什么都不翻译**：只读本副本内存里的两样——文档表的写入代数（`store.CredDocsGen`，每次写这些表都动）和最近一趟推送看到的被拒正文；没有凭据、没权限、参数不对被处理函数拒掉的请求不多花一点。代数没动的照原样答、不等核心；动了的加入本副本**唯一的一趟 ack 推送**（`credAckPass`：同时最多一趟在飞，它开始之后来的写入都由下一趟带上），一阵批量改成员是一两趟，不是每次一趟。代价照记：代数是本副本的，**并发的另一次写入改的文档可能算到这次头上**（拿到一个不是它造成的 202）；一次动了表、却没改任何文档的写入（新建一个没有预算的组织）在核心不答时也会是 202——分辨要做的正是这里省掉的翻译；写入之前就被拒、之后还是同一份正文被拒的，不算这次的——「写入之前」在处理函数**之前**读，和代数一起（R3，#5896：#5894 在处理函数提交之后才读，中间落地的一趟推送会把这次写入自己造成的拒绝算成写入之前的，写的人拿到 200，这句话那时代码并没有做到；`TestCredAckRacesPusher`，推送器在跑）。池移动改的是凭据的行、不是推送的文档，答 200。**选 202 不选 503 加撤回**：§5.8 已定 1——hub 的库是这些事实的来源，写入成功就是成功；撤回在第一版里造成过误撤别人的写入和连锁，而 202 已经满足「写的人不会在收紧没到核心时拿到一个普通的 200」，收紧本身的时限由上面的 fail closed 管。**谁看得到这个 202**：网页后台（`extras/web-console/src/admin/api.ts`）把任何 2xx（包括 202）当成功，不显示 `credgate_warning`；`bin/` 里没有命令调这几条路径。也就是说今天这个提醒只有直接调 API 的人和 hub 日志看得到，后台要显示它是另外的改动。`fleet.trial.*` 只能经 `/v1/fleet/settings` 写，本来就在闸门里（推不过去 503 撤回）；`fleet_trial_cred.go` / `fleet_trial_sources.go` 里请求以外的写入（转正时给新成员的清单、来源类别）写的是这个人自己的文档，被拒时他自己的调用当场 503，不归 M1。
    - **闸门里的三条路径也先认证**（M-c，原来就有的同一个问题一起修了）：`/v1/fleet/settings`、cred policy、machine policy 的「写入之前」现在在路由自己的认证和管理员检查**之内**才读、才翻译（`credGateAuthed` 包在 `viewerOnly(adminOnly(...))` 里面），闸门的锁也在那里才拿；被拒在外面的请求不翻译、不拿锁。内嵌接法下 `credGateAuthed` 就是处理函数本身。
    - ~~**在用通行证（M-b）：fail closed 够不到已经签出的通行证。**~~ #5896 关（第二轮，不吊销）。fail closed 只在 hub 签发 / 续期 / 预检 / 租约的路上；在用的通行证由中心代理拿去解析（经 hub 的 `/v1/fleet/credproxy/resolve`，或直接打核心的同名回调），按核心那份旧文档判。现在一份文档被拒超过窗口，推送器在一趟**好的**推送之后（`RunCredPush` → `credHoldAfterPass`，另起、同时只一趟，每 30 秒一趟、写入唤醒更早）告诉核心「这份文档过了窗口，这些通行证按它判」（`Remote.HoldStale`，新路由 `gw.HoldStale` = `/v1/gw/passes/hold-stale`，`pass:mint` 范围，只有全范围调用方能调——不在 `narrowRoutes` 里——签名和重放保护同别的 `/v1/gw` 路由）。**暂挂期间**：核心对范围里的通行证（暂挂期间过期、还在 `PassRenewGrace` 7 天续期宽限里的也算——按它最后一秒判，和续期一样：#5900 之前它在 resolve 拿到不可重试的 403（过期）、请求一直硬失败到解除和续期，第二轮核对 L2，`TestHoldPassExpiresDuringHold`：过期后 resolve 是 `credgate_stale`、续期 503，解除后续得上、新的一张解析得到；超过宽限就是它自己的回答），resolve 答「无效、`error: credgate_stale`」（中心代理把它答成 **503 `api_error` 带 `Retry-After: 30`**，客户端会重试；它的缓存最多留 30 秒），rebind 和 Bedrock fallback 也看暂挂（#5900 之前不看，第二轮核对 L3：rebind 什么都不标、答 `credgate_stale`，fallback 答不行，中心代理照常回那次 429），续期答 503 `credgate_stale`（节点的 `fleet-cred-proxy.py` 对续期的 503 本来就是「留着通行证、30 秒后再试」，没改；它只在 403 / 404 时丢掉通行证，照旧）；**不写 `revoked_at`，什么都不吊销**。**解除**：核心收下这个键的推送（`gw.PutPolicy` / `gw.PutBudget` / 删除生效）自己就解除；hub 这边 ensure 或推送看到核心持有这个键现在的正文（`took` / `passSaw` 清记录时）另起一次解除；**自己到期**：每次挂 2 × 窗口、至少 3 个推送周期（`credHoldTTL` = max(2 × 窗口, 3 × `CredPushEvery`)，#5900：窗口小于 15 秒时 2 × 窗口比推送周期短、两次声明之间会断——第二轮核对 L6，`TestCredHoldTTLFloor`；核心的时钟，最多 `credgate.StaleHoldMax` 2 小时），被拒期间 hub 每一趟重新声明（核心只在第一次记一行），hub 停了或死了，暂挂最多 2 × 窗口后自己没了。范围和新调用的 fail closed 同一套规则（`credPassScope`，`TestCredPassScopeMatches` 两边对着查）——`mode` / 池和池账号暂停 / Bedrock 这类全队读的键是所有人；`p:*` 是没有自己 `p:` 的人；`org:<org>` 是这个组织的成员（没有成员就不挂）；`fleet.svc.<n>.*` 是 `svc:<n>`；调用自己的 `p:`、`m:` 也算；折进 `p:` / `m:` 的 `fleet.trial.*` 这几个不算。**`pass:self` 的常驻通行证不排除**：它在核心解析时也按同一批共用文档判（模式、池暂停、服务自己的文档），暂挂可撤销、可重试，排除它就是在这次收紧里漏一类会话。**代价**：核心那边是内存里一张表（`credgate.StaleHolds`），没有暂挂时 resolve / 续期只多一次原子读；有的时候多验一次通行证（核心自己的缓存）。hub 这边每趟最多 64 次**声明**（`credHoldPerPass`；解除和写回之前读戳不算在里面——解除每趟最多是本副本挂着、库里已经没了的那几份，读戳每 `StampsMaxKeys` 份一次）、一份一次、不扫通行证；**先挂所有人的**（范围是全队的：`mode`、池暂停、`p:*`、Bedrock 这类），**其余的按到期先后**（#5910：挂着的按上次成功续上的时间加 TTL，还没挂的算两个推送周期内到期——快到期的已挂键排在新键前面，新键排在还有很久的已挂键前面；全队的只在同一时刻时优先；调用没被核心收下的键——核心拒、单次超时、或被整趟的截止时间截断——等一个推送周期、再失败等两个，**等的期间这一趟不声明它**（不是排到最后：#5910 核对 M-B，只排到最后时正常的续完它照样领头；一趟有键在等时一行 `WARNING credgate hold: <n> document(s) wait out a call the core did not take — not asserted this pass`）；声明同时最多 8 个在飞（`credHoldParallel`），几个挂住的调用只占几个位置，别的照常声明（#5910 核对 M-B：原来逐个调用，12–18 个之前挂过、一直挂住的键能占满每趟的头部，后面正常的暂挂过了 TTL 失效，fail open）。**上界**（#5910 最后核对）：每次调用最多 5 秒、8 个在飞，一趟 30 秒最多吃掉 8 × 30 ÷ 5 ≈ **48 个**挂住的调用；挂住的键多到这个数，正常的键又会排不上，而且退避（一趟、两趟）加上排队，一个恢复的键要接近一个 TTL 才再续上——那时已是核心整体不健康，靠推送失败的告警（#5909 `credgate_push_failing`）和暂挂自己的 TTL 到期兜底，不再加并发。被整趟截止时间截断的调用日志另说一行 `the pass ran out during the hold on <键>`，不提「旧核心没有 gw.HoldStale」。轮转按核心实际收下的推进，不按计划——#5900 第二轮核对 M-B：原来按上次续上的时间从旧到新，一直超时的键不更新、永远在最前，6 个 5 秒超时吃光一趟，从没续过的排在快到期的已挂键前面，`wide` 总在前；`TestCredHoldTimeoutsBackOff` 走到单次超时，挂住 6 个和 16 个（多过同时在飞的数）之前挂过的键、退避按测试缩放，验 10 个正常的键在三个 TTL 里每一趟都在自己的 TTL 内被再续、挂住的键在等退避时不声明，核心恢复后挂住的键各在自己的 TTL 内被再续；每次调用各有 5 秒超时 `credHoldCallTimeout`，一次失败不吃掉整趟；一趟被截止时间截断时一行 `WARNING credgate hold: the pass ran out of time after <n> of <m> holds — <k> left, the soonest to lapse first next pass`——#5900 核对的中危 2：核心慢时整趟共用 30 秒、逐个调用没有单独的超时、截断时不出声，上限以内也是每趟同一个顺序、尾部永远轮不到；`TestCredHoldSlowCoreRotates`）；过了窗口的文档超过 64 份时，这一趟先挂一个全队范围的暂挂（`credHoldOverKey` = `hold over-cap`，不是任何文档的键，所以推送不会解除它），回到 64 份以内的第一趟就解除，否则 2 × 窗口后自己到期（#5900，第二轮核对 M1；`TestCredHoldFleetWideFirst`：70 份个人预算加 `mode`，第一趟先是全队暂挂、再是 `mode`，两趟覆盖全部预算，降到上限以内时全队暂挂被解除）。**选全队暂挂**而不是只靠轮转：轮转一圈要好几趟，期间轮不到的人照旧按旧文档解析；这么多文档同时被拒本来就是事故（核心的钟落后、版本错位），全队可重试的 503 是安全的那一边。**这是取舍**：影响面大——65 份个人文档被拒就让全队在用的通行证 503；阈值以后可以按「TTL 内轮转能覆盖的份数」（≈ TTL ÷ 推送周期 × 每趟能做完的份数）调高，今天取保守的 64。全队暂挂的解除和别的副本也有竞态：一个副本降到上限以内解除、另一个副本那一趟还在上限以上又声明，两边可能来回翻几趟，读的是同一张表，最多一两个推送周期就一致。暂挂这一趟的翻译用这一趟自己的 context，停了就不再翻译（第二轮核对 L7，`credPushDocsCtx`，`TestCredHoldPassCancelled`）。**暂挂只在一趟够得到核心的推送之后、而且这一趟开始在被拒记录之后**才加（第二轮 M2：核心不答不算拒）；有入口键的一趟对别的键照样算数——照样加新暂挂、照样写回、照样续（#5910，#5900 第二轮核对 H1：原来那一趟算「不好」，只续已经挂着的，只要一个键一直被入口拒，全队就不再加新暂挂，`TestCredIngressKeepsAddingHolds`）；**要续的按共享的拒收记录定，不按副本内存**：库里过了窗口的都续，重启或新起的副本第一趟就续上别的副本挂的（#5910，M-A，`TestCredHoldRestartDuringIngress`）；核心整个够不到时照旧不动。日志：hub 第一次挂一行 `WARNING credgate hold: the core has refused <键> for over <窗口> — the passes judged by it are held (credgate_stale, retryable) until it takes it`，解除一行 `credgate hold: lifted <键>`。**选暂挂、不选吊销**（第二轮的决定）：第一版的吊销让节点的代理在下一次续期拿到 403、丢掉通行证、结束会话，节点上没有东西会再签一张，核心收下之后也不会恢复——一次 5 分钟以上的拒收（包括核心 500、入口 413、`replay_full` 被误当成拒收，或一次放宽被拒）就能断掉全队在跑的会话。暂挂对放宽被拒同样多挡，但可撤销、会到期、恢复后同一张通行证接着用。测试：`TestCredLivePassHeldPastWindow`（真核心、真的中心代理解析和续期：窗口内解析得到、窗口内不挂；过了窗口推送器挂上——resolve 答 `credgate_stale`、续期 503 `credgate_stale`、核心里通行证一张没吊销、hub 只记一行；被拒的文档没了、核心持有 hub 的那份——同一张通行证又解析得到，没有新签；推送器停了、hub 不再声明，2 × 窗口后自己到期）、`TestCredHoldOnlyAfterGoodPass`、`TestStaleHolds`（核心的表：范围、到期、收下即解除、空范围不挂）、`TestCredgateStaleIsRetryable`（中心代理：503 带 `Retry-After`，解除后 200）、`TestHoldProxyCallbacks`（中心代理直接打核心的 resolve / rebind / fallback：暂挂时 resolve 是 `credgate_stale`、rebind 什么都不标、答同样的、fallback 被拒；hub 经核心的 Resolve / Rebind / BedrockFallback 同样；解除后三条照常——第二轮核对 L3，#5900）。**解除不撤更新的声明**（#5900，第二轮核对 L4）：hub 的解除带上「多久以前看到核心收下」（`gw.HoldStale` 的 ttl 取负值；老核心把它当成普通解除），核心只解除在那之前声明的暂挂、并答这个暂挂还在不在；hub 这边每个键一个代数，飞着的解除不会抹掉本副本更新的声明（`TestCredHoldLiftKeepsNewer`、`TestHoldLiftNeverUndoesNewer`）。补写之前先读核心的戳：核心持有 hub 现在的正文（另一副本看到收下、清了记录）就不写回、本副本自己的记录也结束；读不到戳就照写（fail closed 那一边；`TestCredHoldWriteBackSkipsTaken`）。代价：看到收下和核心收到解除之间、另一副本新声明的暂挂（网络往返那么短）仍可能被这次解除带走，下一趟重新声明。写回反过来也有一个短的窗：写回带回的是本副本记得的起点，如果那份文档在这之间又换了正文、而核心还没收下新的，旧的起点会让新正文的拒收提前过窗口（提前 fail closed，挡多不挡少），最多到下一次 ensure 或推送看到核心收下就清。**仍开着**（低危，照记）：暂挂在核心进程的内存里——核心重启丢掉，最多一趟推送后 hub 重新挂上（`TestCredHoldAfterCoreRestart`）；核心若跑多个副本，hub 的一次声明只到其中一个（今天的部署是一个核心进程；多副本要把这张表放进核心的库）；范围按通行证声明的机器名比，不按端点所在的 `m:`（L4 的机器那一半：一台改了名、通行证还带旧名的机器，`m:<新名>` 被拒时不挂它）；老的中心代理不认识 `credgate_stale`，按普通的无效答 403 `permission_error`（会话不断、这次请求失败），所以 hub、核心和中心代理要同一个版本。**部署顺序**：老核心没有 `gw.HoldStale`，hub 每一趟一行 `WARNING credgate hold: the core did not take the hold on <键> (an older core without gw.HoldStale? hub and core must run the same version)`，暂挂不生效、在用的通行证照旧按旧文档解析；第一次打开的清单要求 hub、核心、中心代理同一个版本。
    - **核心不答不算拒收**（第二轮 M2）：只有带核心自己的码的 400（`args`：空的或超过 512 字节的键、空正文、版本超前它的钟 1 小时以上；`body`：请求体读不出来）和 413（正文超过上限，码 `body`）算这份文档被拒（`credKeyRefused`）——#5900 之前任何 400 都算，入口或 WAF 自己答的、没有核心码的 400 也会起钟（第二轮核对 L1，`TestCredKeyRefusedCoreCodesOnly`）；空正文 #5900 之前是核心的普通错误、算核心没答，每一趟完整推送停在那个键（L5，现在答 400 `args`，`TestPutEmptyBodyIsArgs`）；429（包括 `replay_full`）、401 / 403（核心不让 hub 进）、5xx、核心编码过来却不是裁决的错误（存储失败）都算核心没答（`credCoreUnreachable`）：推送那一趟失败、退避，ensure 答 `credDown`，不记钟、不挂。没有核心码的 4xx（400、401、403、413 等，408 / 429 除外）在推送里算**入口答的**、见下一句（跳过这个键、这一趟算够得到核心）；ensure 那条路上照旧算核心没答（`credDown`）。没有码的 401 / 403 也算入口答（#5910 定的，#5900 第二轮核对 L2）：核心自己的拒绝一律带码（`refusal` 写 `{error, code}`），而核心整个不让 hub 进时，每一趟最先的读戳就失败、整趟算核心没答，到不了逐个键这一步。`credgate.Unavailable` 多了 `Code`（核心 JSON 回答里的码，只留字母数字）来分辨。测试：`TestCredHoldOnlyAfterGoodPass`（429、500、没有码的 413：推送失败、不记拒收、ensure 是 `credDown`；真的 400 过了窗口：失败的一趟之后、开始在记录之前的一趟之后都不挂，好的一趟之后挂一次）。 **入口答的单个键不挡整趟**（#5900 第二轮，核对的中危 1）：推一份文档时拿到没有核心码的 4xx（408 / 429 除外——那是核心那条路不好、算没答），是核心前面的入口 / WAF 答的：这个键这一趟算失败、一行日志（键和状态码，不带正文），**跳过它接着推别的**（`credIngressRefused`）；这一趟记成失败（错误 `credIngress` 列出这些键，`credgate_push_failures` 跟着加，`/healthz` 的最后错误就是它），但对别的键照样算数：它看到的拒收和收下照样记（`passSaw`，入口键当未知、既不清也不记——#5910，#5900 第二轮核对 L1：原来跳过整个 `passSaw`，核心已经收下的文档在共享记录里清不掉），之后照样加新暂挂（上面「在用通行证」）。入口键自己在窗口内算「还没判」；**被入口拒超过窗口，按被拒处理，起点是入口开始的时候**，于是马上过窗口、依赖它的新调用 fail closed、在用的通行证暂挂（#5910，H1）——hub 看正文分不出这次写入是收紧还是放宽，取安全的那一边；入口开始的时间在副本内存里，**重启后从头数一个窗口**，过窗口之后记在库里就不再丢；它和 `passSaw` 一样有读序保护：读得比已记的那一趟早的推送（闸门的一趟和推送器的一趟可能乱序落地）什么都不改，迟到的旧的好一趟不会把入口还在答的键的钟清零（#5910 核对，`TestCredIngressClockReadOrder`）。有入口键的那一趟照样写回（`TestCredIngressPassWritesBack`：共享记录丢了的拒收，这一趟之后写回）。**运维风险（取舍，照记）**：入口键过了窗口一律按被拒挂上，分不出收紧和放宽——WAF 误伤一份全队文档的**放宽**（比如把 `mode` 改回宽松、解除池暂停），5 分钟（默认窗口）后全队在用的通行证 503、新签发 fail closed，直到入口放行这一个键。选它是因为反过来更糟：WAF 挡住一次收紧，不挂就是一直按旧的宽松判。提前知道靠告警：#5909（P2b 3/5，**本 PR 依赖它，它还没合并**）的 `credgate_push_ingress` 在入口对某些键答无码 4xx 满 2 分钟时就响、点名这些键——默认 5 分钟的窗口下早于窗口一半；窗口调到 4 分钟以下时它晚于一半，要把告警阈值一起调。同一个键连续被入口答超过窗口，每一趟一行 `WARNING credgate push: <键> answered <状态> by what stands in front of the core (no core code) for <时长>`。以前这个键让整趟在它那里停下，后面的键推不到。测试 `TestCredIngressKeepsAddingHolds`（入口对一个键一直答无码 400：排在它后面的键照样到了核心；窗口内不算拒收；这期间新出的真拒收过了窗口照样挂上；入口键过了窗口按被拒记下、起点是入口开始的时候、挂上；核心这期间收下的文档记录被清、入口键自己的不清；过了窗口有 WARNING）。
    - 测试：`TestCredRefusedSharedFailsClosed`（**真的核心自己拒**：池暂停的键超过 512 字节，没有前置代理——窗口内签发 200、`/healthz` 带计数和时长、两趟推送两行 WARNING；过了窗口签发 / 续期 / 预检 503 `refused_stale`、租约的 ensure 拒；键没了、推送一趟后恢复）、`TestCredRefusedClockSurvivesRestart`（被拒之后同一个库上起一个新 Server：在原来的截止时刻 fail closed，不是从重启算；核心收下后记录清掉，再重启不挡）、`TestCredRefusedClockSharedByReplicas`（两个副本一个库：后看到拒绝的副本按先看到的那个时间到期；一个副本看到核心收下，另一个也不挡）、`TestCredLivePassHeldPastWindow`、`TestCredHoldOnlyAfterGoodPass`、`TestCredHoldMarkRecovered`、`TestCredRefusedScope`（模式被拒挡所有人；组织预算被拒只挡成员）、`TestCredAckWriteRefused`（组织预算被拒：202 带 `credgate_warning`、值留着；核心收下时 200）、`TestCredAckPaths202`（成员、组织、池三条路径各自 202；池移动 200；核心收下时 200）、`TestCredGateUnauthTranslatesNothing`（八条路径没有凭据的 POST 一次翻译都不做；管理员的闸门写入照样翻译、推送）、`TestCredGateNonAdminTranslatesNothing`（#5896：登录了、不是管理员的人对同样八条路径的 POST 被路由自己的权限检查拒掉，一次翻译都不做）、`TestCredAckWritesOnePass`（12 个并发的组织预算写入对一个慢核心：同时在飞的 ack 推送从来不超过 1 趟）、`TestCredPushCoreDown`（核心停掉时改组织预算 202、值留着）、`TestCredRefusedEmbeddedNothing`（内嵌：不读窗口、不记时长、闸门不在链上、`/healthz` 没有推送的字段；#5896 起也不挂、不建表、不碰缓存、不转调度的顺序）；BREAK-IT `credgate-shared-refused-unbounded`、`credgate-refused-clock-restart`、`credgate-ack-unauth-translation`、`credgate-live-pass-past-window`、`credgate-refused-clock-races`、`credgate-core-noanswer-as-refusal`。
  - ~~L1：核心那份正文相同、版本较旧时被信任；另一副本更早的、还在路上的推送或删除可能之后才落地，暂停最多缺 30 秒加一趟。~~ #5916 关（第一轮核对 M1 之后改成「下限」）：核心每张文档表多一个**下限**（`credgate_doc_floor`，路由 `gw.FloorPolicy` / `gw.FloorBudget`：`policies/floor`、`budgets/floor`，范围同 put；只升不降，不超过核心的钟）——版本低于下限的推送和删除一律 stale，包括核心上没有的键。推送那一趟（`pushDocsWire`）照旧信任「同正文」的键，推完、删完之后**每个版本、每张表只做一次**：把下限立到这次读库的版本，再读一次核心的 stamps，这期间被另一副本更早读的推送或删除换掉的键（正文不再是这次读的、版本又低于它）重推或重删。下限立起来之后更早的读再也落不了地，所以这一眼是最后一眼；两边都没有的键（hub 删了、核心只剩墓碑）也不会被更早的推送带回来（第一轮 L-e）。ensure（`ensurePush`）只在本副本的下限还没到这次读时，对「同正文、版本旧」的那几个键做一次按正文 + 版本比较后写（`gw.BumpPolicy` / `gw.BumpBudget`，`policies/bump`、`budgets/bump`，一次最多 512 份 `{key, sha, version}`；核心用 `BumpCredgateDoc` 一条 `UPDATE … WHERE version = 读到的 AND body = 读到的`，中间落地了别的正文就不写、答 `BumpOther`，hub 照常推——第一轮 L-a），每份之前查请求的 context；答 `BumpRaised` / `BumpNewer` / `BumpOther`。**下限、再读、抬版本都永远不让一趟或一次 ensure 失败**（第一轮 M1）：超时、出错、核心不答都退回原来的「同正文就信」，记一行日志，下一趟再立；ensure 一次抬版本最多 `credBumpTimeout`（500 毫秒）。老核心（404）记住 `credBumpOldFor`（10 分钟），期间不再问，WARNING 只说一次（第一轮 L-d）。代价：版本动了之后每个副本每张表一次下限、一次 stamps，与键数无关；ensure 只在下限跟上之前那段时间、只对自己那几个键抬。测试：`TestCredBumpLatePushLoses`、`TestCredBumpLateDropLoses`（推送那一趟和 ensure 各一遍）、`TestCredBumpLateInsideTheRoad`（晚到的写在 hub 读完核心之后、立下限 / 抬版本之前落地）、`TestCredgateBumpFloorRoutes`（两种路由的回答、下限只升不降、低于下限的新键推送被拒）、`TestCredBumpOldCore`（只问一次）、`TestCredBumpSlowCoreNotDown`（600 个同正文旧版本的文档，多于一次 512 份、核心在下限和抬版本上挂住：一趟不算核心不答、失败数不涨，ensure 和签发不 503）；`TestCredEnsureUnderLoad` 比正文、版本不回退，并数核心收到的推送（负载下这个人的文档不再被推，第一轮 L-g）；BREAK-IT `credgate-push-replicas`。
  - ~~L2：版本没动时两条快路径都只靠本副本的记忆；核心空着回来、或从更旧的库恢复，要到下一次对账才发现。~~ #5894 关：一趟推送失败（核心不可达、读库失败、核心一直持有更新的），或一趟在本副本上**它开始写之前**已经走通过的同一个版本上又得推或删（`wireResult.wrote > 0`，核心不再有那一趟留下的），就丢掉整趟的版本和每个键集的 ensure 记忆（`credForgetSeen`），下一次调用重新问核心。两趟同一个版本、同时在写（闸门的和推送器的）不算（第二轮 L-4：原来后结束的那趟会把它当成核心丢了文档）。核心空着回来、版本又没动时最多晚一趟（30 秒），和内嵌的基线一样。测试：`TestCredPushCoreLost`（同一地址换成空核心、一趟推送后记忆清空且核心补齐；核心不在时一趟失败也清空）；BREAK-IT `credgate-core-restarts-empty`。
  - ~~L3：拒绝的窗口自己续上。~~ #5894 关：跳过「刚被拒过」的正文不再记一次拒绝、不改原因（窗口和原因都是核心那次回答的），过了 30 秒的第一次 ensure 再推。测试：`TestCredRefusalWindowExpires`；BREAK-IT `credgate-refusal-window-renews`。
  - L4（部分）：每个副本同时在飞的 ensure 最多 32 趟（`credEnsureFlightsMax`，超了在这一趟自己的 5 秒里等位置），一阵子很多键集的第一次调用不会同时翻译、同时打核心（#5894）。查询数：`TestCredEnsureUnderLoad` 数着一次签发处理函数的查询数（3 人和 43 人一样），按 key 读 stamps 每 512 个键一次调用（`TestCredEnsureStampsOldCoreAndMany`）。第二轮 L-4：一趟推送看到的结果带着它读库的时间，比已经用过的那趟更早读库的不再改 M1 的钟（`passSaw`）——钟本身也已经在库里（M-a）。~~仍开着：有任何被拒时整趟推送的快路径不用，每个键集版本一动就走慢路径。~~ #5916 关（改代码，没有靠实测数字）：一趟整推记下它被拒的键（`carried(seq, refused)`），ensure 的快路径（`fullAt(s0, own)`）只在这次调用**自己的**文档（`credEnsureOwn`：本人的 `p:` 和预算、这几台机器的 `m:`、本人的暂停等）有一份在里面时才不用——那一次走慢路径，照旧答 `credOwnRefused`；别人的、共用的被拒不挡快路径，和慢路径的结论一样（共用的被拒在窗口内照核心持有的判，过了窗口 `anyStale` 让所有调用走慢路径、fail closed）。测试：`TestCredFastPathOthersRefused`（别人的暂停被拒：这个人的 ensure 不调核心；被拒的那个人得 `credOwnRefused`；改回之前每次都调核心——红）；BREAK-IT `credgate-ensure-shared-key-refused`。
  - ~~L5（F5 只修了一部分）。~~ #5894 关：见已定 5。第二轮 L-5：一趟推送对核心的调用合起来最多 2 分钟（`credWireMax`——闸门的锁跨着它们），进程停下时（推送器的 context）立刻停，哪怕这一趟自己的截止已经过了。**svcDispatch 在第二轮之前也有 L5 那种误读**（L-1）：ensure 自己 2 秒等完、或 32 个位置满了，都被当成核心不可达、整轮调度直接返回；现在只有核心没有回答（`credDown`：stamps、推送或删除的调用没有回答）才停这一轮，别的只跳过这一个服务。测试：`TestCredPushWireOwnClock`（这一趟的 context 只剩 200 毫秒、核心每次 300 毫秒才答：照样走通，不算核心不可达）、`TestCredPushSlowTranslation`、`TestCredEnsureSlowIsNotDown`（核心 3 秒才答：ensure 报错但不是 `credDown`；核心不在：是）；BREAK-IT `credgate-push-translate-slow`。
  - ~~L6：`ensureEndpointMoved` 在请求路径上是 O(全部机器文档)，查询之间不查 context。~~ #5894 关：**不是多余的**——核心偏向声明的机器只管带机器的调用，续期的声明原来不带机器（L10，#5916 起带了），核心按 key 取第一份列着这个端点的 `m:`，靠的正是这一步先把旧文档修好或删掉。第二轮 L-3：它不再在这次调用的 ensure 里跑——ensure 回答之后另起，自己 30 秒的钟（`credMoveTimeout`），每个副本同时最多 4 个（`credMovesMax`，满了这一个留给下一趟对账、记一行日志），读库出错、核心不答都只记日志，**永远不让这次调用失败**——这次调用自己声明了机器，核心按它那份判。每次最多看 64 份别的 `m:`（`credMoveMax`）、每份之前查 context；候选仍是按字母序的前 64 份，不是「列着这个端点的」那几份：核心的 stamps 没有正文，按正文挑要多读每份文档，不便宜；看不完的留给下一趟对账（它按 hub 的翻译重推每份 `m:`，30 秒）。测试：`TestCredEnsureMachineRenamed`（等到另起的那一步做完）；BREAK-IT `credgate-machine-renamed`。很多机器时的测试仍没有。
  - ~~L7（闸门）：`before` 来自 2 秒的设置缓存；`ForgetPass` 也在同一把锁里跑。~~ #5894 关：`before` 和撤回时的「现在」都直接读库（`FleetSettingsNow`）；闸门里三条路径的 `ForgetPass`（cred policy、激活、machine policy）记下来、在锁放开之后、回答之前跑（`forgetPass` / `gateForgets`）——**不改提交 / 撤回的语义**：核心每收下一份文档自己就丢掉判定缓存，写入那次 `ForgetPass` 和推送、撤回本来就没有先后关系，只要在回答之前（F7）。内嵌闸门不在链上，`forgetPass` 照原样立即调。每次闸门写入在锁里多一次全量翻译（有被拒时第三次）照记、不改；第二轮起只有过了认证的写入才做（M-c）。测试：`TestCredGateBeforeFromDB`（另一副本刚写了一份核心会拒的文档、本副本缓存还是旧的：本副本另一个键的闸门写入 200，另一副本的写入不被撤）；BREAK-IT `credgate-gate-unrelated-refused`。
  - ~~L8：服务暂停是每副本的，领头副本最多 30 秒里照样调度。~~ #5894 关：领头副本起一个服务的运行之前，用和签发同一组键做一次 ensure（`credDocsEnsure(ctx, p, svcRunMachine)`，版本没动时一条查询）——别的副本看到的拒绝这里重推一次就知道，之后 30 秒内不再推；核心没有回答就这一轮什么都不起（第二轮 L-1：只有没回答才这样）。测试：`TestSvcDispatchLearnsOtherReplicaRefusal`（真核心前面放拒绝的前置代理，另一副本先看到）；BREAK-IT `credgate-leader-misses-refusal`。
  - ~~L9：托管任务的轮次没得到服务运行那套处理。~~ #5894 关。原来的重试策略：认领时尝试号加一；执行器失联（租约过期）且尝试号 < 2 时放回队列、吊销通行证，第二次失联结束成 `runner_lost`；签发失败当场 `infra_error`、不重试；排队超过 24 小时 `queue_timeout`。现在远程接法下签发得到 `credgate.ErrUnavailable`（核心不答、文档推不上去、任务执行机的 `m:` 被拒、或 `refused_stale`）时这一轮原样放回队列、尝试号退回认领前（`store.ReturnRunnerTask`，不算失联那两次）。第二轮 L-2：**按时间、不按次数**——第一次放回之后 15 分钟内（`runnerReturnsSpan`）一直放回，每次放回之后这个副本的认领先跳过它一阵（`runnerReturnHold`：5 秒起、每次翻倍、最多 2 分钟；`store.RunnerClaim.Hold`，内嵌接法是 nil、什么都不跳过），所以执行器几秒一次的轮询不会在几秒内把它用完；过了 15 分钟照旧 `infra_error`；核心明确拒签的照旧结束。记账在每个副本上：轮询另一个副本的执行器不受这里的等待约束。测试：`TestRunnerTurnReturnedWhenCoreRefuses`（等待中的 10 次轮询既不放回也不花尝试；每 5 秒一次轮询 14 分钟只在每次等待到期时放回；过了 15 分钟结束）；BREAK-IT `credgate-runner-turn-unavailable`。
  - ~~L10：机器改名期间的续期：续期的声明不带机器，核心按 key 取第一份 `m:`，直到推送器下一趟。~~ #5916 关：节点续期和核验自己的通行证时（`nodePassClaims`，只在远程接法下）声明带上节点现在的机器名，和签发一样；核心的 `machineOf` 优先选名字对得上的那份，不再落到按 key 的第一份（旧名字）上，不靠下一趟对账。内嵌的声明不变（只有端点）。测试：`TestCredRenewDuringRename`（旧名字的 `m:` 排在前面、版本高到推送改不动它，这个人的机器名单只有新名字：不带机器时续期 403「这台机器暂未对你开放」，带了 200；内嵌声明不带机器）；BREAK-IT `credgate-machine-renamed`。
  - ~~L11：`ForgetPass` 同步等核心：核心挂住时用户面的写入和运行结束的路径各要约 30 秒、不能取消。~~ #5916 关：远程接法下 `ForgetPass` 走 `credForget`（`api/cred_forget.go`）：**先记再发**——记在本副本内存和共用的表 `credgate_forget`（只远程有，`CredRemoteInit` 建，和拒收的钟同一种做法），核心收下后按（id, 时间）清掉那一条（第一轮 L-b：写入答完、调用失败之前进程被杀也不丢）；调用在自己的钟上跑（`credForgetCallTimeout` = `credPushTimeout`，所有尝试合计；进程停下取消它），普通写入最多等 `credForgetWait`（1 秒），挂住时写入照常回答；**紧急停用**（`admin_emergency.go`，`credForgetSure`）等到核心确认或调用的上限（约 `credPushTimeout` + 1 秒）再答。没收下的记一行 WARNING，本副本每 2 秒、每个副本每趟到了核心的推送之后（入口 / WAF 拒了一部分的趟也算，第一轮 L-c）再问；「全部」的 forget 盖掉它之前要的单张。过了核心判定缓存的寿命（`PassCacheTTL`，30 秒）的记录直接删掉、不再问。**这改了第五轮 F7 的约定**（第一轮 M2，如实写）：原来撤销类写入答 200 时核心已经忘掉通行证；现在只有核心在 1 秒内答得上时才是这样，核心慢（超过 1 秒）或挂住时，被吊销的通行证还能照核心缓存里的旧判定用到 `ForgetPass` 落地，最多到缓存过期（30 秒）——和 master 上核心挂住时的最坏时长一样，只是写入不再陪着等；紧急停用仍是答之前生效（核心不答时最多等到上限，然后照上面补做）。共用表只是**尽力**的补做：跨主机按记录里的时间清，时钟差只会让一条多问一次（ForgetPass 重复无害），不会少问；30 秒之后不再问，60 秒之后删（第二轮 L-1）。闸门里的几条照旧在锁放开之后跑（L7）。内嵌不变。测试：`TestCredForgetHungCore`（核心在 forget 上挂住：`ForgetPass` 和一次 machine policy 写入都在约 1 秒内回答、改回之前要等调用的全部尝试——红；发之前记录已经在表里、有 WARNING；核心恢复后补发、记录清掉；另一副本的记录被这里的补发带走，超过 30 秒的不发直接删）、`TestCredForgetEmergencyWaits`（核心 1.5 秒才答：普通写入 1 秒内答，紧急停用等到核心收下才答）；BREAK-IT `credgate-core-hangs`（锚点换成有上限的调用和先记）。
  - #5916 第一轮核对留下的：**L-f** 没关——中心代理的 resolve / rebind / fallback 校验（`pass.go` 的 `MachineDenied`）仍按 key 取第一份 `m:`：它拿到的 `PolicySource` 只有正文、没有通行证行里的机器，要改接口，留着；机器改名期间这条路靠推送器下一趟对账（30 秒），和 L10 之前续期一样。
  - #5916 第二轮核对（两份独立核对：无高危；第一轮的 M1、L-a–L-e、L-g 确认已关，M2 照上面 L11 写的接受）留下的三条中危和低危，#5918 关：
    - ~~**M-F1：核心的下限高过 hub 的版本时，收紧永远落不下去，也没人发现。**~~ #5918 关。原来：hub 的版本是建表起每次写入加一的计数，下限路由只按核心的钟加 1 小时查上限；被下限拒的推送 hub 只记 stale 的版本（`atLeast = stale+1`，每趟只涨几下），ensure 把下限拒绝当成「核心有更新的读」照样签发——hub 的库从备份恢复，或者带 `policy:write` 的调用方把下限设到前面，暂停、吊销、收紧的预算都到不了核心。现在：
      - 推送那一趟：一次推送或删除被拒成 stale、stamps 又说不出为什么时，**读**一次这张表的下限（`gw.FloorPolicy` / `gw.FloorBudget` 按 1 问——下限从不往下走，所以这只是读；只有整趟按 v 推完之后趟末那一次才抬它，#5918 第一轮核对 2；每半边最多一次），下限在 v 之上就把计数器直接抬到下限 + 1、这一趟重读；趟末立下限时答回来的下限比 v 高也一样。核心持有的文档版本比 v 高本来就是这样跳过去的（`staleAt(st.Version)`）。计数器比这个副本走通过的一趟还低（`wentBack`：计数器只会往上走，库被换回去了），丢掉对核心的全部记忆（`credForgetSeen`）。
      - ensure：核心持有的版本（stamps 里最高的，或推送被拒之后问到的下限）比 hub 库**现在**的计数器还高，就不是「核心有更新的读」——另一副本的读不会超过库里的计数器——这一趟不放行（`credSeqBehind`）：`ensureFlight` 把计数器抬过去、在新版本上再做一次。只比这次读新、不比库里的计数器新的，照旧是别的副本更新的读。ensure 读下限也是按 1 读、从不抬；读下限出错或超时（500 毫秒）就是核心不答（503），不再按「核心有更新的读」放行（#5918 第一轮核对）；没有这条路由的老核心（404）照旧——hub 和核心必须同版本（CREDGATE-CUTOVER「同一个版本」）。
      - 下限路由：不超过这张表现有的最高版本（墓碑也算）加 `credgate.FloorAhead`（2 的 30 次方）；要得更高就立到那儿、答回实际的下限（新存储方法 `CredgateDocTop`）。上限按饱和加法算，不会溢出成负数；删除路由和推送一样不收超过核心的钟加 1 小时的版本（墓碑也算进表的最高版本，#5918 第一轮核对 3）。趟末立下限没出错就记「这张表的下限已立」，记的是答回的下限和 v 里小的那个：被封顶在 v 以下的表（一张 2 的 30 次方次写入都没动过的表）ensure 照样抬、下一趟再问（#5919 G-c）。核心的钟加 1 小时的上限照旧。
      - hub 不跟核心走到自己的钟加 2 小时以外（`credVersionAhead`）：核心答的文档版本或下限超过它，推送那一趟不跳（照旧每次加一），ensure 答核心不答——坏了的、或者不是核心的那一端不能把 hub 的计数器推到 MaxInt64（#5918 第一轮核对）。
      - 库在跑着的 hub 底下被换回去：ensure 读到的版本比这个副本走通过的一趟还低时，再读一次计数器，仍然低就丢掉记忆（`credCounterBack`），快路径和已经记下的 ensure 都不再用（#5918 第一轮核对；另一趟读得晚、先完的竞态不会被当成回退：那时再读的计数器不低）。
      - 测试：`TestCredCounterBackTighteningLands`（三种情况，推送那一趟和 ensure 各一遍：计数器回退 1000（恢复，hub 不重启）；调用方把两张表的下限立到 1000 之前（只有下限）；调用方把这个人的预算推到 1000 之前（只有文档）。暂停和更低的预算一趟之内落到核心，计数器跳过核心见过的版本；去掉推送那一趟的问下限、ensure 的问下限、ensure 的「比库还新」或 `credCounterBack`，各红一种）、`TestCredgateFloorNearTheTable`（「现在」立到表的最高版本加 2 的 30 次方、低的不降、空表立到 2 的 30 次方）、`TestCredEnsureFloorReadOnly`（ensure 的推送被拒之后读下限、下限不动；按 v 问时红）、`TestCredEnsureFloorFailsClosed`（读下限挂住：核心不答，不放行）、`TestCredCoreVersionPastClock`（核心的下限接近 MaxInt64：推送那一趟和 ensure 都不跟、ensure 失败）、`TestCredgateFloorNoOverflow`（表的最高版本接近 MaxInt64 时下限照样能立；超过钟的删除被拒）。
    - ~~**M-F2：ensure 的抬版本占签发的 2 秒预算，慢核心多出 503。**~~ #5918 关：ensure 记着这一趟花了多久和最慢的一次调用；抬版本之前估「抬版本 + 后面的删除 + 另一半的 stamps」，每次按最慢的那次算，加 150 毫秒余量（`credBumpMargin`），超过调用方剩下的等待就不抬，照原来「同正文就信」。剩下的等待按发起这一趟的调用方自己的截止算（`credFlight.deadline`：它读版本、等前一趟、等位置、翻译花掉的都算），读下限的那次调用也算进最慢的一次（#5918 第一轮核对）。不抬时 L1 的保护让给推送那一趟的下限：版本一动推送器就有一趟，它推完立下限。测试：`TestCredEnsureBumpSlowCoreUniform`（核心每次调用 600 毫秒：一半 stamps + 推送、另一半 stamps，约 1.8 秒，不抬、不 503；去掉这一步红）、`TestCredEnsureBumpCallerDeadline`（调用方只剩 1.6 秒、核心每次 400 毫秒：不抬、按时回答；按这一趟自己的开始算时红）。
    - ~~**M-F3：ensure 的抬版本把同一个版本上的并发收紧推送变成 stale。**~~ #5918 关：ensure 只抬到 **v-1**（它读的版本的前一个），已经在 v-1 的同正文不再抬；核心的 bump 回答跟着改：同正文在要的版本或更高答 `BumpRaised`，别的正文**高于**要的版本才是 `BumpNewer`，等于的答 `BumpOther`（hub 推）——在 v-1 晚到的写和 hub 的读一样旧，不算更新的读（`TestCredBumpLateInsideTheRoad` 的 ensure 那条靠它）。于是在 v-1 或更早读的推送 / 删除照旧输（L1），在 v 读的（写入提交之后、计数器加一之前读到的）推送赢。新 hub 配老核心时老核心对 v-1 的回答还是旧的含义（同版本别的正文答 `BumpNewer`、被当成更新的读）——hub 和核心必须同版本（CREDGATE-CUTOVER「同一个版本」）。同版本两次推送本身的竞态（一次在提交之前读、一次在之后，都在 v 推、先到的赢）早于 #5916、和抬版本无关：计数器加一之后立刻唤醒推送器，下一趟在 v+1 上把它改对，ensure 在那之前可能按先到的那份判——照记，不改（要改就得把计数器加一和写入放进同一个事务）。测试：`TestCredBumpSameVersionPushWins`（ensure 把 A 抬到 v-1，另一副本在 v 推更紧的正文：收下；抬到 v 时红）；`TestCredgateBumpFloorRoutes` 改成新的回答。
    - ~~L-1：清理按本副本的钟。~~ #5918 关：过了 `credForgetKeep`（30 秒）的记录不再发，过了两倍（60 秒，本副本的钟）才删——钟快不到 30 秒的副本不会在写它的副本还要发的时候删掉它。写它的副本自己内存里也有一份，照样补做到 30 秒。测试：`TestCredForgetHungCore` 末尾（45 秒前的记录不发、不删）。
    - ~~L-B：紧急停用把本地停放在等核心之后。~~ #5918 关：只在远程接法下，`emPersonStop` 里核心的 `ForgetPass` 和本地停（`PersonStop` 设置、`stopPersonSessions`）同时走，回答等两边都完；核心没在上限内确认，结果带 `core_forget: unconfirmed`（照 L11 补做）；节点重新租用（`BroadcastCreds`）在核心答了（或调用放弃）之后立刻发，不等本地停。**内嵌照原样**：吊销之后立刻 `ForgetPass`、立刻通知每个节点，再写停用设置、停会话（#5918 第一轮核对 1：第一版把内嵌的通知也推到了停会话之后，最多晚 10 秒）。测试：`TestCredEmergencyStopLocalFirst`（远程，核心 1.5 秒才答：停用设置在核心答之前就写了、回答在核心答之后；核心挂住：在调用上限内回答、`unconfirmed`、设置照写；改回先等核心红）、`TestEmergencyStopEmbeddedOrder`（内嵌：节点在每个 `worker_stop` 之前就收到 `TypeCreds`；第一版红）。
    - ~~L-4：核心删除时读下限的错误被吞掉。~~ #5918 关：读不到下限就答错误，不再答「没删」。
    - ~~L-6：「renew claims no machine」的注释过时。~~ #5918 关：改成「节点的续期和核验带机器，不带机器的只剩中心代理那条路（L-f）」。
    - ~~L-D：`TestCredBumpSlowCoreNotDown` 有一句检查不跑。~~ #5918 关：测试前置代理在挂住之前就记下下限 / 抬版本的调用，测试先确认这一趟问过下限再检查「挂住的不算立过」，并加上这一趟的时长上限（两次调用的钟加 3 秒）；紧急停用经过 `emPersonStop` 本身的测试见 L-B。
  - #5918 第二轮核对（两份独立核对：无高危；第一轮的三条中危都已关，内嵌接法确认和 master 一致）留下的，#5919 关（内嵌接法不碰：这几处都只在远程接法下走）：
    - ~~**G1（中危）：慢核心上读下限让签发 503。**~~ #5919 关。原来：ensure 的推送被拒成 stale 时一定读一次下限，这次读固定最多 `credBumpTimeout`（500 毫秒）；读失败或超时就是 `credNoAnswer`（503，svcDispatch 停这一轮）——核心健康但每次调用约 600 毫秒、另一副本先推了同版本时，读下限超时、签发 503（#5918 之前同样的调用成功）。现在：读下限用调用方剩下的时间（`deadline` 减 `credBumpMargin`、再减这半边还要做的推送和删除、之后每半边的 stamps，各按最慢的一次调用算；#5919 第一轮核对补上了这半边的推送）；剩下的不到最慢一次调用的两倍（也不到 `credFloorReadMin` 200 毫秒）就不读——只有这个副本自从它对核心的记忆开始以来见过核心立这张表的下限（`floorKnown`，重启、计数器回退都会丢掉它），才照 M-F1 之前「stale 就信核心」；没有这个证据，这一次调用失败（不算核心不答、svcDispatch 照走），由推送那一趟用自己的时间读下限、跳计数器（#5919 第一轮核对 1）；读了就给它这段时间，答回的下限比计数器高才走 `credSeqBehind`；有这么多时间还读失败或挂住，仍是核心不答、不放行（M-F1 的不放行不重开）。读下限的那次调用算进最慢的一次（`lat`）。stamps 已经说明这个键有更新的版本时本来就不推、不读下限。测试：`TestCredEnsureFloorSlowCore`（「uniform」：每次调用 600 毫秒、同版本的推送先到，不读下限、签发成功；「slow-floor」：调用 100 毫秒、读下限 700 毫秒，有时间就读、读到、成功；改回固定 500 毫秒两种都红）、`TestCredEnsureFloorHangsSlowCore`（调用 100 毫秒、读下限挂住：503；`TestCredEnsureFloorFailsClosed` 照旧）。
    - ~~低危 G-a：下限的「读」会写核心的库。~~ #5919 关：下限路由按 0 问就只读（`CredgateDocFloor`，什么都不写，走读连接、不排在写后面；负数照旧是参数错误），推送那一趟和 ensure 读下限都按 0 问（`credFloorRead`：#5919 之前的核心对 0 答 400 args，就按 1 读、记住以后都按 1——新 hub 配老核心不让调用失败，#5919 第一轮核对 2）；两张文档表加了 `version` 的索引（`credgate_policies_version` / `credgate_budgets_version`），立下限时的 `MAX(version)` 走索引。测试：`TestCredFloorReadWritesNothing`（新核心上按 0 读、ensure 读下限之后 `credgate_doc_floor` 都没有行；按 1 问时红）、`TestCredgateDocTopIndexed`（SQLite 的查询计划用到这两个索引）。
    - ~~低危 G-b：推送那一趟的「恢复」WARNING 在正常多副本下会误报。~~ #5919 关：读到的下限比这一趟的 v 高时先重读计数器，只有下限也高过计数器（真的回退了、或者有人把下限立到了前面）才记 WARNING（`credFloorAhead`，两处读下限都走它）；另一副本更晚的一趟立的下限不记，这一趟照样跳过去重读。测试：`TestCredPushFloorOtherReplicaQuiet`（另一副本的下限：不记；下限高过计数器：照记）。
    - ~~低危 G-c：下限被封顶在 v 以下时也记成「已立」。~~ #5919 关：趟末分开记核心答回的下限（ensure 的抬版本看它：被封顶的表照样抬）和这一趟问下限时的 v（推送那一趟看它：同一个 v 不再问，版本动了才再问——#5919 第一轮核对：只记 min 时一张空表每趟都多一次立下限和一次 stamps）（这改了上面 M-F1 里「答回的比 v 低也算」的说法：现在不算）。测试：`TestCredFloorCappedNotSet`（计数器比表里最高的版本高出两倍的封顶：答回的下限低于 v，`needsFloor` 仍为真；记成 v 时红）。
    - ~~低危 G-d：`credCounterBack` 只在 `fullOK` 为真时起作用。~~ #5919 关：副本记下自己读到过的最高版本（`maxSeq`：每一趟读的版本，成功的 ensure 的版本），比它低就算回退（不管上一趟成没成）；推送那一趟用同一个 `credCounterBack`；重读计数器失败时它答「记忆不能用」，ensure 不走快路径、也不用 `e.done` 里的记忆。测试：`TestCredCounterBackAfterFailedPass`（上一趟没走通、库在底下换回去：收紧在 ensure 里落到核心；重读失败时不用记忆；去掉 `maxSeq` 或重读失败照旧放行，各红）。
    - ~~低危 G-e：抬版本之前的估算没算读下限要的时间。~~ #5919 关：之后的每半边按 stamps 加一次读下限算（各按最慢的一次调用）。测试：`TestCredEnsureBumpCountsFloorReads`（核心每次 530 毫秒、第一半边抬版本、第二半边推送：不抬、按时回答；不算读下限时抬了、超时红）。
    - 已定、照记 G-f：M-F2 跳过抬版本时 A→B→A 的窗口（L1 的保护让给推送那一趟的下限）照上面的取舍保留；这个窗口随核心变慢而变宽——核心越慢，ensure 越常跳过抬版本（G-e 让它更常跳过），推送那一趟（同样慢）立下限也越晚；窗口的上界是一趟推送加立下限的时间。不挡切换。
  - #5919 第一轮核对（两份独立核对：无高危，G1 确认关了，内嵌不变）的两条中危和低危，#5919 自己关（写进了上面 G1、G-a、G-c 各条）：
    - ~~中危 1：「时间不够就信核心」重开了 M-F1 的放行。~~ 库从备份恢复、副本重启（对核心的记忆清空），核心慢或调用方排队耗掉了时间时，恢复前的文档被信，直到后台推送跳计数器。现在没时间读下限时只在有证据（`floorKnown` 且没回退）时信，否则只让这一次调用失败。测试：`TestCredEnsureNoTimeRestoredFailsClosed`（下限立在计数器前面、副本重启、核心 600 毫秒：调用失败、不是 `credDown`、暂停没落到下限下面；之后推送那一趟落下它；改回「没时间就信」红）。
    - ~~中危 2：新 hub 配老核心，老核心对按 0 读下限答 400 args，ensure 失败。~~ 现在 400 args 时按 1 读（`credFloorRead`），记住、只多一次被拒的调用。测试：`TestCredFloorReadOldCore`（前置代理像老核心那样拒 0：ensure 照样读到下限、成功，日志只记一次；去掉退回红）。
    - ~~低危~~：空表 / 被封顶的表每趟多一次立下限——分开记（`floorAskDue`），测试 `TestCredFloorCappedNotSet` 加了「同一个 v 的下一趟不再问」；`CredgateDocFloor` 走读连接，测试 `TestCredgateDocFloorOffTheWriter`（写连接被占着时照样答）；读下限给这半边剩下的推送留时间，测试 `TestCredEnsureFloorReadKeepsPushes`（核心 250 毫秒、读下限 750 毫秒、stale 之后还有三次推送：不读、按时回答；不留时间红）；PR 描述说的 BREAK-IT 行和 G-f 在 #5919 的文档提交里。
  - #5919 第二轮核对（两份独立核对：无高危；第一轮的两条中危、四条低危都关了，内嵌不变）留下的：
    - **已知、守住（中危）：库在不重启的副本底下原地恢复。** 没时间读下限时，ensure 靠「本副本见过核心立这张表的下限（`floorKnown`）+ 计数器没回退（`wentBack`）」信 stale，这两样都是副本自己的记忆。hub 的库在副本不重启的情况下原地恢复、而恢复后的计数器又不低于这个副本记得的最高版本时，两样都认不出：最多到下一趟后台推送（约 30 秒）跳过计数器之前，签发 / 续期按核心留着的（可能比恢复后的库更松的）文档放行。守法：切换手册（CREDGATE-CUTOVER「顺序」第 4 条，R1、R2 各有一行）要求**恢复 hub 的库时每个 hub 副本都停着、恢复完再起**——重启后的副本没有这份记忆，不信任核心的下限，没时间读就让调用失败。不改代码、不挡切换。
    - 已知（低危）：副本刚起、或者 `credForgetSeen` 之后，在第一趟推送立下限之前，没时间读下限的那次调用失败（503，不算核心不答、调度照走）——这是上面那条的代价，最多一趟推送（约 30 秒）。
    - 低危，后续小 PR 修（不急）：`floorKnown` 只看「见过一个下限」，记下的可能是别的副本立的、比本副本读到过的版本更高的下限——改成下限不高于本副本读到过的最高版本（`floors[half] <= maxSeq`）才算证据。
    - 低危，后续小 PR 修（不急）：`toPush` 在抬版本被拒之后的重推上也减一，会变成负数、少留时间——只对数过的推送减，或者夹到 0。
    - 低危，后续小 PR 修（不急）：老核心模式（`floorReadAt1`）记住之后不再清，核心升级之后 hub 一直按 1 读（会写核心的库，G-a 在这种 hub 上不生效），直到 hub 重启。
  - ~~R1：钟写库失败不重试，之后当成没有记录、重新起钟。~~ #5896 关，见 M1「有时限」。
  - ~~R2：ensure 的 `took` 能清掉另一副本刚记下的、更新正文的拒绝。~~ #5896 关，同上。
  - ~~R3：ack 路径「写入之前被拒的正文」在写入之后才读。~~ #5896 关，见 M1「闸门外」。
  - ~~R4：库里留先写进去的时间，不是最早的。~~ #5896 关，见 M1「有时限」。
  - ~~R5：核心挂住时 `svcDispatch` 每个服务各等 2 秒，一轮可以很长。~~ #5896 关（第二轮改了计法）：只数**等在核心调用本身上**的超时——调用方的 2 秒用完时，这一趟 ensure 正在调核心（`credCoreSlow`：flight 记着在飞的核心调用，`credInCore`），等位置（32 个满了）、等翻译、等别的 flight 都不算（第一版用 `context.DeadlineExceeded`，这些也算，和 L-1 矛盾）；第一次这样的超时而推送器最近一趟也是核心不可达（`credCoreDown`，等的时候落地的也算），或这一轮第二次，就结束这一轮；别的错误照旧只跳过这个服务。**每一轮从下一个服务开始**（远程接法才转：`svcTurn`，内嵌照库里的顺序），提前结束的一轮不会总让排在后面的服务等。一轮最多多等 2 次 2 秒。测试：`TestSvcDispatchHungCoreEndsTick`（三个服务排着、核心挂住：一轮等两次就结束；推送器在等的时候报核心不可达：一次；两轮从不同的服务开始）；BREAK-IT `credgate-leader-misses-refusal`。
  - ~~R6：`EnsureCredRefused` 不重试。~~ #5896 关，见 M1「有时限」。
  - ~~R7：事故期间每次调用都读整张拒绝表。~~ #5896 关，同上。

  **#5896 第二轮核对留下的**（head e268d7674 的独立核对；那个 PR 只改了文档；#5900 都关了，每条的测试 BREAK-IT `credgate-live-pass-past-window` / `credgate-refused-clock-races` / `credgate-core-noanswer-as-refusal` 都跑）：
  - ~~**M1（中危，挡第一次打开）：64 份的上限饿死全队读的键。**~~ #5900 关：先挂全队的、超过上限时一个全队暂挂、其余轮着挂（见上「在用通行证」；`TestCredHoldFleetWideFirst`）。原来 `credHoldPass` 把过了窗口的键按名字排序、取前 64 个、每趟一样，`budget …` 全排在 `policy …` 前面：被拒的预算键超过 64 份时 `policy mode`、池暂停、`p:*` 永远挂不上，在用的通行证照旧按旧文档解析最多约 4 小时。
  - ~~L1（低）：`credKeyRefused` 把任何 400 都算拒收。~~ #5900 关：只认核心的码 `args` / `body`（`TestCredKeyRefusedCoreCodesOnly`：入口的 400 是没答，推送失败、不记拒收）。
  - ~~L2（低）：暂挂期间过期的通行证拿到不可重试的 403。~~ #5900 关：`heldPass` 对只是过期、还在 `PassRenewGrace` 里的通行证按它最后一秒判（`TestHoldPassExpiresDuringHold`）。
  - ~~L3（低）：`Rebind` 和 `BedrockFallback` 不看暂挂。~~ #5900 关：`proxyRebind` / `proxyFallback` 开头和 `heldCall` 里都先看暂挂（`TestHoldProxyCallbacks`）。
  - ~~L4（低）：两个跨副本的竞态。~~ #5900 关：补写之前读核心的戳，核心持有现在的正文就不写回（`TestCredHoldWriteBackSkipsTaken`）；解除带上看到收下的时间，核心留着之后的声明，hub 按键记代数（`TestCredHoldLiftKeepsNewer`、`TestHoldLiftNeverUndoesNewer`）。剩下的只有看到收下到解除落地之间那一次网络往返，见上「在用通行证」。
  - ~~L5（低）：核心对单份文档答的非 400 错误让每一趟完整推送停在那个键。~~ #5900 关：空正文答 400 `args`（`TestPutEmptyBodyIsArgs`），被拒的键照常记下、这一趟接着推别的。核心今天对文档内容没有别的错误；以后新加的也要答 400 `args`。hub 这边没有一条路会推空正文：推的设置来自 `fleet_settings`，`SetFleetSetting` 对空值是删掉这一行，别的写入（cred policy 的默认、`fleet.cred_policy.mode` 的默认、仓库归属、改名搬行）写的都是非空值；生成的文档（`mode`、`m:`、`p:`、`p:*`、预算）都是 `jsonText`，至少是 `{}`。
  - ~~L6（低）：窗口没有下限。~~ #5900 关：暂挂寿命 max(2 × 窗口, 3 × `CredPushEvery`)（`TestCredHoldTTLFloor`）。
  - ~~L7（低）：暂挂这一趟里的翻译不看取消。~~ #5900 关：翻译用这一趟的 context（`credPushDocsCtx`，`TestCredHoldPassCancelled`）——只是翻译，整趟的调用另有每次 5 秒的超时（见上）。
  **#5900 第一次独立核对**（内嵌和中心代理线上不变，M1、L1–L7 都有实现）又找出两条中危，#5900 第二轮**只关了一部分**（第二轮核对的结论，见下）：入口 / WAF 的 400 让整趟停住、所有暂挂停止续上——现在跳过这个键、已有暂挂照续（当时的测试 `TestCredPushIngressKeySkipped`，#5910 换成 `TestCredIngressKeepsAddingHolds`），但引出了下面的 H1（#5910 关）；核心慢时上限以内也会饿死——当时改成按上次续上的时间排、每次调用单独超时、截断出声（`TestCredHoldSlowCoreRotates`），还剩下面的 M-B（#5910 关）。它的低危只改文档：全队暂挂的影响面和阈值、解除不在 64 次里、写回可能提前 fail closed、全队暂挂解除的跨副本翻转、hub 不推空正文、老核心把负 ttl 当普通解除（检查单「同一个版本」的理由）、L7 只是翻译——都写在上面各处。
  - ~~测试缺口~~ #5900 补了：超过 64 份（`TestCredHoldFleetWideFirst`）、入口的 400 与核心的 400（`TestCredKeyRefusedCoreCodesOnly`）、一份文档上确定的错误（`TestPutEmptyBodyIsArgs`）、暂挂期间的 rebind / fallback 和中心代理直接打核心的 resolve（`TestHoldProxyCallbacks`）、暂挂期间过期（`TestHoldPassExpiresDuringHold`）、跨副本的写回和解除（`TestCredHoldWriteBackSkipsTaken`、`TestCredHoldLiftKeepsNewer`、`TestHoldLiftNeverUndoesNewer`）、核心重启后重新挂上（`TestCredHoldAfterCoreRestart`）。
  **#5900 第二轮核对留下的**（内嵌和中心代理线上不变；#5900 只改了文档，#5910 修）：
  - ~~**H1（高危）：一个持续被入口拒的键让全队不再加新暂挂（fail open）。**~~ #5910 关：有入口键的一趟对别的键照样算数（加新暂挂、写回、续），入口键窗口内算未知、过了窗口按被拒（起点是入口开始的时候）挂上（见上「核心不答不算拒收」和「在用通行证」；`TestCredIngressKeepsAddingHolds`）。原来那一趟 `fresh` 为 false，只续已挂的、不写回、不加新的；被入口拒的键自己也永远不算、不挂。
  - ~~**M-A（中危）：暂挂的账只在副本内存里。**~~ #5910 关：要续的按共享的拒收记录定，库里过了窗口的都续，不看 `held`（`TestCredHoldRestartDuringIngress`：清掉副本的账，写回开或关，下一趟都续上）。解除仍只解本副本记得挂过的：重启后别的副本挂、库里已清的暂挂，等核心收下推送或 TTL 到期（挡多不挡少）。
  - ~~**M-B（中危）：核心慢时尾部仍会饿死。**~~ #5910 第一版只关了一部分（按到期先后排、失败的退避排到最后、全队的只在同一时刻时优先），第二版关了（见下「#5910 核对留下的」M-B（续））。
  - ~~L1（低）：入口那趟跳过 `passSaw`。~~ #5910 关：照跑，入口键当未知（`TestCredIngressKeepsAddingHolds` 最后一段）。
  - ~~L2（低）：没有核心码的 401 / 403 / 413 算入口答，和旧句矛盾。~~ #5900 改了句子；#5910 定下来这样留着，理由见上「核心不答不算拒收」。
  - ~~低：闸门开着时，一个入口拒的、不相干的键让管理写入（`credPushPaths` 同步推的那一趟）报错；每一趟每个入口键一行日志，键多时日志多。~~ #5917 关：同步推那一趟以 `credIngress` 结束时，入口答的键和核心拒的键一样过 `credRefusedTouched`（`pushForWrite` → `credWithIngress`，`api/cred_push_ingresslog.go`）——只有这次写入改动了的那份（写入前后翻译出来的正文不同）才撤销、答 503，不相干的只记一行；入口键的日志按键限流（`credIngressLogDue`）：出现时一行、过窗口时一行 WARNING，之后同一个键最多 `credIngressLogEvery`（10 分钟）一行，不再每趟每键一行；键不再被入口挡、又回来，立刻再说一次。告警、`/healthz`、暂挂的钟照旧（只动日志）。闸门外的 ack 写入（`credAckPaths`）这时仍答 202 加 `credgate_warning`——它不撤销，说的是「还没到核心」，没改。测试：`TestCredPushGateUnrelatedIngress`（不相干的写入 200 且留着；写的正是入口挡的那份时 503、撤销）、`TestCredIngressLogPerKey`（窗口内 5 趟 1 行、过窗口 5 趟 1 行 WARNING、键走了又回来再 1 行）、`TestCredIngressLogDue`；BREAK-IT `credgate-gate-unrelated-ingress`。
  **#5910 核对留下的**（线上不变；H1、M-A、L1、L2 确认关了）：
  - ~~**M-B（中危，续）：退避的键没拿出队列。**~~ #5910 第二版关：退避中的键这一趟不声明；被整趟截止时间截断的调用也算一次失败、进退避；声明并发、最多 8 个在飞（见上「在用通行证」；`TestCredHoldTimeoutsBackOff` 的两个子测试：6 个、16 个挂住的键，正常的每趟都在 TTL 内续上，恢复后挂住的在自己的 TTL 内续上）。原来退避只把失败的键排到后面，12–18 个之前挂过、一直挂住的键能占满每趟的头部，后面正常的暂挂过了 TTL 失效（fail open）；被截断的调用不退避。
  - ~~入口的钟没有读序保护。~~ #5910 第二版关：`sawIngress` 带这一趟的读时间，比已记的早就什么都不改（`TestCredIngressClockReadOrder`）；重启从头数，写在上面。
  - ~~测试缺口：入口那趟的写回。~~ `TestCredIngressPassWritesBack`。
  - 中（取舍，不改行为）：入口键过了窗口一律挂上，WAF 误伤一份全队文档的放宽，默认 5 分钟后全队 503——写成上面「入口答的单个键不挡整趟」末尾的运维风险，依赖 #5909 的入口告警。

  测试缺口（第六轮列的）：两副本 A-B-A 和预算版、推送器都在跑——`TestCredEnsureABAPushersRunning`（每一步另一副本的 ensure、签发、预检都按刚写的判）；被拒键下的租约和预检——`TestCredRefusedSharedFailsClosed`；拒绝窗口的到期——`TestCredRefusalWindowExpires`；服务自己的文档在非领头副本上被拒——`TestSvcDispatchLearnsOtherReplicaRefusal`；按 key 的 stamps 对老核心和超过 512 个键——`TestCredEnsureStampsOldCoreAndMany`；核心空着重启——`TestCredPushCoreLost`；拒绝下任务执行机的签发——`TestRunnerTurnReturnedWhenCoreRefuses`；另一副本写入后 2 秒内的闸门写入——`TestCredGateBeforeFromDB`。第二轮列的：重启和两副本共用钟——`TestCredRefusedClockSurvivesRestart` / `TestCredRefusedClockSharedByReplicas`；在跑的通行证过了窗口——`TestCredLivePassHeldPastWindow`（#5896 起：暂挂、恢复后同一张通行证接着用、不声明就到期）；没有凭据的 ack POST、并发的 ack 写入——`TestCredGateUnauthTranslatesNothing` / `TestCredAckWritesOnePass`；各条 ack 路径上的 202——`TestCredAckPaths202`；真实轮询节奏下的 L9——`TestRunnerTurnReturnedWhenCoreRefuses`；慢的 ensure 下的调度——`TestCredEnsureSlowIsNotDown`（分类）、`TestSvcDispatchHungCoreEndsTick`（#5896：三个服务的调度、核心挂住）。#5894 合并后列的：Postgres 上的重启、两副本和并发启动——api 测试在 tokenledger-pg 上都跑，`TestCredRemoteInitConcurrent`；钟写失败——`TestCredRefusedClockWriteFailed`；`took` 的竞态——`TestCredTookKeepsNewerRefusal`；推送器和 ack 写入赛跑——`TestCredAckRacesPusher`；登录了的非管理员——`TestCredGateNonAdminTranslatesNothing`。#5896 第二轮列的：暂挂端到端——`TestCredLivePassHeldPastWindow`；所有副本的钟都写失败再恢复——`TestCredHoldMarkRecovered`；429 / 500 不算拒收、失败的一趟之后不挂——`TestCredHoldOnlyAfterGoodPass`。仍缺：还在路上的旧推送 / 删除的竞态（L1）、很多机器时的 `ensureEndpointMoved`、A-B-A 下的租约走完整处理函数（这套测试环境的核心没有保险箱，租约只测到它的 ensure）。

  测试：`TestCredPushWakes`（组织预算、机器加入、请求以外的写入 3 秒内到核心，回答不等核心）、`TestCredPushCoreDown`（核心停掉时写入 200 且留着、`/healthz` 报 behind 和失败次数、核心回来自己补齐）、`TestCredEnsureBeforeUse`（没推过也能签发，签发前 `m:` / `p:` 已到核心；核心停掉时签发 503、写入不撤）、`TestCredPushTwoReplicas`（两个各有连接的 Server 对一个真核心：A 收紧并推，B 之前读的旧内容晚到被拒，B 随后对账核心里还是收紧后的、A 新加的键不被删；同库同版本；两边并发推结束在库的状态）、`TestCredPushPayNotify`、`TestCredPushEmbeddedNothing`。BREAK-IT `credgate-push-lag`、`credgate-push-replicas`。
  - 内嵌接法：唤醒只是一次内存里的非阻塞发送，没人收；`identGen`（身份缓存的代数）只在 master 原来动它的地方动——文档的计数和它分开了（`credDocsChanged` 不碰 `identGen`），`AdoptPrincipal` / `EnrollKind` 不再多动它。
- ~~**【P1 验收】生成的 `Remote.InspectPass` 不带声明**~~ 关。#5880 在 hub 的处理函数里绕开了（手写 `Remote.Call` 带上声明），方法本身还是空声明：以后谁在远程接法下直接调 `s.cred().InspectPass`，又会一律得到 unverified。改成接口本身带声明：`Core.InspectPass(cl Claims, req, endpointID, now)`，生成的 `Remote.InspectPass` 把 `cl` 发给核心，核心服务端照规矩把验过的声明填进这个参数；内嵌不读 `cl`。hub 的 `/inspect` 只在 `s.CredRemote != nil` 的分支里算声明（`nodeIdentity`），用 `Remote.Call` 拿到错误：核心不可达答 503 `credgate_unavailable`，不再是 403 unverified；内嵌分支和 #5880 一样不调 `nodeIdentity`（第一轮把它挪到了两种接法共用的路径上，审查指出后挪回）。测试：`TestRemoteRenewInspect`、`TestRemoteInspectCoreDown`、两种接法共用的套件（`cl` 原样传给两边）；BREAK-IT `credgate-remote-renew` 的演练加了这条锚点。
- ~~**【P1 验收】远程接法下服务运行的通行证签不出来时，运行挂到截止**~~ 关。`svc_runner.go` 在核心拒签（服务被吊销、没有能用的来源、超了额度）或签出空串时只把拒绝转给执行器就返回；执行器读到 4xx 以为入口已经结束了这次运行（`fleet-svc-runner.py` 的 `fetch`），不再交结果，运行一直是 running，直到截止才超时。现在远程接法下分两种（#5881 审查后改）：**核心明确拒签**就在那里结束这次尝试（`svcRemoteMintFailed` → `SvcRunFinishDetail`）：服务额度、租户上限按原码，别的按自己的码 `credential_refused`（不是 `infra_error`，不重试——同样的文档会再拒一次）；**核心不可达**（选引擎时绑定问不到核心，或签发时不答）不算运行失败：这次尝试原样放回队列（`svcCoreUnavailable` → `store.ReturnSvcRun`，尝试列表里记 `credgate_unavailable`，不算重试也不算换引擎，单引擎的运行也一样），调度器再起下一次；推送循环报核心不在时调度器不起新的，运行留在 queued。尝试号照样前进（Job 和它的钥匙按尝试号，1–9），到第 9 次或离截止不到一分钟时才按 `infra_error` 照原规矩结束。测试：`TestRemoteSvcPassMintFails`（拒签 → `credential_refused`；不可达 → 旧式和单引擎各连续三次放回、不起 fallback，核心不在时不再起）；BREAK-IT `credgate-remote-svc-mint`。内嵌接法不走这条路（`svcSpent` 在没有放回过的运行上就是尝试号本身）。
- ~~**【P1 验收】核心不可达时预检答空结论、存来源答 400**~~ 关。`/v1/fleet/session-cred/target` 在核心不可达时答 200 加空的 `verdict`（生成的 `Remote.Preflight` 出错时返回零值）；唯一的使用方（`.fleet-account.py`）对不是 ok / refuse 的结论按拒绝处理，所以没有放行，但入口违反了自己「ok 或 refuse」的约定，原因也是空的。现在远程接法下空结论答 503 `credgate_unavailable`，和签发、续期一样。`PUT /v1/fleet/credentials` 在核心不可达时答 400，现在 503（`ErrUnavailable` 只在远程接法下出现，内嵌不变）。测试：`TestCredgateE2E` 核心停掉的那一段（两条都先红后绿）；BREAK-IT `credgate-down` 的行和演练。
- ~~**【P1 验收第二轮】远程接法下没有谁读池子额度**~~ P2b 关（中危 2）：核心自己读、读数进核心的库，hub 从 `quota_read` 事件归档，额度页、`pool.skip_pct`、`pool_relogin` 照旧，写法和测试见 §5.6 末尾；BREAK-IT `credgate-remote-quota-unread`。第一次打开时核心设 `CCQUOTA_CREDGATE_QUOTA=direct`、hub 设 `CCQUOTA_FLEET_HUB_QUOTA=core`（检查单第 2、7 步）。
- ~~**【P1 验收】误导的启动日志**~~ 关。核心启动时说的是 hub 的话「nodes lease at /v1/node/credentials」；远程 hub 说「credential vault off」「session passes are off」，其实这两样都在核心上照常工作。现在核心说「the sources are held and refreshed here; nodes lease them through the hub」；设了 `CCQUOTA_FLEET_CREDGATE_URL` 的 hub 说保险箱、通行证是核心的、hub 不拿这两把 key。没设时逐字不变。测试：`TestStartLinesSayTheTruth`。

- ~~**【阻断】远程接法下 hub 签不出任务执行器和服务运行的通行证**~~ ⑤a 关：远程接法下这两种通行证走核心的 `MintPass`——核心写行（服务运行的行带服务、租户、运行）、用核心的时钟、寿命不超过 `PassTTL`（截止已过的只给 1 秒）；回读和吊销用已有的 `PassEndpoint` / `RevokePass`，没有「登记一行原始通行证」的方法。核心没给出通行证就明说（`ErrRemoteHubPass`），不交空串。内嵌接法原样（§7 ⑤a）。测试：`TestRemoteHubPass`、`TestRemoteHubPassRefused`、coretest 的 `hubpass.*` 两种接法各一遍；BREAK-IT `credgate-remote-hub-pass`。
- ~~**全范围的 key 什么都能做**~~ ⑤a 定：**D、E、F（`EvalBudgets` 的计量对象、`Bind` / `AffinityBind` 的会话与端点、推送文档的正文）由 hub 说了算，hub 是这些事实的来源**——全范围的调用方就是 hub，核心照它说的记，不再按主体复查。护栏是全范围只该有一个：库里启用的全范围调用方多于一个时 `credgate serve` 启动打 WARNING（`TestCredgateSecondFullRange`）；已有一个时 `caller add --full-range` 别的 id 要加 `--another-full-range`（同一测试）。代理不再要全范围（下一条）。
- ~~**窄调用方读不了自己的预算**~~ ⑤a 关：`EvalBudgets` 上了短名单（要 `budget:read`），手写的 `ownBudgetDocs` 只放行自己——每份文档的主体是 `svc:<自己>` 或记录上的 `svc:<自己>/<租户>`，每条规则只数自己服务的账（`svc` 账本、`id` 是自己、租户为空或在记录上）；空主体、`c:<自己>`、别人、别人的前缀、`/*`、混着读一律整次 403 `not_own`；时钟用核心的。测试：`TestNarrowEvalBudgets`；BREAK-IT `credgate-narrow-reads-other`。
- ~~**中心代理的四条回调只验 bearer**~~ ⑤a 关：代理成了窄调用方（`proxy` 范围、没有主体），四条回调过和 `/v1/gw/` 一样的四道关，代理用自己的钥匙签（§5.4）；凭 key 加一张通行证能到的逐条写在 §5.4。测试：`TestProxyCallbackGates`、`TestProxyKeyAndOnePass`、`TestProxySignerInterop`、`TestCoreSignerSigns`；BREAK-IT `credgate-proxy-key-leaked`。
- ~~**重放缓存只在进程内存**~~ ⑤b 关：重放缓存落进核心自己的库，新表 `credgate_seen`（`(ns, k)` 主键，`ns = jti:<调用方>`），`(调用方, jti)` 唯一插入；一条声明活多久，行就留多久（`exp + 偏差` 与 `now + 2×MaxClaimsTTL` 取大）。每个调用方各有份额（`--replay-max` / `CCQUOTA_CREDGATE_REPLAY_MAX`，默认 10 万），塞满只拒它自己（429 `claims_replay_full`）。份额在进程内存里计数（独立审查）：第一次用到时、和每次清理之后（每分钟）从库里数一次——所有副本的行都在里面，别的副本插的、清的都对得上；两次之间每次花费先在锁里占一格、插入没花掉就退回。每个请求只有一句单键插入，塞满的调用方不再让每个请求扫一遍它的行；两次清理之间多个副本各加各的插入，份额最多超到「副本数 × 上限」。库读不了就拒（503 `replay_unavailable`），不退回内存；过期的行只由 `credgate serve` 每分钟清。迁移是一句 `CREATE TABLE IF NOT EXISTS` 加一句它的 `until` 索引，不碰别的表，可重复跑。测试：`TestReplayAcrossRestart`、`TestReplayAcrossReplicas`（两个各有连接的库句柄）、`TestReplayConcurrent`（同一个 jti 同时花 16 次只成功一次）、`TestReplayShareFull`（写明的状态码和码；份额塞满后库只数过一次）、`TestReplayShareRestart`、`TestReplayShareReplicaPrune`、`TestReplayTableDown`、`TestCredgateSeenMigration`（sqlite 和 Postgres 两条腿）、`TestCredgateSeenSpend`、`TestCredgateSeenConcurrentSpend`；BREAK-IT `credgate-replay-restart`。
- ~~**`Caller.Budgets` 和 `Caller.Fallback` 没有被读**~~ ⑤a 关：`Caller.Budgets` 是服务自己的上限，和推来的文档同时生效、取更严（`TestCallerOwnCeiling`）；`pass:self` 的调用方没有自有上限、也没写 `--no-budget` 时 `key mint` 拒绝（`TestCredgateKeyNeedsBudget`）。`Caller.Fallback` 删了，`caller add --fallback` 拒绝（库里的列留着、只写空串，不迁移）。
- ~~**错误原文过线**~~ ⑤b 关：过线的只有固定的码、固定的文字和一个 ref，原文只进核心自己的日志、在同一个 ref 那一行。核心拿外面文字的三个地方各包一层：存储（`scrubbedStore`，每个方法由测试生成，`scrubstore_gen.go`）、上游的令牌端点（`scrubbedRefresher`：拒绝只留状态码和 code，正文换成 ref）、锁的原因（`lockWord`：对所有调用方都是固定的词 + ref，全范围的 hub 也一样）。所以核心拼出来的回答（包括 `pass.go` 的 `hub error: …`）里只可能有固定的词。`EncodeError`、`coreRefuse`、fallback 和 usage 的出错分支一律 500 `internal` + ref。coretest 比的是调用方读到的词（`PublicWord`），ref 归一。测试：`TestErrorTextStaysOnCore`（存储、上游、KMS 各带记号失败，扫所有回答体、hub 一侧的日志和 hub 读到的错误，都没有记号，核心日志里有）、`TestScrubbedStoreGenerated`、`TestLockedReasonNarrow`；BREAK-IT `credgate-error-text-wire`。
- ~~**用量回调收过期、吊销的通行证，数量和账号取自请求体**~~ ⑤b 关：过期只在 `UsageGrace`（90 分钟，理由写在 `credgate/server/usage.go`：一次请求最长能跑多久）之内收，超过 403 `usage_pass_expired`；通行证、人或机器被吊销超过 `UsageGrace`（从最早的那次吊销起，核心的时钟）403 `usage_pass_revoked`（过期的通行证也读吊销）。「最早」是核心自己的读法 `EarliestRevocationFor`（机器、人、人在这台机器上三行里最早的；内嵌的 `RevokedFor` 答最新的，照旧不动），再晚吊销一次不会重开宽限。库里没写时间的吊销（服务的常驻通行证：调用方被停用、租户被拿掉、key 没了）：key 吊销或到期的用 key 自己的 `revoked_at` / `expires_at`；别的从核心第一次看到它被吊销算起——这个时刻记在 `credgate_seen`（`pass:<id>` 下 `revoked-grace` 留到第一次看到 + `UsageGrace`，`revoked-seen` 留到这张通行证按过期规则也收不了为止），重启、换副本读到的是同一个时刻，清理掉 `revoked-grace` 也开不了第二次宽限；不放内存，是因为内存每次重启、每个副本都会重开一次宽限（核对改正）——宽限之内的照收、照计预算（独立审查改正：原来吊销即拒，会话中途吊销自己的通行证就不计量）；账号必须是会话现在绑的，或这张通行证在这个 provider 下解析 / 换绑时拿到过的（记在 `credgate_seen`，`ns = pass:<id>`，标记带 provider），否则 403 `usage_account_not_bound`；`source=bedrock` 只收这张通行证批过兜底的那个账号，否则 403 `usage_not_fallback`；每个数 ≤ 200 万、每个词 ≤ 256 字节，否则 400 `usage_out_of_range`。测试：`TestUsageAccountBound`（含换 provider）、`TestUsageOldPassFillsBudget`（旧通行证填满那个人的预算；吊销超过宽限才拒）、`TestUsageRevokedMidRequest`（请求中途吊销：上报照收、预算照计、Bedrock 的也照收）、`TestUsageRevokedEarliest`（先吊销机器、后吊销人：按先的那次算）、`TestUsageRevokedUnstamped`（服务 key 吊销按 key 的时间；调用方停用从第一次看到起，清理后不重开）、`TestUsageBedrockWithoutFallback`（用 `source=bedrock` 填满月上限）、`TestUsageFieldCaps`；BREAK-IT `credgate-usage-callback-abuse`。标记的键是种类加每个词 query-escape 后用 `:` 拼起来（最早用 NUL 拼，Postgres 的 TEXT 不收：Postgres 核心上一个标记都没写进去，要读标记的用量回调答 500）；`credgate_seen` 在两种库上都拒写带 NUL 的键，旧拼法的标记在 SQLite 上过期前照读（`compat-1v`）。测试：`TestUsageMarkKeys`、`TestUsageLegacyMarks`、`TestCredgateSeenNUL`、`TestCredgateUsageMarksStored`（真核心，tokenledger-pg 腿在 Postgres 上跑）；BREAK-IT `credgate-usage-mark-unstored`。
- ~~**认证之前的开销**~~ ⑤b 关：`/v1/gw/` 和四条回调的顺序是 key → 读体 → 声明；没 key、坏 key、不认识的 key、吊销的 key、范围不对，一个字节都不读。核心在内存里留着库里每一把 key 的摘要（启动时读，之后每 10 秒读一次；来了不认识的摘要时最多每秒再读一次）。库里有的 key 不碰限速，直接给 `KeyAuth`（照旧每 `CallerKeyTTL` 读一次它的行）——重启后的第一个请求、和洪水同一个地址的也一样；真 key 的前缀配编的密钥不查库，按那个前缀限速；前缀谁都没有的 key 查一次行、按来源地址限速（令牌桶 20/秒、一次最多 200；超了 429 `key_rate_limited`，不查库），所以刚在别的进程里签出的 key 照样能进。来源表满了淘汰最久没用的（一个链表，O(1)，不扫表），不拒新来源；IPv6 的来源按 /64 算（一台机器手里就是一整个 /64，换地址不换份额）。所有来源之上还有一个全局桶（10 个来源的份额：默认 200/秒、一次最多 2000）：超了以后任何来源、前缀谁都没有的 key 都 429，库里有的 key 和真前缀不碰它。摘要一次都还没读到（启动起库就读不了）时，每个格式对的 key 都按来源和全局桶算，和读到以后不认识的 key 一样。只有库里真有这一行的 key（有效、吊销、到期、调用方停用）才进摘要集合；前缀用 `KeyAuth` 自己的 `splitKey` 读（`credgate.KeyPrefix`），格式不对的 key（比如密钥太短）不算前缀、不查库、不占份额（核对改正：原来 `key_malformed` 也进集合，`fgk_<8>_<随便>` 就能往集合里塞前缀）。（独立审查改正：原来真 key 要在本进程里成功过一次才豁免；核心听本机、前面放本机 TLS 代理时所有请求同一个来源，乱 key 洪水能让 hub 和代理在核心重启后一直进不来；来源表满了还拒新来源。）测试：`TestKeyBeforeBody`、`TestUnknownKeyFlood`、`TestRealKeyThroughFlood`（同一来源洪水中：重启后的真 key、洪水中新签的 key 都过）、`TestSourceTableFull`、`TestKeyLimiterBounded`（含最近用过的排到前面）、`TestMadeUpKeyNotKnown`、`TestKeyLimiterIPv6AndGlobal`、`TestKeyLimitBeforeLoad`；BREAK-IT `credgate-unknown-key-flood`。
- **其它**（⑤b 全关）：
  - ~~`--behind-tls` 只是操作者的一句声明~~：监听本机地址或 unix socket（新：`--addr unix:/path`）时不用别的；别的地址要么自己做 TLS，要么 `--behind-tls` 加 `--trusted-proxy <CIDR,…>`，每个请求都得来自其中之一、且它的头（`--proxy-header`，默认 `X-Forwarded-Proto`）恰好一个值 `https`，否则 403 `tls_not_forwarded`（`/healthz` 除外）；只说 `--behind-tls` 不给代理，启动拒绝。前置代理必须**覆盖**（不是透传）这个头和 `X-Forwarded-For`：核心只信它的最后一跳。拒绝写进日志时路径用 `%q`，请求里来的字符串和错误原文都过 `oneLine`（控制字符转义），伪造不出日志行（独立审查，`TestLogOneLine`）。测试：`TestCredgateListenPlan`、`TestTLSForwarded`。
  - ~~`/version` 不带认证，暴露核心的 audience~~：只有带着核心认得的 key 的请求才拿到 id（和 `caps`：这个核心认得的新字段，如 `lease_providers`），别的只有版本号。测试：`TestVersionNeedsKey`。
  - ~~`caller add` 对已存在的 id 会悄悄重新启用并换公钥~~：⑤a 起已存在的 id 不加 `--replace` 就拒绝；⑤b 加 `caller rotate ID --public-key`、`caller enable|disable ID`、`caller set ID --<一个字段>`，各只改自己那个字段，打印改前 → 改后。测试：`TestCredgateCallerOneField`、`TestCredgateCallerReAdd`。
  - ~~remote 来源的 URL 是盲 SSRF~~：核心借来源用的 HTTP 客户端不读环境里的代理，在拨号那一刻（DNS 解析和跳转之后、真正连的地址上）拒绝私网、回环、链路本地（含云的元数据地址）、CGNAT、未指定和组播地址，除非操作者用 `--remote-allow <CIDR,…>` 放行。测试：`TestDialGuard`（包括一个解析到回环的名字）。
- ~~**【P2a 搬运工具】第三次独立核对留下的**~~（#5904 head ec06a7da5；线上不变；#5904 只改了文档）——修法写在 #5914，但 #5914 合进的是 `credgate-migrate` 分支、在 #5904 把那个分支合进 master 之后，**没有到 master**；本条随把 #5914 原样移到 master 的那个 PR 一起关（`store/credmove.go`、`cmd/ccquota/credgate_migrate.go`、`credgate_reseal.go`）：
  - ~~**N1（中危）：Postgres 上的会话检查看不见另一个角色的 hub。**~~ 原来用 `backend_type = 'client backend'` 过滤；跑搬运的角色不是超级用户、没有 `pg_read_all_stats`、又和 hub 的角色不同时，hub 那些会话的 `backend_type`、`state`、`query` 都读不到（NULL、`<insufficient privilege>`；pid、`usename`、`application_name` 谁都看得见），被 `backend_type` 的条件滤掉。现在 `COALESCE(backend_type, 'client backend')`，读不到详情的会话（`query` 是 `<insufficient privilege>`）单独列出（`MoveSessions.Hidden`：pid、角色、application_name 各一行）、算「不确定」、拒绝；提示用 hub 自己的角色或带 `pg_read_all_stats` 的角色跑。`usename` 是 NULL 的是服务器自己的进程（autovacuum、后台 worker、walsender，托管 PG 上常有），从来不是 hub，不算——否则 `--back` 时不时被拒、只好用放过全部会话检查的 `--hub-sessions-ok`。测试：`TestMoveOtherSessionsAnotherRole`（Postgres 上两个新角色：没有权限时按 hub 连接自己的 `pg_backend_pid()` 断言它列在 Hidden、角色名和 application_name 都在、不被滤掉——测试自己的管理连接也是别的角色，只断言「Hidden 至少一条」看不出 hub 被滤掉；`GRANT pg_read_all_stats` 之后同一个 pid 完整列出来）。钥匙比较（N4）也不只看秒级的 `created_at`，还比包好的钥匙本身（`TestCredMoveDataKeySameSecond`）。
  - ~~**N2：入口的 5xx 当成了「已停」。**~~ 现在只有 404 / 421 算没有 hub，5xx 和别的状态、没答上都算「不确定」（hub 启动中、过载也答 5xx）。修在 `credgate_migrate.go` 的 `hubProbe`（`reseal-hub` 用同一个）；测试：`TestCredgateMigrateBackGuards`（200 拒绝、404 / 421 算停、5xx 和没答上不加 `--hub-probe-unsure-ok` 拒绝）。
  - ~~**N3：`--hub-unsure-ok` 同时放过两项检查。**~~ 拆成 `--hub-probe-unsure-ok`（探测）和 `--hub-sessions-ok`（Postgres 上的会话），各放各的（`reseal-hub` 只有探测，参数仍叫 `--hub-unsure-ok`）。测试：`TestCredgateMigrateBackGuards`（`--hub-sessions-ok` 放不过探测、两个参数离开 `--back` 都拒绝）。
  - ~~**N4：目标还没有来源时，它的数据钥匙行被无条件替换。**~~ 现在钥匙不同（或源没有这一行）就拒绝、说清楚核心要先配成 hub 的同一把保险箱 key，加 `--replace-core-key` 才替换（不借 `--force`：那是给 prune 的）；替换之后的提示也写明这个前提。修在 `store/credmove.go` 的钥匙比较；测试：`TestCredgateMigrateReplaceCoreKey`（不加拒绝、一行不写，加了才换）、`TestCredMoveDataKeySameSecond`。
  - ~~**N8**~~：文档和 `--yes` 的用法说明都改成「核心库里已经有来源」，不再说「在用的核心」（`credgateMigrateUsage`；`ccquota credgate migrate -h` 看得到）。
- ~~**【P1 验收第二轮】远程接法下管理员导入和个人订阅登录不通、`put` 不探测令牌**~~ P2b 关（中危 1）：§2.16 落成核心的四个方法（`credgate/login.go`）。`LoginStart(kind, principal, provider, account, again)` 由核心生成 verifier 和 state 并封存（`own` 封给本人、`pool` 封给管理员，两种用途互相打不开），返回授权页和要贴回的东西。`LoginFinish(kind, principal, flow, paste)` 打开、核对过期和 state、在库里花掉一次性 state、从核心自己的网络换令牌（`CCQUOTA_FLEET_CLAUDE_TOKEN_URL` / `_CODEX_TOKEN_URL`，和 hub 原来一样）、存下（`pool` 走 `ImportBrowser` 的同名 / 同凭据规则，`own` 走 `Put`）。`ImportToken`：粘贴的 setup-token 由核心探测消息端点（`CCQUOTA_CREDGATE_CLAUDE_PROBE_URL`，默认 Anthropic 的），Codex 的 refresh token 由核心刷新一次，坏的当场拒绝、不保存。`PutChecked` 是先问上游的 `Put`（setup-token 探测；refresh token 刷新后存轮换后的那份；Bedrock、GitHub、DeepSeek 没有可探测的，照旧存）。hub 判谁能登录、名字是否已用，管文案、审计、广播；verifier、换来的令牌、粘贴的令牌都不经 hub。过线的只是固定的码：`login_expired` 410、`login_used` 410、`login_paste` 422、`login_refused` 422（只带上游的 OAuth 错误词）、`login_upstream` 502、`token_invalid` 422（`put` 上 400）、`token_unchecked` 502（并说没保存）、`login_unsupported` 501；hub 按码配原来的中文。核心不认这些路线（版本不同，404）或没配交换 / 探测时答 501「远程接法不支持」，不说「稍后重试」。内嵌 hub 不走这些方法：`CredRemote == nil` 时各处理函数照旧，`/v1/fleet/credentials put` 照旧不探测。测试：coretest 两种接法逐行一致（`login.*`、`token.*`、`put-checked.*`、`fail.off.logins`）、`TestCredgateRemoteAdminToken`、`TestCredgateRemoteAdminWebLogin`、`TestCredgateRemoteMeLogin`、`TestCredgateRemotePutChecked`、`TestCredgateRemoteLoginOldCore`；BREAK-IT `credgate-remote-login-retry`。已知差别：远程接法下个人订阅重新登录的审计行不写「again」；换令牌时上游答 5xx 一律 502（内嵌个人那条路答 422）。
  - **核对第一轮（#5908）**：
    - `PutChecked` 的续期不再在锁外：refresh token 走 `credvault.PutRefreshed`，和租约的续期拿同一套锁（令牌的身份锁、这一行的锁，多副本时还有 `CrossLock`）。这个主体已经存着的令牌（不论哪个名字下）不再续，照 `Put` 存；一份已存来源当初就是从它开始、之后已经轮换走了的（租约在 put 等锁时刚好续过），算已用掉，不续也不存。续期有自己的钟，不跟 hub 的取消（上游可能已经轮换），轮换后的令牌存失败重试 3 次；仍存不进去答 503 `token_unsaved`「要重新登录」，不说「没查成」。
    - **Claude 和 Codex 的 refresh token 在远程接法下一存进去就轮换**：本机原来那份当场作废。`fleet-creds-import.sh --codex` 在第一次 put **之前**提醒先停本机的续期（终端上要回 y），put 之后再说一次（原来只在之后说）。
    - 核心存储失败答 503 `store_failed`（hub 原来按 400 答）；`Put` 会拒的秘密答 400 `secret_bad`，带 `Validate` 自己的固定文案；hub 把核心没回答（`Unavailable`）答成统一的 503 `credgate_unavailable`，不再当成带文案的拒绝。
    - setup-token 探测只把 401 判成坏令牌；403（地区、组织策略、WAF，分不清是哪种）答「无法验证」502，不说 `token_invalid`。
    - 超时：hub 对这几条长路由等 30 秒（`credgate.Remote` 的 `LongTimeout`）。核心这边换令牌、探测、续期各 20 秒；put 拿的四把锁（进程内的身份锁和行锁、两把跨副本锁）**一共**只等 3 秒（第二轮起进程内的锁也有上限，原来会无限等租约），存的重试间隔约 0.75 秒，合计不超过 27 秒，核心做完了的事不会被 hub 判成超时。只有网络本身慢过这几秒时，hub 才可能答失败而核心其实存下了：重贴同一个令牌会答已存（duplicate）；网页登录再收尾答 410（state 已用掉），这时重新开始登录就行。
    - 测试：`TestPutRefreshedStoresRotated`、`TestPutRefreshedStoreFails`（存失败重试成功、一直失败答 `ErrRotatedUnsaved`、hub 中途取消也存下轮换后的令牌）、`TestPutRefreshedBesideLease`（并发续期只续一次，put 不把用过的令牌盖在新令牌上）、`TestPutCheckedStoreAnswers`、`TestClaudeSetupProbeStatuses`、`TestCredgateRemoteLoginCoreDown`。
  - **核对第二轮（#5908）**：
    - **打不开的行不再烧掉粘贴的令牌**：`putLocked` 找身份时遇到这个主体下一行打不开（旧钥匙封的）就报错，续期前的预扫描（`holdsRefreshToken`）原来跳过这种行——于是先续期用掉了粘贴的令牌，再存三次都失败，答 `token_unsaved`。现在预扫描和 `putLocked` 同一规则：打不开就在续期**之前**失败，令牌没动过，答 503 `store_failed`。
    - **已经用过的令牌答 409 `token_spent`**，不再 200 却什么都没存：一行已存来源当初从它开始、之后轮换走了（租约续过，或者之前一次 put 存过它的下一个），这个令牌在上游已经作废，不续也不存，hub 答 409「已被轮换，什么都没存；存当前的令牌或重新登录」。为了认得出「之前一次 put 存过」，put 存下的轮换后令牌沿用粘贴令牌的身份（`MeterID`），和租约续期保留行的身份一样；原来记成轮换后令牌自己的身份，同一个令牌再贴一次会被当成新令牌再续一次。
    - 续期前的一切失败——四把锁 3 秒内没拿到、读库失败、有打不开的行——都包成 `ErrPutNotStarted`，答 503 `store_failed`「令牌没用过，什么都没变，重试」，不再答 502「无法验证」。
    - **已知、不改：跨主体复用**。同一个 refresh token 既贴进池子、又贴进某人的个人订阅（两个主体）时，金库认不出来：身份和锁都按主体分，预扫描只看本主体的行。后贴的那次会再续一次，上游把它当成复用，整条令牌链可能被吊销，先存的那行下次续期就失败（起 `pool_relogin` / 个人订阅失效提示）。一个订阅的令牌只该归一个主体；要换归属，先从原主体删掉再贴。内嵌接法今天同样认不出：两行各自的租约第一次续期就会撞上；远程的 checked put 只是把这一撞提前到贴的时候。
    - **已知、不改：Codex 的 `ImportToken` 在金库锁外续期**。管理员页面导入 Codex refresh token 时，核心在拿锁之前就续了一次来验证（和内嵌接法的 `validateAdminToken` 一样）：这个账号名下已有同一个令牌、且正有租约在续时，可能两次续期撞在一起。导入是给一个新账号用的（已有同名账号且没勾「再导一次」会被拒），真撞上的结果是这一行要重新登录，不会存错令牌。要收紧就让它也走 `PutRefreshed`，留到之后。
    - **已知、不改：粘贴中间某一代 refresh token**（#5908 核对第二轮的低危）。checked put 认得出两代：这一行**现在**存的令牌（当成已存，不续），和这一行**最初**那个令牌（身份 `MeterID` 就是它，算已用掉，答 409 `token_spent`）。中间的各代（续期轮换出来、之后又被下一次续期换掉的）既不是现在的、身份也对不上，会被当成新令牌续一次——上游看到的是复用，可能把整条令牌链吊销，这一行下次续期就失败、要重新登录。眼下拿不到中间代：租约和通行证只发 access token，续期换出的 refresh token 只封进这一行，不经任何路由出去，hub 在远程接法下也看不到。要是以后有路把它交出去（比如导出、迁移），就得先在行里记下各代的指纹，再让 checked put 拒掉。
    - 测试：`TestPutRefreshedUnopenableRowSpendsNothing`（旧钥匙封的行在时，粘贴的令牌不被续期）、`TestPutRefreshedLockBudget`、`TestPutRefreshedStoresRotated`（同一个令牌再贴，同名或换名，都答 `ErrTokenSpent`，只续过一次）、`TestPutRefreshedBesideLease`（答 `ErrTokenSpent`）、`TestPutCheckedStoreAnswers`（409 / 503）、coretest `put-checked.spent`（两种接法一样的 409）、`TestCredgateRemotePutChecked`（hub 答 409）。
- **预算读失败时 resolve 放行**（`credgate/pushed.go` 的 `BudgetVerdict`）——**已定（⑤b）：保持**。这是今天生产上的行为：内嵌的 `credHub.BudgetVerdict`（`api/cred_core.go`）同样只在读成功且超额时拒绝，读失败放行；远程那边一样，另记一行核心日志。理由：预算账本读不出来是核心库的故障，此时 resolve 拒绝会让所有会话一起停，而超额的代价是一段时间内的多用、事后可见。Bedrock 兜底那条路相反，读失败就拒（`failClosedBudget`，和 hub 原来一样）：那是池子外的真钱。两种接法必须一致：要改成读失败拒绝，内嵌和远程在同一个 PR 里一起改，coretest 两边各跑一遍。测试：`TestBudgetReadFailureAtCallSites`（各个调用点读失败时的行为）、coretest 的 `fail.budget.*`（两种接法的预算判定一致）。

---

## 6. 会被取代的特殊实现

### 6.1 hub 间借令牌（#5846，`CCQUOTA_FLEET_CRED_UPSTREAM_URL`）

**今天**：

- 借方 hub 存一行 `{"upstream": "<出借方账号>"}`。
- `Vault.refresh` 遇到这种行，就带 `fcs_` token（scope `creds:lease`）去调出借方 hub 的 `POST /v1/svc/credentials`，拿回 access token、`paused` 和 `withdrawn`。
- 每 15 分钟复查一次。

**新形态**：

- 「借来的来源」是核心里一种普通的来源，种类为 `remote`，内容是 `{出借方核心 URL, 出借方给的调用方 key, 账号}`。
- 借方核心向出借方核心的 `POST /v1/gw/leases` 发请求，身份是普通调用方：`lease` scope，自有来源 = 出借方给它划的那些。
- 出借方只看这把 key 允许用哪些来源，不知道也不关心对面是 hub 还是别的东西。
- 复查和撤回语义照旧：`withdrawn` 时丢弃缓存，`paused` 时暂停。

**远程接法下（P2 迁移之前，调用方不改）**：`/v1/svc/credentials` 照旧由出借方 hub 认 `fcs_` token、判 `creds:lease` 和服务启用，借出交给核心——列池子的行（`ListSources`）、借（`Lease`）、记审计（`Audit`）都是 `s.cred()` 的调用，内嵌就是原来那几个库调用，逐字节不变。hub 手里没有保险箱也照样能借。

**删除时机**（③c 改：删除挪到 P2，调用方迁完之后）：

- ③c（本步）：出借方核心提供 `/v1/gw/leases`（`lease` scope，只借调用方记录上划给它的来源），借方核心认 `remote` 来源（`credvault.RemoteSource`，`RemoteLeaser` 由 `credgate.RemoteSources` 实现，有测试）。`svc_creds.go`、`credvault/upstream.go`、`CCQUOTA_FLEET_CRED_UPSTREAM_URL` 原样保留、行为不变。
- P2 迁移顺序：
  1. 出借方起远程核心，给借方建调用方（`lease` scope，`--sources` 列出借给它的 `owner/provider/account`）并发 key。
  2. 借方起远程核心，把每条 `{"upstream": …}` 行改写成 `remote` 来源（出借方核心 URL + key + 账号）；改写期间旧行照常可用。
  3. 确认借方在一个复查周期（15 分钟）里只走 `remote` 来源、`/v1/svc/credentials` 的访问日志归零。
  4. 再过一个版本，删除 `svc_creds.go`、`credvault/upstream.go` 和两个环境变量，同时守卫名单里划掉 `svc_creds.go`。
- 内嵌接法的实例仍然可以借：内嵌核心同样认 `remote` 来源，因为发请求的是核心代码，不是 hub。

### 6.2 `/v1/svc/pass`

**今天**：

- 服务 `svc:<name>` 用 `fcs_` token 调 hub，拿一张常驻通行证。
- 机器名 `svc-standing`，默认只开 Codex，可带租户。`fleet.svc.<name>.providers` 按服务放开 Claude（`codex,claude` / `claude`）或 DeepSeek（`codex,deepseek` / `deepseek` …，`credgate/svcproviders.go`）：不带 `providers` 的签发仍只给 Codex（没开 Codex 时依次 Claude、DeepSeek），DeepSeek 只有点名要才给。DeepSeek 走中心代理的 `/v1/proxy/deepseek/`（DeepSeek 的 Anthropic 兼容接口），是付费 API key，没有专门的白名单规则：服务的凭据白名单照常判（`fleet.cred_allow.user.svc:<name>`，点名的清单要点到那把 DeepSeek key，`"*"` 覆盖服务够得着的每一把 DeepSeek key——共享池的和它够得着的组织池的），没有可用的 key 时签发 403 `no_credential`；点名清单里的 Codex / DeepSeek ID 不算点到 Claude。**打开 DeepSeek 要先有有效的服务预算**：写入含 `deepseek` 的设置时 `fleet.svc_budget.<name>` 没有一个窗口大于 0（`credgate.SvcBudgetEffective`，`day=0` 不算）就 400（付费 key，没有预算只剩 `pass_rate` 封顶）；DeepSeek 开着时，把预算清空或改成全 0 同样 400，要先关 DeepSeek。预算绕过设置路由没了（直接改库、旧数据）时，hub 的签发、核心的 `pass:self` 签发、resolve 和续期都按同一条规则现读：DeepSeek 签发 400 `invalid_argument`，已签那张的 DeepSeek resolve 答 `provider_not_open`（软理由，在路上的用量照记），续期去掉 DeepSeek；Codex / Claude 不受影响。预算（`svc_budget`）按 token 跨 provider 计，DeepSeek 的用量一样算进去；它没有额度窗口，`yield_pct` 对它不起作用。关掉后 resolve 答 `provider_not_open`，续期只留还开着的 provider；这个理由只挡新请求，关掉时还在路上的请求，用量照样记到服务名下（`credgate.ProviderClosed`）。
- 每次校验都要回头查 token 还在不在、服务启用没有、租户在不在名单。

**新形态**：

- 服务直接成为核心的调用方：一把 `pass:self` key，自有来源和预算挂在调用方记录上，租户名单也在调用方记录上。
- 它调 `POST /v1/gw/passes`，`sub` 只能是它自己（或 `<自己>/<租户>`）。
- 「token 还有效」= 「key 还有效」，是核心自己的事实，不用回头查任何人。
- 不是 hub 的服务要用订阅，也是这一条路。

**远程接法下（P2 迁移之前，调用方不改）**：hub 照旧认 `fcs_` token，判服务启用、`pass:issue`、租户、Codex 允许清单和预算；签发和续期交给核心（`MintPass` / `RenewPass`，行在核心、用核心的时钟，claims 带 `WorkerKey: fcs:<token 前缀>`）。核心判这种常驻通行证还算不算数（`svcStandingRevoked` → `credgate` 的 `svcTokenRevoked`），靠推来的 `p:svc:<名>` 文档：`Service` 一段写服务启用没有、每把 token 的前缀和到期 / 吊销时间——**不带 token、不带哈希**。token 签发 / 吊销挪动文档版本（`svc_tokens` 在 `CredDocTables` 里）；管理员吊销 / 停用 / 启用（管理路由和 `ccquota svc` 命令行同一条路，`SvcTellCore`）先同步推文档、再清核心的核验缓存，**推到了才答 200**：核心每次核验都按文档判，所以答了 200 就是核心那边已经生效，中心代理自己的回答缓存最多再撑 30 秒（两种接法一样）。推不到（核心不在、拒了文档）时，写入在 hub 上已经做了，管理路由答 503 `credgate_not_told`、命令行退出非 0，都写明核心还按旧文档判、怎么重试（`{"op":"push"}` / `ccquota svc push <名>`）；hub 的推送器之后推得到也会带上。签发前也先 ensure 一次，新 token 签的通行证不会因为文档没到被判「gone」。切换前 hub 签的常驻通行证随 migrate 过去（它们是 `fleet_session_creds` 的行，`--back` 也带回来），核心用同一份文档判，切过去照样能用。文档只带还可能有效的 token：结束（吊销或到期）早于这个服务最近一次 token 事件减去通行证最长寿命的不带——它签过的通行证都已失效，缺前缀本来就按「gone」拒；截断按库里的时间算、不看时钟，同样的行出同样的文档。核心不在时这三条路由答 503 `credgate_unavailable`（不是 500、不是「invalid」）。

**新 hub + 老核心**：老核心不认文档里的 `Service` 一段，切换前签的 `fcs:` 常驻通行证会一律被拒成「not on record」。所以核心要先升到 hub 的版本——盒子上 `bootstrap.sh` 的 apply 本来就先把核心换到 `HUB_IMAGE` 再 apply hub；`svc-check` 碰到这种拒绝会在那一行提示「先升级核心」。

为什么是推，不是把服务 token 迁进核心、也不是核心回头问 hub：
- hub 仍是服务主体和 `fcs_` token 的唯一写者——它们还管着 `/v1/svc/runs`、任务、用量这些 hub 自己的路由。迁一份 token 表进核心就有两个写者，第一次在 hub 上吊销就和核心那份对不上，迁移还得正反两向都带。
- 推是 policies / budgets 已经在走的路，新鲜度和它们一样（写入同步推 + 30 秒对账 + ensure），失败已有告警和 `credgate_push` 健康项；核心不需要一条运行时回头问 hub 的路（核心不知道 hub 在哪，hub 不在时核心也照样判）。
- 推过去的只是「哪些前缀还活着」，核心拿不到任何能当服务用的东西。
- P2 的新形态（服务自己成为核心的 `pass:self` 调用方）不受影响：那时服务换用核心 key，这一段随 `svc_pass.go` 一起删。

**删除时机**（③c 改：删除挪到 P2，调用方迁完之后）：

- ③c（本步）：核心支持 `pass:self` key（调用方记录带自有来源 `--sources`、租户 `--tenants`；`MintPass` 对它走 `MintSelfPass`，`sub` 只能是自己或 `<自己>/<租户>`，常驻通行证的撤销看 key 还在不在 —— `SelfPassKeyWord`，有测试）。`svc_pass.go`、`/v1/svc/pass`、`/v1/svc/pass/renew` 原样保留、内嵌行为不变；远程接法下 hub 判、核心签（上面「远程接法下」）。
- P2 迁移顺序：
  1. 每个服务在核心上建调用方（`pass:self`，自有来源、租户、预算挂在记录上）并发 key。
  2. 服务换成用核心 key 调 `POST /v1/gw/passes`；hub 的 `fcs_` token 留着，直到它的访问日志归零。
  3. 服务运行（`svc_runner.go`）给每次运行签的通行证，改成 hub 用自己的 `pass:mint` 代签，`sub: svc:<name>`。
  4. 所有服务迁完、`/v1/svc/pass` 一个版本没有访问后，删除 `svc_pass.go` 和 `svcStandingRevoked`，守卫名单里划掉 `svc_pass.go`。

---

## 7. 分步计划

### ② 核心自己的存储接口和库表

**计划**（原文）：

- `hub/credgate/store.go`：`type Store interface`，覆盖 §1.4「核心拥有」的表的全部读写；守卫的 `coreStoreFiles` 是清单。内嵌实现 `credgate.StoreOf(*store.Store)` 原样转发，不搬数据。
- `credvault.Vault.Store` 换成这个接口，`credvault` 不再 import `hub/store`。
- `hub/credgate/policy.go`、`budget.go`：`PolicySource`、`BudgetSource`。内嵌实现从 `fleet_settings` 读，远程实现读核心自己的表。
- 核心自己的表 `credgate_callers`、`credgate_caller_keys`、`credgate_policies`、`credgate_budgets`、`credgate_events`，只加表。
- 先把 `nodeIdentity`、`joinDetail` 从 fleet_creds.go 挪到 hub 自己的文件。

**做了什么**：

- **接口放在叶子包。** `credgate` import 保险库，保险库又要持有接口，所以接口定义在 `hub/credgate/corestore`（只用标准库），`credgate/store.go` 里 `type Store = corestore.Store` 是别名，同一个接口。
- **行类型跟着搬。** 接口方法的参数和返回值（`Credential`、`CredAudit`、`SessionCred`、`PoolUsage` 等 16 个类型，连同它们的方法、相关常量和错误值）从 `hub/store` 搬进 `corestore`；`hub/store` 里留同名别名（`type Credential = corestore.Credential`、`const CredIssue = corestore.CredIssue`、`var ErrNoCredential = corestore.ErrNoCredential`），所以 `hub/store` 的所有调用方一行不改，`errors.Is` 和比较结果不变。
- **`Store` 59 个方法**：守卫清单里的 56 个（原 61 个减去 5 个读 hub 表的，见下「和文档不符」），加上 hub_orgs.go 里纯读写核心表的 3 个（`SetCredentialPool`、`PoolCredentials`、`OrgUsageSince`）；再嵌入 `CallerStore`（核心自己的表，18 个）。签名和 `*store.Store` 逐个一致，`TestCredCoreStoreCovers` 用反射核对。
- **`StoreOf` 就是 `*store.Store` 本身。** 不包一层：每次调用跑的还是原来那个方法、同一个库；`nil` 照旧是 nil 接收者。
- **保险库**：`Vault.Store`、`Envelope.Store` 的类型换成 `corestore.Store`；`go list -deps ./credvault` 里不再有 `hub/store`（测试文件仍用 `store.Open` 开库，那是测试依赖）。
- **hub/api 的 (a) 组**（核心逻辑，③ 整体搬进核心）：111 处 `s.Store.<核心方法>` 改成 `s.credStore().<方法>`（`cred_core.go`，`credgate.StoreOf(s.Store)`）。守卫多了一列 `CStore` 记它，(a) 组的 `Store` 列清零；(b) 组（hub 读核心的表）不许用 `credStore()`，③/④ 要改成 `Core` 调用或声明。
- **`PolicySource` / `BudgetSource`**：按不透明的键读一份文档（`Policy(key)` / `Policies(prefix)`，预算同形）。
  - 内嵌：`SettingsPolicies(st)` / `SettingsBudgets(st)` 经 `FleetSettings()`（同一个设置缓存）读，只留 §1.5 列的那些键，键名就是设置键。
  - 远程：`TablePolicies(st)` / `TableBudgets(st)` 读 `credgate_policies` / `credgate_budgets`，键是 hub 推来的（`p:<pid>`、`m:<machine>`、`org:<id>`…）。
  - 两种键空间不同，翻译是 hub 推送时做（§3.2、§4）。
- **新表**：sqlite 和 Postgres 同一份 DDL（`store/credgate_tables.go`，经方言转换），在 `EnsureNodes` 里建。时间列用定宽 UTC，SQL 里比较等于按时间比较。
  - 推送文档：版本只增；同版本同内容算重试（不报错、不写）；其余旧版本报 `ErrStaleDoc`。
  - 调用方 key：只存整串 sha256 和前缀；同一调用方最多两把有效 key（`ErrCallerKeyLimit`）。
  - 事件：自增 id，按 id 拉，按时间清理。
- **前置小搬家**：`nodeIdentity` → node_identity.go，`joinDetail` → detail.go。
- **测试**：`store/credgate_store_test.go` 是表驱动的，经 `credgate.StoreOf` 覆盖 `Store` 的每一组方法和三张新表的边界；`TestCredgateSettingsSources` 核对内嵌的策略和预算来源只给自己的键。store 包的测试在 tokenledger-pg 那一路（`CCQUOTA_DB_URL`）也跑，所以 sqlite 和 Postgres 都过。

**和文档不符的地方**（已在本文改正）：

1. `usage_silent.go` 不是核心存储文件：它唯一的方法 `LastUsageAt` 读的是 `usage_hourly`（会话记录账本，§1.4「不是核心」），不是 `pool_usage`。已从 `coreStoreFiles` 删掉，fleet_usage_silent.go 随之离开豁免名单。
2. 核心存储文件里还有 4 个方法读 hub 的表，列进 `notCoreStoreMethods`，不进 `Store`：`PrincipalForLogin`、`PrincipalForNodeLogin`（`fleet_accounts`，fleet_creds.go），`SvcRunByKey`、`SvcRunsEnded`（`svc_runs`，svc_usage.go）。所以 node_identity.go、fleet_join.go 离开名单，fleet_member_limits.go 3→2，svc_usage.go 4→2。
3. 核心的表在核心存储文件**之外**也被读写，守卫按文件计，看不到：
   - hub_orgs.go 的 `SetCredentialPool`、`PoolCredentials`、`OrgUsageSince`（已进 `Store`；hub 侧调用在 admin_orgs.go、fleet_org_budget.go，属 (b) 组，③/④ 改）
   - 以及下面「留到 ③」第 2 条那些跨边界的事务
4. §1.5 的策略键漏了 `fleet.cred_pod_providers[.<cluster>]`、`fleet.trial.cred_allow`、`fleet.trial.sources`、`fleet.spare.cred_allow`。
5. 计划写「约 70 个方法」：表的读写实际 59 个，核心自己的表另 18 个。
6. 计划把接口写在 `hub/credgate/store.go`：会成环（见上），定义挪到 `corestore`，`credgate.Store` 是它的别名。

**留到 ③ 的**（这一步做不完，原因）：

1. **hub/api 还没改成经 `PolicySource` / `BudgetSource` 读。** 内嵌实现读到的和今天完全一样，但 `credPolicyFor`、`personBudgetStates` 等同时还读别的设置键（试用、pod、组织池子），而远程的键空间要等 hub 的推送翻译（§3.2、§4）才有意义。只换读法不换来源，没有收益，反而多一处可能改变行为的地方。
2. **跨边界的单个事务**，拆开要先定一致性怎么保，属于 ③ 的拆分：
   - `ActivateCredPolicy`（fleet_cred_policy.go）：在一个事务里写 `fleet_settings` 和 `fleet_cred_audit`
   - `RetireEndpointAs`（retire.go）：退役端点时在同一事务里吊销它的通行证（`fleet_session_creds`）
   - `AddTmGrants` / `TmPendingTokens` / `DrainTmUsage`（tm_pay.go）：套餐表和 `pool_usage` 在一起读写
   - `AddPoolUsage` 写账本时读 `hub_users` / `hub_orgs`（`stampPoolUsage`）和 `fleet_leases`（`LeaseForWorker`）盖戳——§3.2 用声明里的 `task` 和组织主体替代
   - fleet_rekey.go：改主体 id 时横跨所有表
3. **读数表加 `source` 列**（§8 第 6 条已定）：要改已有表，而这一步只加表。③ 核心开始按凭据身份写读数时一起加（默认值 = 今天的行，不动现有行）。
4. **`credStore()` 读的仍是 hub 自己的库**：(a) 组在 ③ 整体搬进核心，远程时由核心进程用自己的库；在那之前不存在「hub 读核心库」的第二条路。

**验收**：

- 现有 Go 测试全绿；不加环境变量，不改路由，已有表不动。
- 守卫名单 (a) 组的 `Store` 列清零（经核心存储接口的改记在 `CStore`），`credvault` 不再 import `hub/store`。
- 新的存储接口有一份表驱动测试，同时跑在 sqlite 和 Postgres 上。

**回滚**：

- revert 这个 PR。新表留着没有坏处，下一次迁移可以删。

### ③a 判定逻辑搬进核心（只有内嵌接法）

**范围**：把 (a) 组处理函数里「核心判定」的那一半搬进 `hub/credgate`，补全 `Core`；hub 留下认证、hub 自己的表和声明的组装。不加环境变量、不加进程、不改任何路由的对外行为、不动已有表。

**做了什么**：

- **`credgate.Core` 从 20 个方法扩到 59 个**（新增 39 个，见下表）。内嵌实现 `EmbedWith(Deps)`：
  - `Deps` 包含 `Vault`、`Store`（②的接口）、`Policies`、`Budgets`、`Hub`、`Limits`（429 记忆）、`Passes`（通行证缓存）、两把会话钥匙和 Ed25519 签名钥匙。
  - `Embed(v)` 照旧可用，等于只给 vault。
  - hub 的 `s.cred()` 每次从 `Server` 字段现组一份；429 记忆和通行证缓存仍是 `Server` 上的进程内存，以指针交给核心，所以多次调用共享同一份，和今天一样。
- **核心的逻辑文件只依赖核心自己的接口。** `selection.go`、`codex.go`、`affinity.go`、`pass.go`、`resolve.go`、`capacity.go`、`sourcepolicy.go`、`claims.go`、`embed.go` 都不 import `hub/store`，也不 import `hub/api`；只有内嵌适配器 `store.go`、`policy.go` 可以。`TestCoreLogicImportsNoHubStore` 守着这一条。
- **`Hub` 接口：宿主注入的事实。** 下面这些今天由 hub 自己的表或规则回答；③c 里每一条要么改成声明里的字段，要么改成 hub 推给核心的文档（③b 之后的表见 §7 ③b）。逐条对应见 `embed.go` 的注释：

  | 方法 | 今天读什么 | ③c 换成 |
  |---|---|---|
  | `SourcePolicy(endpoint, principal)` | `credPolicyFor`：允许名单设置、端点加入时的机器名、pod 的属主和集群、试用 / 备用、组织池子 | 推送的 `m:<machine>` / `p:<pid>` 文档 + 声明的 `policies` |
  | `MachineDenied(endpoint, machine, principal)` | 机器策略 | `m:<machine>` 文档 |
  | `SvcStandingRevoked(row, now)` | 服务的常驻通行证是否被撤 | 服务通行证被取代后删除（§6.2） |
  | `PrincipalForLease(endpoint, machine, osUser, now)` | `fleet_accounts`：这个登录现在属于谁 | 声明的 `sub` |
  | `BudgetVerdict(pass)` | 个人 / 组织 / 服务的预算状态 | 核心按推送的预算自己判（§4） |
  | `LimitsSnapshot(c)`、`LatestQuota(id)` | `limit_snapshots` / `quota_snapshots` | 核心自己的读数（读数表加 `source` 列，§8 第 6 条；③b 已加列、已删 `LatestQuota`） |
  | `NotePoolResolve(principal, now)` | 写 hub 的「最近用过池子」 | 事件（§2.11） |
  | `AuditWorker(...)` | 写 `fleet_audit` | 事件（§2.11） |

- **`SourcePolicy` 搬进核心**（`sourcepolicy.go`），字段全是带 JSON 名的纯数据：`Allow`、`PoolReach` 以及 `Check` / `Permits` / `PodProviderWhy` / `SourcesWhy` / `Order` 这些规则。`credPolicyFor` 是**组装**这份策略的那一半，它要读集群、试用身份等非策略的键，所以留在 hub，经 `Hub.SourcePolicy` 交给核心。
- **策略和预算的读法。** 核心自己读的三类键都经 `PolicySource`（内嵌 = `SettingsPolicies`，同一个设置缓存），键名和今天逐个相同：
  - `own.paused.<principal>/<provider>/<account>`（自带订阅的暂停）
  - `fleet.svc.<name>.tenants`（服务的租户名单）
  - `fleet.svc.<name>.yield_pct`（服务让位的阈值）
  - `fleet.svc.<name>.providers`（常驻通行证能用哪些 provider：空 = 只 Codex，`codex,claude` / `claude` 按服务打开；hub 的 `/v1/svc/pass` 和核心的 `pass:self` 签发读同一个键，`credgate/svcproviders.go`）
  - `fleet.svc.<name>.pass_rate`（常驻通行证在中心代理上自己的限速：`<速率>/<突发>`、`<速率>` 或 `off`，不设 = 30/s、突发 120；resolve 的答复带 `pass_rate` / `pass_burst`，代理按它开这张通行证的桶，人的通行证不带，`credgate/svcproviders.go` `svcPassLimit`）

  预算的判定仍在 hub（`Hub.BudgetVerdict`），原因见下「留下的」第 2 条。
- **声明 `Claims`**（`claims.go`）：§3.1 的字段原样，可 JSON 序列化。③a 不签名、不验签：内嵌接法下 hub 在进程内交出结构体。`MintPass` / `RenewPass` / `Preflight` 已经用它传主体、机器、端点、登录名。
- **`Refusal{Status, Code, Message}`**：核心的拒绝。hub 用 `credRefuse` 把它按今天的样子写出去：
  - 有 `Code` → `{error: code, message}`
  - 没有 `Code` → `{error: message}`（今天用 `httpError` 的路由）
  - 其他错误 → 500

  状态码、错误码和文案逐字照搬。
- **为了逐字节不变而保留的形状**：
  - `InspectPass` / `CodexPreview` 返回 `map[string]any`，JSON 的键序（按字母）和今天一样。
  - 回落（`fleet_bedrock_fallback.go`）的预算判定和 resolve 不同：读失败时它拒绝，resolve 放行。所以回落没有复用 `BudgetVerdict`，整个留在 hub。

**Core 的方法**（新增 39 个）：

| 组 | 方法 | 原来在 |
|---|---|---|
| 来源和选号 | `Verdict`、`FilterByPolicy`、`Dedup`、`Sources`、`NoSourceWhy`、`Bind`、`SvcYield` | fleet_cred_policy.go、fleet_credproxy.go、fleet_credential_quota.go、svc_usage.go、me_subs.go |
| 额度 | `AtLimit`、`Peak`、`ByHeadroom` | fleet_credproxy_limits.go |
| Codex | `CodexQuotaFor`、`CodexQuota`、`CodexInputs`、`CodexSelect`、`AffinityChoice`、`AffinityBind`、`LeaseIdentified` | fleet_credproxy_selection.go、fleet_codex_capacity_policy.go（已删）、fleet_credproxy_affinity.go、fleet_credential_quota.go |
| 解析和绑定 | `Resolve`、`Rebind`、`GetBind`、`SetBind` | fleet_credproxy.go、fleet_credproxy_limits.go |
| 通行证 | `PassOn`、`PassPub`、`PassPubPrev`、`SignPass`、`ParsePass`、`VerifyPass`、`PassEndpoint`、`MintPass`、`RenewPass`、`RevokePass`、`InspectPass`、`Passes`、`PassesSignedBefore`、`ForgetPass`、`Preflight` | fleet_session_cred.go、fleet_session_cred_target.go |
| 容量目录 | `Capacity`、`SetCapacity`、`CodexPreview` | fleet_capacity_admin.go |

hub/api 里原来的函数名多数留作一行的转发（`sessionBindChoices`、`verifySessionCred`、`codexSelect`、`credAtLimit` 等），所以调用方和测试不用改名。被搬的类型在 hub/api 里留了别名（`credPolicy = credgate.SourcePolicy`、`sessionCredClaims = credgate.PassClaims`、`CredProxyResolve`、`CredProxyRebind`）。

**和上文 §2 不符的地方**（已按实际改正或在此说明）：

1. **方法粒度。** §2 按路由列（2.1–2.17），实际的 Go 方法要细一些：选号拆成 `Sources` + `Bind` + `AtLimit` 等，因为 hub 其他地方（节点租约、生效视图、配额页）也单独调用它们。
2. **2.1 `MintPass` 的拒绝只有 `revoked` 和 `machine_off`。** `tenant_not_allowed`、服务的 `no_credential` 和服务预算只有服务通行证会用到，它们在 svc_pass.go，按 §6.2 会被取代，没有搬。401 `unauthenticated` 是 ③c 验声明时才有的。
3. **2.5 按主体 / 机器吊销**（`fleet_cred_revocations`）在 ③a 里仍由 hub 写；核心只读它（`MintPass` / `Preflight` 判 `revoked`）。按通行证 id 吊销已搬（`RevokePass`）。
4. **新增两条 §2 没有的**：
   - `Preflight`：会话开之前判一次，签不签得出通行证、有没有可用来源（fleet_session_cred_target.go）。
   - `CodexPreview`：管理页看 Codex 选号会怎么选，不写任何东西。
5. **`EffectivePoolID`**（来源属于哪个池子）从 `hub/store` 挪进 `corestore`，`hub/store` 留转发。核心按池子排序要用它，又不能 import `hub/store`。

**留下的**（(a) 组名单上剩 16 个文件，`CStore` 共 69 处；每个都是 ③a 的边界之外。③b 已逐条处理，结果见 §7 ③b）：

1. **节点租约和清单**（fleet_creds.go，20 处）：
   - 要判受信、算力开关、credsep 隔离，都是 hub 对机器的认证（§2.9）。
   - ③b 由声明的 `trust` 带进核心。
2. **预算**（fleet_person_budget.go 5 处、svc_usage.go 2 处）：
   - 预算规则今天散在组织、个人、服务、试用几类设置里，要翻译成 §4 的推送文档。
   - 只换读法不换来源，没有收益，反而多一处可能改变行为的地方。属于 ③b 的推送。
3. **读数**（fleet_hub_quota.go 3 处、fleet_node_pool.go 1 处、fleet_node_pool_quota.go 5 处、fleet_capacity_node.go 2 处、fleet_credential_quota.go 1 处）：
   - 和读数表的 `source` 列绑在一起（§8 第 6 条）。
   - `/v1/node/usage` 的读数和 `REFRESH_VIA=node` 是节点连接上的事，内嵌时保持由 hub 注入（`Hub.LimitsSnapshot` / `LatestQuota`、vault 的 `Refresher`）。
4. **登录流程**（me_subs.go 8 处、admin_subs.go 4 处、pool_reauth.go 8 处）：§2.16，③b。
5. **转发机通行证**（fleet_relay_cred.go 2 处、fleet_relay_frl2.go 1 处）：§2.17，③b。
6. **服务通行证**（svc_pass.go 3 处、svc_creds.go 2 处）：§6.2 会取代它，不搬。
7. **Bedrock 回落**（fleet_bedrock_fallback.go 2 处）：
   - 开关和上限要挪到调用方记录（§8 第 10 条）。
   - 它的预算判定在读失败时拒绝，和 resolve 不同（见上），③b 一起定。

**跨边界的事务**（③a 都没有拆：拆开就要在内嵌时多一次提交，等于改行为；结论是远程时怎么保一致）：

| 事务 | 今天 | 远程接法下 |
|---|---|---|
| `ActivateCredPolicy` | 一个事务里读改 `fleet_settings` 并写 `fleet_cred_audit` | 核心收推送的策略文档和审计行，同一个事务写（§2.13）。hub 先推、后写自己的设置：推失败 = 整个操作报错；推成功、hub 写失败 = hub 下次按自己的设置重推（版本只增，同版本同内容算重试）。核心永远不会比 hub 旧。 |
| `RetireEndpointAs` | 端点退役和吊销它的通行证同一个事务 | hub 退役端点后调用核心的「按端点吊销」（幂等），失败进 hub 的重试队列直到核心确认。窗口期内，被退役的端点已经过不了 hub 的认证，续期也拿不到声明，所以窗口最长是通行证剩下的寿命。 |
| tm_pay.go（`AddTmGrants` / `DrainTmUsage`） | 套餐表和 `pool_usage` 一起读写；游标在 hub 的 `tm_usage_cursor` | 账本按 id 增量读（§2.14 `Ledger(after)`）。游标和扣量留在 hub 自己的事务里，读到的行至少一次、按 id 幂等。 |
| `AddPoolUsage` 的盖戳（`stampPoolUsage`） | 写账本时读 `hub_users` / `hub_orgs` / `fleet_leases` 补组织、池子、任务 | 签通行证时由声明带 `budgets`（组织主体）和 `task`，写进通行证行；报用量时从通行证行盖戳，不再读 hub 的表。内嵌照旧。 |
| fleet_rekey.go | 改主体 id 时一个事务横跨所有表 | 核心提供「改主体」操作（幂等：目标已存在、源已不在就不做），hub 先调核心、再改自己的表；中途失败重跑整条，两边都按幂等收敛。 |

**测试**：

- `hub/credgate/embed_test.go`：39 个新方法每个至少一条直接对 `EmbedWith` 的测试，不经 HTTP。用真的 sqlite 存储和保险库，假的续期器和假的 `Hub`。
- 搬走的逻辑原有的测试（hub/api 的）一条没删，断言一行没改；只改了调用的名字（`limits.mark` → `Mark`、`p.check` → `Check`、`codexCapacityProfile` → `credgate.CodexCapacityProfile`）。

**验收**：

- 所有 Go 测试在 sqlite 和 Postgres 上都绿；默认行为逐字节不变。
- 守卫 (a) 组只减：24 个文件、`CStore` 111 处 → 16 个文件、69 处。(b)、(c) 组不变。
- 每个新 Core 方法有直接测试；核心逻辑文件不 import `hub/store`。

**回滚**：revert 这个 PR，没有数据和配置要动。

### ③b 剩下的核心逻辑搬完（仍只有内嵌接法）

**范围**：守卫 (a) 组在 ③a 之后剩下的 16 个文件，按 ③a「留下的」七条逐条处理。和 ③a 一样只有内嵌接法：不加环境变量、不加进程、不改任何路由的请求和应答；已有表只加一列（读数表的 `source`）。拿不准会不会改变行为的，不搬，留在名单上并在这里写原因。

**做了什么**（一条一个提交，读数表迁移单独一个）：

1. **机器租约和清单**（fleet_creds.go）：`LeaseForMachine(claims, rejected)` 搬进核心（`sources.go`）。受信、credsep 隔离是 hub 对机器的判断，写进声明（`trust`、新加的 `separated`）；核心见到不受信或没隔离就拒（403，码和今天相同）。hub 照旧先判算力开关、主体、吊销、受信、隔离，顺序不变；核心对吊销再判一次，只为守住声明的约定。同一个文件里的凭据增删改列、审计、吊销改走 custody 方法（`ListSources` / `Source` / `DeleteSource` / `SetSourceClass` / `Revoked` / `Revoke` / `Unrevoke` / `Revocations` / `Audit` / `AuditLog`）。
2. **预算**（fleet_person_budget.go、svc_usage.go、fleet_member_limits.go、fleet_org_budget.go）：hub 把个人、试用、组织、服务和租户的设置翻译成 §4 的文档（`BudgetDoc` / `BudgetRule` / `Meter`），核心 `EvalBudgets` 在账本上判：滚动窗口 5h / 24h / 7d / 30d、固定窗口（试用的 `until` / 额度 / 美元）、第一条超的为准、读法和今天一样（最长窗口计入读回的每一行；服务从桶起点读；试用读失败记日志、按 0 算）。拒绝的文案、套餐（tm）额度仍由 hub 组装。等价测试 `TestBudgetTranslationEquivalent` 把今天的代码原样留作对照（`budget_legacy_oracle_test.go`），在一组设置矩阵和跨每个窗口边界的时刻上逐字段比：放不放行、哪个窗口、用量、上限、何时恢复、那一句话；并检查矩阵确实走到了每一种窗口。账本的读写（`PersonUsage` / `PricedUsage` / `SvcUsage` / `RecordUsage` / `RecordAggregate`）也走核心。
3. **读数**（fleet_hub_quota.go、fleet_node_pool.go、fleet_node_pool_quota.go、fleet_capacity_node.go、fleet_credential_quota.go）：
   - `limit_snapshots` 加 `source` 列：`TEXT NOT NULL DEFAULT 'hub'`。今天的每一行都是 hub 写的（节点交来的或 hub 自己读的），所以默认值就是它们的含义；只加列，可重复执行（`migrate` 的加列表，先查列在不在），不改现有行，不加索引。`TestLimitsSourceColumnUpgrade` 在 sqlite 和 Postgres 两条腿上都跑：没有这一列的表、按旧写法写的一行，迁移两次，老行逐字段和今天一样、`source` 读出来是 `hub`。`quota_snapshots` 没有加列：它的 `source` 列今天是 provider（主键的一部分），谁写的由 `profile_id` 区分（hub 的读数 `hub`、节点交来的 `NodeQuotaProfile`、collector 自己的 profile）。
   - 核心按凭据身份落读数（`FileLimits` / `FileQuota`）：hub 自己向上游读的记 `credgate`；节点在 `/v1/node/usage` 交来的仍由 hub 注入（§5.5），记 `hub`。同一读数按账户 UUID 再落一行、补账户行，是 hub 的账户视图，照旧由 hub 写。
   - 读的记账（`QuotaRead` / `NoteQuotaRead`）、节点读数收不收（`AcceptNodeReading`，检查和顺序同今天）、节点容量读的目录（`CapacityCatalog`）进核心。
   - `Hub.LatestQuota` 删掉：Codex 选号读核心自己的读数（`Deps.Readings`）。
   - `REFRESH_VIA=node` 仍由 hub 注入（vault 的 `Refresher`），没有动。
4. **登录流程**（me_subs.go、admin_subs.go、pool_reauth.go，§2.16）：「需要重新登录」的标记和撤销（`MarkReauth` / `LiftReauth`，含丢弃缓存的访问令牌、审计行）、浏览器登录的一次性 state（`SpendLoginState`）进核心。日志、通知、控制台横幅、广播的文案留在 hub。
5. **转发机通行证**（fleet_relay_cred.go、fleet_relay_frl2.go，§2.17）：frl2 的声明、签名、签发和校验（先现钥、再退役的钥）搬进核心（`MintRelayPass2` / `VerifyRelayPass2`，`relaypass.go`），字节不变。哪一张是这个登录当前的通行证（机器的 `fleet.node_relay.` 设置）、机器受信和策略、frl1、钥匙的加载仍在 hub，检查顺序不变。
6. **服务通行证**（svc_pass.go 3 处、svc_creds.go 2 处）：**不搬**，留在名单上。§6.2 的调用方 key 取代 `/v1/svc/pass`、§6.1 取代 `/v1/svc/credentials` 时整段删除，删除属于 ③c。
7. **Bedrock 回落**（fleet_bedrock_fallback.go，§8 第 10 条）：判定搬进核心（`BedrockFallback`，`bedrock.go`），规则顺序同今天：开关 · 试用 · 预算 · 月上限 · 有没有 key，然后放行并带上 key、区域和 profile；上限和放行的日志一起搬。开关、上限、profile 是**调用方记录**（`BedrockCaller`）的字段，由 hub 从 `fleet.fallback.bedrock*` 填；试用身份是 hub 的事实，也放进记录。**预算判定读失败时拒绝**（`budget`），resolve 的 `Hub.BudgetVerdict` 读失败时放行——这个不同保留，两者没有合并；预算只在试用之后才问。hub 仍先答路由自己的拒绝（token、请求形状、provider、读通行证前的开关、通行证、保险库状态）。

另外：

- **陷阱守卫**（`trap_test.go`）：credgate 的每个测试里，核心经一个记录型的 `PolicySource` / `BudgetSource` 读策略和预算；问了不在 `PolicyKeyPrefixes` / `BudgetKeyPrefixes` 上的键（或越出它们的前缀，包括 `""`），测试在收尾时失败。内嵌的来源按这两张表过滤，表外的键今天读不到东西，远程核心收到的推送里也不会有。
- `TestCredsPushOnDeletePauseRevoke` 偶发失败：`teamNode` 在 hub 把连接登记进去之前就返回了，紧接着的推送没人收到。改成和 #5756 修过的辅助函数一样等 `awaitLinked`，断言没动。
- BREAK-IT 没有新行；按源码位置核对的演练在 ③a 之后已经指向 `hub/credgate`（#5867），③b 搬走的部分没有被演练按位置引用。

**Core 的方法**：59 → 90（新增 31 个）。

| 组 | 方法 | 原来在 |
|---|---|---|
| 保管 | `ListSources`、`Source`、`BedrockSources`、`DeleteSource`、`SetSourceClass`、`Revoked`、`Revocations`、`Revoke`、`Unrevoke`、`Audit`、`AuditLog` | fleet_creds.go、me_subs.go、admin_subs.go、pool_reauth.go 等 |
| 机器租约 | `LeaseForMachine` | fleet_creds.go |
| 预算和账本 | `EvalBudgets`、`PersonUsage`、`PricedUsage`、`SvcUsage`、`RecordUsage`、`RecordAggregate` | fleet_person_budget.go、fleet_member_limits.go、fleet_org_budget.go、svc_usage.go |
| 读数 | `FileLimits`、`FileQuota`、`QuotaRead`、`NoteQuotaRead`、`AcceptNodeReading`、`CapacityCatalog` | fleet_hub_quota.go、fleet_node_pool_quota.go、fleet_credential_quota.go、fleet_capacity_node.go |
| 登录流程 | `MarkReauth`、`LiftReauth`、`SpendLoginState` | pool_reauth.go、admin_subs.go |
| 转发机通行证 | `MintRelayPass2`、`VerifyRelayPass2` | fleet_relay_frl2.go |
| Bedrock 回落 | `BedrockFallback`、`BedrockSpendUSD` | fleet_bedrock_fallback.go |

每个新方法都有直接对 `EmbedWith` 的测试（`sources_test.go`、`budgeteval_test.go`、`readings_test.go`、`reauth_test.go`、`relaypass_test.go`、`bedrock_test.go`）。

**`Hub` 接口**：9 → 8，只剩声明还带不了的东西。每一条在 ③c 换成什么：

| 方法 | ③b 之后读什么 | ③c 换成 |
|---|---|---|
| `SourcePolicy(endpoint, principal)` | `credPolicyFor` | 推送的 `m:<machine>` / `p:<pid>` 文档 + 声明的 `policies` |
| `MachineDenied(endpoint, machine, principal)` | 机器策略 | `m:<machine>` 文档 |
| `SvcStandingRevoked(row, now)` | 服务的常驻通行证是否被撤 | 服务通行证被取代后删除（§6.2） |
| `PrincipalForLease(endpoint, machine, osUser, now)` | `fleet_accounts` | 声明的 `sub` |
| `BudgetVerdict(pass)` | hub 翻译、核心 `EvalBudgets` 判，hub 组文案和套餐额度 | 核心按推送的文档自己判，文案由文档带（§4） |
| `LimitsSnapshot(c)` | hub 合并自己的读数和各节点交来的读数 | 核心自己的读数（`source = credgate`）+ 推送来的节点读数 |
| `NotePoolResolve(principal, now)` | 写 hub 的「最近用过池子」 | 事件（§2.11） |
| `AuditWorker(...)` | 写 `fleet_audit` | 事件（§2.11） |

`LatestQuota` 已删（`Deps.Readings`）。

**守卫名单 (a) 组**：16 个文件、`CStore` 69 处 → 2 个文件、5 处（svc_pass.go 3、svc_creds.go 2，见上第 6 条）。(b) 组少了 fleet_member_limits.go（预算读改走核心）。(c) 组不变。

**留给 ③c 的**：远程实现（下一节）；服务通行证的删除；`Hub` 剩下 8 条的替换；hub 仍在组的预算文案、套餐额度游标（跨边界事务）；节点读数改为推送；转发机通行证的当前 jti 从设置挪到核心自己的表；BREAK-IT 的四行（`credgate-down`、`credgate-claim-replay`、`credgate-key-revoked`、`credgate-refresh-via-node-remote`）。

**验收**：

- 所有 Go 测试在 sqlite 和 Postgres 上都绿；行为逐字节不变（预算有逐字段的等价测试）。
- 每个新 Core 方法有直接测试；核心逻辑文件不 import `hub/store`。
- 守卫 (a) 组只剩 svc_pass.go、svc_creds.go。

**回滚**：revert 这个 PR。读数表多出的 `source` 列可以留着：旧代码不读它，新写的行照默认值。

### ③c 远程实现

**范围**：

- `hub/credgate/remote.go`：`credgate.Remote` 客户端，实现同一个 `Core`。
- `hub/credgate/server/`：HTTP 服务端，路由见 §5.1。
- `hub/credgate/claims.go`：声明的签和验，以及重放缓存（结构体 ③a 已有）。
- `hub/credgate/caller.go`：调用方 key（表 ② 已有）。
- `hub/cmd/ccquota`：`ccquota credgate serve`；hub 按 `CCQUOTA_FLEET_CREDGATE_URL` 选 `EmbedWith` 或 `Remote`。
- 策略和预算的推送：hub 把 `Hub.SourcePolicy` / `MachineDenied` / `BudgetVerdict` 背后的设置翻译成 §3.2、§4 的文档推给核心（预算的翻译 ③b 已有），`Hub` 接口随之缩小到只剩事件和声明（每条的替换见上表）。
- 服务通行证：核心支持 §6.1 `remote` 来源和 §6.2 `pass:self` key；svc_pass.go、svc_creds.go **不删、不改行为**，删除挪到 P2（发起方定，顺序见 §6）。
- 上面五个跨边界事务按表里的结论拆，只在远程接法下。
- `conf/fleet.conf.reference` 和部署文档登记新变量。

**验收**：

- URL 不设时，现有测试全绿，行为逐字节不变。
- URL 设了时，e2e 里起一个核心进程和一个 hub，跑通签证、resolve、换号、回落、租约、报用量、预算超限、吊销。
- BREAK-IT 先加行和演练，再写修复：
  - `credgate-down`：核心不在，中心代理靠缓存撑住，节点租约答 503，不误吊销。
  - `credgate-claim-replay`：重放的声明被拒。
  - `credgate-key-revoked`：吊销后 30 秒内拒绝。
  - `credgate-refresh-via-node-remote`：远程模式配了 `node` 时拒绝启动。
- 守卫名单 (a) 组保留 svc_pass.go、svc_creds.go（见上，删除在 P2）。

**回滚**：

- 去掉 `CCQUOTA_FLEET_CREDGATE_URL`，hub 回到内嵌。
- 远程核心库里新写的数据（远程期间新增的来源、绑定、账本）需要导回。导回工具属于 P2；③c 只在测试环境里接远程。

#### ③c 实现记录

**开关**：`CCQUOTA_FLEET_CREDGATE_URL` 不设 = 内嵌，逐字节照旧；设了 = hub 不持有凭据，`Server.cred()` 返回 `credgate.Remote`。核心是 `ccquota credgate serve`（默认 `127.0.0.1:8790`；非回环地址没有 `--tls-cert`/`--tls-key` 或 `--behind-tls` 就拒绝启动——调用方 key 和声明都是持有即可用的凭证，出本机必须 TLS）。`REFRESH_VIA=node`/`relay` 时两边都拒绝启动（BREAK-IT `credgate-refresh-via-node-remote`）。

**路由**：`/v1/gw/<path>`，全部是 POST，表在 `hub/credgate/wire.go`（`routeTable`，每条一个 scope 集合、声明的 `act`、是否幂等）。核心对每条路由按序验：调用方 key（常数时间比较，最多信 `CallerKeyTTL` 30 秒）→ scope → 声明（签名、`iss`/`aud`、≤120 秒、`act`、请求摘要 `bh`）→ 重放缓存。`server_test.go` 的 `TestDenyMatrix` 是手写的路由表，和服务端实际应答逐条对：表里少一条、多一条都红。

**`Hub` 的 8 条在远程接法下**（`credgate.PushedHub`，核心按 hub 推来的文档自己判；内嵌仍是 hub 的实现）：

| 方法 | 远程接法下 |
|---|---|
| `SourcePolicy` | 读推来的策略文档：`mode`、`m:<machine>`、`p:<principal>`（没有自己的文档时用模板 `p:*`）、每个策略设置原样一份 |
| `MachineDenied` | 读 `m:<machine>`（`ByHost` 给任务执行器按主机名找） |
| `SvcStandingRevoked` | 核心自己的事实：`pass:self` 常驻通行证看签它的 key 还在不在（`fgk:<前缀>`）；hub 发的旧服务通行证在远程接法下不存在（`/v1/svc/pass` 答 503） |
| `PrincipalForLease` | 声明的 `sub`：hub 认完登录再签声明（§3.2） |
| `BudgetVerdict` | 推来的预算文档（`p:`、`org:`、`svc:<名>`、`svc:<名>/<租户>`、`svc:<名>/*`）+ 核心自己的账本；拒绝文案用文档里的 `Words` 模板 |
| `LimitsSnapshot` | 核心自己的读数表 |
| `NotePoolResolve` | 事件 `pool_resolve`，hub 每 5 秒拉回喂静默用量告警 |
| `AuditWorker` | 事件 `audit_worker`，hub 拉回写 `fleet_audit` |

**推送**（`api/cred_push.go`）：文档全由 hub 从自己的状态推导；版本来自库（`credgate_push_seq`，远程 hub 才有，§5.8 推送滞后「已定」3），同版本同内容算重试；内容摘要没变的不推、版本旧的只抬版本（`gw.BumpPolicy` / `gw.BumpBudget`，§5.8 L1），hub 没有了的键删掉。与上表「`ActivateCredPolicy`」一行的差别：**先写 hub、再推、推失败撤回**，而不是先推后写——文档是从整份 hub 状态推导的，写之前推不出写之后的文档。`credPushGate` 缓冲管理员对 `/v1/fleet/settings`、`cred-policy`、`machine-policy` 的写，2xx 后推，推失败把设置改回去、答 503 `credgate_push_failed`；激活写下的审计行不撤（审计记的是「试过」）（#5880 的三条路径；撤回的是请求前的整张设置表，§5.8 记着，不改）。别的写入只唤醒后台推送，经 hub 的签发 / 续期 / 预检 / 租约之前先推它要判的文档；30 秒一次的对账兜底（§5.8）。闸门外能收紧共用文档的写入（组织预算、组织、成员、池，`credAckPaths`）不撤，动了文档的表时等本副本唯一的一趟 ack 推送，核心没收下就答 202 带 `credgate_warning`；闸门里三条路径的「写入之前」在路由的认证之内才翻译（`credGateAuthed`）；一份共用文档被拒超过窗口（钟在库里，`credgate_refused`），依赖它的签发 / 续期 / 预检 / 租约 503 `refused_stale`，已经签出的通行证不受影响（§5.8 M1）。

**跨边界事务**（`api/cred_txn.go`）：退役端点后调核心按端点吊销，失败由 `credgate.retire_after` 游标的扫描重试（CLI 退役也扫得到）；账本按 id 复制进 hub 的 `pool_usage`（Postgres 上序列跟着走），`tm_pay.go` 与其它 hub 读者照旧读；改主体时核心先改，在 hub 的事务里、两边 id 都查过之后（`store.RekeyPrincipalWith`），核心不应答则整条回滚。

**安全审查（③c 的 PR 里已修，都只在核心的服务端与远程客户端）**：

1. 谁能调什么（第二轮改成结构性的）：第一轮逐条路由查参数里的主体，第二轮审查指出这张表补不完。现在是：每条路由默认只给全范围调用方（`p:* svc:* m:* org:*` 四条都有，即 hub），只有一张短名单给窄调用方（§5.2「全范围之外」一行），名单上的每条在服务端手写检查、只看调用方自己的记录（`MintPass` 永远走自签、要 `pass:self`；三条租约永远只限 `Lends`），不看它传来的参数。`TestNarrowCallerRefused` 枚举服务端 mux 上的全部路径（不读被测的表），名单写死在测试里。
2. 推送的文档：只给全范围（第二轮；第一轮按键限制推送方范围、`self_document` 都删了）；版本不超过核心时钟加 1 小时（`MaxVersionAhead`）。
3. 通行证：`MintPass` 用核心的时钟、寿命不超过 `PassTTL`；`SignPass` 只签核心库里有那一行、且人 / 会话 / 机器 / 租户一致、未吊销、providers 与过期都不超过那一行的声明；校验和续期用核心的时钟。后果：hub 的任务执行器和服务运行（`task_runner.go`、`svc_runner.go`）的通行证行写在 hub 自己的库里，远程核心不替它们签——远程接法下明确报错，见 §5.8 的阻断项。
4. 远程客户端只接受 https 或指向本机的 http，否则拒绝启动；不跟随重定向。
5. 读不出人的文档时记用量报错，不记成「没有组织」。
6. 拒绝表枚举服务端注册的全部路径（只豁免 `/healthz`、`/version`），补 audience / issuer / 没带声明头；日志扫描补失败路径。

**第二轮审查（③c 的 PR 里已修）**：

- A（高）`LeaseForMachine` 的 `Sub` 为空会租出所有人的账号：主体在声明里的路由（`MintPass`、`Preflight`、`LeaseForMachine`）声明的 `Sub` 为空一律 403 `claims_subject`，全范围也一样，`policies:["c:<caller>"]` 不算主体（`TestEmptySubjectClaims`）。内嵌接法下这条调用只有 `api/fleet_creds.go` 一处，`Sub` 来自 `principalForLease`，拿不到人时在调用之前就答 403；成功的路径都有非空的人。所以内嵌没有合法的空主体调用，行为不变。
- B（中）`/v1/gw/select/fallback`：开关、上限、Bedrock profile 从核心存的推送设置读，试用标记从推送的人的文档读，通行证按核心库里那一行、用核心的时钟验（`fallbackCaller`、`passLive`）；调用方传的 `BedrockCaller` 和 `now` 不用（`TestBackdatedNow`）。
- C（中）凡是参数里有 `now` 的路由，服务端一律换成核心自己的时钟，不靠名单；哪个参数是 `now` 由 `credgate.go` 里的参数名决定，`TestNowArguments` 读源码对照（窗口起点、读数时间这类不是 `now` 的列在 `notNow`）。`TestBackdatedNow` 用倒填的 `now` 打 `Resolve`、`Rebind`、fallback。
- D、E、F（低）：按结构性改法只给全范围，对窄调用方关掉；全范围本身不查，记在 §5.8。
- 任务执行器 / 服务运行的通行证：远程接法下明确报错，不再悄悄返回空串，列为 §5.8 的阻断项。
- 文档里 hub 的主体对齐成四条；`caller add --full-range`（`TestCredgateCallerFullRange`）。
- `TestLogsCarryNoSecretsOnFailure` 也扫标准 `log` 的输出。

**内嵌时 `remote` 字段**：`/v1/fleet/credentials` 的 `put` 在内嵌接法下照旧忽略 secret 里的 `remote` 对象（③c 之前它是未知字段），凭据照存；远程核心（`credgate serve`，以及经 hub 转过去的 `put`）认这种来源（§6.1），URL 受上面第 4 条约束。

**核心不应答**：传输失败和关口拒绝都是 `*Unavailable`（`Is` `ErrUnavailable` 和 `ErrRefreshUnavailable`，`As` 503 `credgate_unavailable`）；hub 路由的意外错误经 `credInternal` 答 503 而不是 500；`VerifyPass` 答 `credgate_unavailable` 而不是 revoked；`Locked` 断开时保持上次的值；只有幂等路由重试（BREAK-IT `credgate-down`）。日志、错误、事件里不出现 key、token、声明（`TestLogsCarryNoSecrets`）。

**留给 P2 的**（④ 之后）：

- ~~浏览器登录导入（`ImportBrowser`）和个人订阅的登录收尾~~：P2b 做了，§2.16 的 `LoginStart` / `LoginFinish` / `ImportToken`（和 `PutChecked`）由核心做，见 §5.8。`ImportBrowser` 本身仍不过线（它带回调），远程 hub 不再调它。
- 转发机的 `/v1/relay/check` 在核心上；`REFRESH_VIA=relay` 在远程核心上（现在拒绝启动）。
- ~~hub 自己读池订阅额度（`CCQUOTA_FLEET_HUB_QUOTA`）在远程接法下~~：P2b 做了，核心读（`CCQUOTA_CREDGATE_QUOTA=direct`），hub 从事件归档（`CCQUOTA_FLEET_HUB_QUOTA=core`），§5.6 末尾。核心上的 `relay` 读法跟 `/v1/relay/check` 一起留着。
- 套餐额度（`applyTmPlan`）没有翻译进预算文档。
- 用量行的 repo / issue 盖戳（声明带 `task`）。
- 旧（非远程）模式下未知服务主体的预算主体。
- 守卫 (b) 组剩下的：hub 自己的任务执行器 / 服务运行通行证行（svc_runner.go、task_runner.go；⑤a 之后只剩内嵌那一条路，见 ⑤a 实现记录），和 `Server.Vault` 字段本身（④ 实现记录）。**不挡打开远程**（#5917 核过代码）：远程接法下两种通行证都由核心签、行在核心的库里，结束时由核心吊销，hub 不写、不读、不签——服务运行在 `api/svc_runner.go` 的 `s.CredRemote != nil` 分支走 `s.cred().MintPass`，结束走 `hubPassEndRemote`（`api/cred_remote.go`：核心的 `RevokePass` + `ForgetPass`）；任务执行器 `runnerPass` 在远程时直接转 `runnerPassRemote`（`MintPass`），`runnerPassEnd` 转 `hubPassEndRemote`。两个文件里各 3 处 hub 的 `Store` 调用（`AddSessionCred`、`RevokeSessionCred`、`SessionCredByID`）都在这些分支返回之后、或 `else` 里，只有内嵌走得到；内嵌本来就由 hub 管这些行，留着是因为它和 `MintPass` 不逐字节一样（⑤a 实现记录）。测试：`TestRemoteHubPass`（远程下任务执行器和服务运行的通行证行在核心的库、hub 的表里没有，结束后在核心是 revoked）、`TestRemoteSvcPassMintFails`；守卫的计数在 `api/cred_core_guard_test.go`（两个文件各 `Store: 3`，旁边写着「EMBEDDED」）。剩下的这一项是内嵌那条路的清理，不是远程的缺口。
- ~~hub 自己封存的旧密文从保险箱 key 迁到 `CCQUOTA_FLEET_HUB_SEAL_KEY`（④ 只留了接口，§8 第 8 条）~~：P2a 做了（`ccquota credgate reseal-hub`，§7「P2a 重新封存 hub 自己的密文」）。
- `svc_creds.go`、`svc_pass.go` 的删除（P2，§6）。
- 远程来源的「暂停」文案。
- 端点、pod、组织变化的即时推送（现在靠 30 秒对账）。
- ~~远程核心库的导回工具（回滚用）~~：P2a 做了（`ccquota credgate migrate --back`，§7「P2a 数据搬运和导回」）。
- ~~任务执行器与服务运行的通行证由核心签发~~：⑤a 做了（远程接法下走核心的 `MintPass`）。
- §5.8「打开远程接法之前必须做完」整节。

### ④ 同一套测试跑两种接法

**改哪些文件**：

- `hub/credgate/coretest/`：`Run(t, func(t) credgate.Core)`。
- 覆盖 `Core` 的每个方法，以及每一种失败：
  - 关闭、锁住
  - 需要重新登录、续期不可用
  - 预算超
  - 吊销、重放
  - 撤回、暂停
  - 会话绑定的比较后交换
- 一份以 `Embed`（sqlite 存储）跑，一份以 `Remote`（`httptest` 起核心服务端）跑。

**验收**：

- 两份同样的断言全绿，tokenledger CI 默认跑。
- 守卫名单 (b) 组清空（hub 读核心的数据全改成走接口），(c) 组清空（hub 有了自己的封存钥匙）。（结果：(b) 留 3 个文件、原因见实现记录；(c) 清空。）

**回滚**：

- 只加测试，不影响运行时。

#### ④ 实现记录

开关仍是 `CCQUOTA_FLEET_CREDGATE_URL`，默认关。内嵌接法下只有守卫 (b)、(c) 两组的改动碰到运行路径，每处都是「换一个门、背后是同一个调用」，见下。

**共用测试**（`hub/credgate/coretest/`）：`Run(t, factory)` 把 `Core` 的 97 个方法全部调一遍（`record_gen.go` 是从接口反射生成的记录器，`TestRecorderGenerated` 守着它和接口一致；跑完有一个方法没被调到就红，`TestGuardSeesUncalled` 证明这条守卫会红），并逐条走每种失败：关闭（没有保险箱、没有通行证钥匙的核心）、锁住、需要重新登录（provider 拒绝续期、读额度时打上的标记）、续期不可用、预算超（`EvalBudgets` 和推送的预算文档下的 `Resolve`）、吊销（通行证、人和机器、按端点）、重放（浏览器登录的一次性 state）、撤回（借来的来源被上游收回）、暂停（自己暂停的订阅退出选号）、会话绑定的比较后交换（两次 429 只挪一次）。

- `coretest.Embedded`：内嵌核心，就是核心服务端每条路由调的那个（`server.(*Server).Core(cl)`），sqlite 存储；带声明的四个方法按调用的声明重建。`coretest.Remote`：同一个服务端挂在 `httptest` 上，`Remote` 以全范围调用方去打。两边共用一个固定的时钟。
- `api/credgate_coretest_test.go` 把两份各跑一遍再 `Compare`：每一步的答复规范化成 JSON（随机值——通行证 id、token、jti——按出现顺序换成占位），两份逐行相等。放在 `hub/api` 里，所以 tokenledger CI 的 Postgres 一路（`CCQUOTA_DB_URL`）也跑。
- **已知差别**写死在 `coretest/known.go`，一处一行、带出处；名单上的一步不再有差别、或者没有哪一步走到它，都红：

| 步骤 | 出处 | 差别 |
|---|---|---|
| `bedrock.fallback` | §7 ③c 第二轮审查 B；④ 第三轮 | 远程读核心自己的推送设置、验代理送来的通行证；内嵌用调用方的 `BedrockCaller` |
| `import-browser` | §7 ③c「留给 P2 的」浏览器登录导入 | 远程答 `ErrRemoteUnsupported` |
| `fail.off.on` | §5.1 第 1 条；本节「关闭的核心」 | 配了核心就是开着的（`Remote.On` 为 true） |
| `fail.off.can-refresh`、`fail.off.locked`、`fail.off.lease`、`fail.off.put` | 本节「关闭的核心」 | 内嵌读空保险箱（hub 先问 `On()`，从不这样调）；远程答 `vault_off`，`Locked` 读成「锁住 · no key」 |
| `now.parse-future` | §7 ③c 第二轮审查 C | 远程把调用方的 `now` 换成核心的时钟 |
| `sign.unrecorded` | §7 ③c 安全审查第 3 条 | 远程只签库里有那一行的通行证（403 `pass_unsignable`） |

**关闭的核心**：内嵌时保险箱为空，`On()` 为 false，hub 在调任何保险箱方法之前都先问它；这些方法本身会读空指针。远程核心没有保险箱时，凡是直接交给保险箱的方法（`vaultRoutes`，19 条）一律答 503 `vault_off`；更深处碰到空保险箱的（例如租约里的一次 lease），只在没有保险箱时由 `call` 里的 recover 兜成同一个 `vault_off`，不再断开连接。`TestVaultOffAnswered` 对每条路由用零值参数打一遍。

**共用测试找到并修掉的（都只在远程这边）**：

1. 没有保险箱的核心，除了 `Locked` 和三条租约，其余直接读保险箱的方法（`CanRefresh`、`Put`、身份、套餐……）都会 panic，hub 看到的是连接断开。改成见上；`Remote.Locked` 把 `vault_off` 读成锁住，而不是「没锁」。
2. 方法带错误返回时，其余返回值不过线（`Refresh` 失败时交回调用方给的 secret）。现在随错误一起过线，和进程内一致。
3. 新加的四条账本读（`since`/`until` 是窗口，不是 `now`）曾被服务端按「最后一个时间参数」换成核心时钟——加进 `notNow`。

**第三轮审查留下的几条**（⑤ 的 (4/5) 提交，只在核心服务端 / 远程客户端）：`/v1/gw/select/fallback` 收通行证 token、用核心时钟 `VerifyPass` 验（provider、人和机器的吊销、服务 key 是否还在），不再按行判；核心没有保险箱时答 `vault_off`；`Locked` 对非全范围调用方只给固定的词；补了第四种主体模式的调用方、只有 `pass:mint` 没有 `pass:self` 的窄调用方、全目录的 `Handle` 计数、必跑的 fallback 日志扫描和加锁的日志 buffer；`Core.SignPass` 返回 `(string, error)`，签不出就是错误，调用点各自处理。

**守卫 (b) 组**（hub 直接读写核心的表）：21 个文件 → 3 个（`Store` 35 处 + `Vault` 1 处 → `Store` 6 处 + `Vault` 1 处）。

| 文件 | 改前读什么 | 改后经哪个接口 | 为什么等价 |
|---|---|---|---|
| admin_emergency.go | `Store.Revoke`、`Store.AddCredAudit` | `Core.Revoke`、`Core.Audit` | 内嵌的方法体就是这两个 store 调用，同一个 `*store.Store`（`cred()` 交的是 `StoreOf(s.Store)`，建核心不查库） |
| admin_orgs.go | `Store.Credential`、`Store.AddCredAudit`、`Store.PoolUsageFor` | `Core.Source`、`Core.Audit`、`Core.UsageFor`（新） | 同上；`UsageFor` 的方法体是 `PoolUsageFor` |
| admin_pages.go | `Store.CredAuditLog` | `Core.AuditLog` | 同上 |
| admin_people.go | `Store.SessionCreds`、`Store.SessionBinds` | `Core.Passes`、`Core.SessionBinds`（新） | 同上 |
| admin_usage.go | `Store.PoolUsageBySource` | `Core.UsageBySource`（新） | 同上 |
| admin_views.go | `Store.Credentials` | `Core.ListSources` | 同上 |
| console_ticket.go | `Store.RevokedFor` | `Core.Revoked` | 同上 |
| fleet.go | `Store.PoolUsageByWorker` | `Core.UsageByWorker`（新） | 同上 |
| fleet_cred_policy.go | `Store.Credentials` ×3、`Store.RevokedFor`、`Store.AddCredAudit` | `Core.ListSources`、`Core.Revoked`、`Core.Audit` | 同上 |
| fleet_node_agents.go | `Store.Credentials` | `Core.ListSources` | 同上 |
| fleet_node_revoke.go | `Store.SessionCreds` | `Core.Passes` | 同上 |
| fleet_pool_usage_silent.go | `Store.PoolUsageLastAt` | `Core.UsageLastAt`（新） | 同上 |
| fleet_recycle.go | `Store.RevokeEndpointSessionCreds`、`Store.LiveEndpointSessionCreds` | `Core.RevokeEndpointPasses`、`Core.LiveEndpointPasses`（新） | 同上；远程的 `RevokeEndpointPasses` 就是原来的 `passes/revoke-endpoint` 路由 |
| fleet_trial_cred.go | `Store.AddCredAudit` | `Core.Audit` | 同上 |
| fleet_trial_sources.go | `Store.Credentials`、`Store.SetCredentialSource` | `Core.ListSources`、`Core.SetSourceClass` | 同上 |
| fleet_trial_spend.go | `Store.Credentials`、`Store.PoolUsageFor` | `Core.ListSources`、`Core.UsageFor` | 同上 |
| me_quota.go | `Store.Credentials` | `Core.ListSources` | 同上 |
| me_usage.go | `Store.PersonUsageSince` | `Core.PersonUsage` | 同上 |

都不在事务里（读写的都是 `s.Store`，不是 `tx`），查询次数和事务边界不变。新加的 7 个 `Core` 方法（`hubreads.go`）在远程是 `ledger/for`、`ledger/by-source`、`ledger/by-worker`、`ledger/last-at`（`ledger:read`）、`binds/list`、`passes/live-endpoint`（`pass:mint`），默认只给全范围、不在窄名单上；拒绝表 `TestDenyMatrix` 写了这几条路径。

**留在 (b) 组的**，原因写在名单旁：

- server.go：`Server.Vault` 字段本身（类型写的是 `credgate.Vault`）——它就是内嵌核心的保险箱，`cred()` 交给 `EmbedWith`；远程时为空。
- svc_runner.go、task_runner.go（各 3 处）：hub 自己写、回读、吊销任务执行器和服务运行的通行证行（`AddSessionCred`、`SessionCredByID`、`RevokeSessionCred`）。把「写一行原始通行证」做成 `Core` 方法，调用方就能登记任意一行、再让核心签——绕过 `MintPass` 的吊销和机器检查，是新洞。出路是 §5.8 阻断项里的「走 `MintPass`，带租户」，留给 P2。

**守卫 (c) 组**（hub 自己的封存借保险箱的 key）：5 个文件、`Vault` 20 处 → 0。新包 `hub/hubseal`（`Sealer` = `SealPerson` / `OpenPerson`；`New(key)` 就是保险箱的个人封存，同一套派生和格式），hub 只经 `Server.hubSeal()`（cred_core.go）拿：

| 文件 | 改前 | 改后 | 为什么等价 |
|---|---|---|---|
| chat_mirror.go、chat_view.go、fleet_schedule_delivery.go、fleet_trial_livepage.go、fleet_try_slot.go | `s.Vault == nil` / `!= nil`、`s.Vault.SealPerson` / `OpenPerson` | `s.hubSeal() == nil` / `!= nil`、`s.hubSeal().…` | 内嵌时 `hubSeal()` 返回的就是 `s.Vault`（为空时返回 nil 接口）：同一个对象、同一把 key、同样的密文，已有密文照常能解，不迁移（`TestHubSealEmbeddedIsTheVault`） |

远程接法下 `hubSeal()` 只返回 `Server.HubSeal`，来自新变量 `CCQUOTA_FLEET_HUB_SEAL_KEY[_FILE]`（32 字节 base64，只在设了 `_URL` 时读；不设则这些功能关闭），登记在 `conf/fleet.conf.reference` 和 FLEET-HUB.md。保险箱 key 封的旧密文在 hub 自己的 key 下打不开——从一把迁到另一把是 P2 的事（§8 第 8 条）；P2a 的 `ccquota credgate reseal-hub` 做这一步（§7「P2a 重新封存 hub 自己的密文」）。

**§5.8**：这一步没有整条关掉的条目。「错误原文过线」里 `Locked` 的锁原因对窄调用方已换成固定的词，其余（`EncodeError`、`coreRefuse`、回调、`hub error: …`）原样留在 §5.8。

#### ⑤a 实现记录

⑤ 的上半：§5.8 里「谁能调什么」的五条（阻断项、全范围、窄调用方读预算、代理回调、`Caller.Budgets` / `Fallback`）。开关仍是 `CCQUOTA_FLEET_CREDGATE_URL`，默认关；远程接法只在测试里接。

**内嵌接法不变**：

- 任务执行器 / 服务运行的通行证：内嵌那条路**没动**。它和 `MintPass` 不逐字节一样——`MintPass` 多查人和机器的吊销、机器名单，服务运行的 spec 在签之前就已花掉，过期时间的截断也不同——所以留着原来的写行 / 回读 / 吊销，svc_runner.go、task_runner.go 留在守卫 (b) 组（各 `Store` 3 处，计数不变），名单旁写了原因。只有设了开关（`s.CredRemote != nil`）才走新的远程分支。
- `MintPass`（`credgate/pass.go`）新认声明里的 `Svc` / `Tenant` / `Run`，并拒绝它们自相矛盾（`Svc` 不等于 `Sub`，或有租户 / 运行却没有服务，400 `invalid_argument`）。内嵌接法下唯一的调用点（`fleet_session_cred.go`）三者都不设，走的还是原来那几行。
- 代理的签名、`EvalBudgets` 的窄检查、调用方的自有上限都只在核心服务端（`credgate/server`、`pushedHub`）；内嵌的 hub 用 `credHub`，不经过它们。代理那边不设三个新变量就不签（`TestCoreSignerOffByDefault`）。
- `credgate serve` 的警告、`caller add` / `key mint` 的新标志只在核心的命令行上。
- 库表不动、没有迁移：`credgate_callers` 的 fallback 列留着，写空串、读出来丢掉。
- hub 自己的路由一条没改；`coretest/known.go` 的已知差别不变。

**短名单新加的路由**（`narrowRoutes`；`TestNarrowCallerRefused` 里写死的名单同步加了这五条）：

| 路由 | scope | 参数 | 怎么限在调用方自己 | 时钟、开关 | 返回 |
|---|---|---|---|---|---|
| `POST /v1/gw/budgets/state`（`EvalBudgets`） | `budget:read` | `docs`（≤ 64 份、每份 ≤ 16 条规则）、`now` | `ownBudgetDocs`：主体只能是 `svc:<调用方 id>` 或 `svc:<id>/<记录上的租户>`（去空格、不认 `*`）；每条规则 `meter.ledger = svc`、`meter.id = svc:<id>`、`meter.tenant` 为空或在记录上；有一份不合，整次 403 `not_own`，不交部分结果 | `now` 换成核心的时钟；不读调用方给的开关 | `[]BudgetEval`（各规则的用量、上限、是否超、复位时间） |
| `POST /v1/fleet/credproxy/resolve` | `proxy` | `{cred, provider}` | 人和会话从核心验过的通行证里来（核心的通行证钥匙、核心库里那一行、吊销） | 核心的时钟；策略、预算是核心存的推送文档 | 这个会话的一份凭据，或拒绝 |
| `POST /v1/fleet/credproxy/rebind` | `proxy` | `{cred, provider, owner, account, credential_id}` | 同上；只挪这张通行证那个会话的绑定，挑的是这个人能用的账号 | 同上 | 新绑的凭据，或拒绝 |
| `POST /v1/fleet/credproxy/fallback` | `proxy` | `{cred, provider, model}` | 同上 | 核心的时钟；Bedrock 开关、上限、profile 读核心存的推送设置，调用方的不用 | 兜底凭据，或拒绝 |
| `POST /v1/fleet/credproxy/usage` | `proxy` | `{cred, provider, 用量…}` | 同上；点名别的人或别的会话 403；行记到通行证的人和会话 | 核心的时钟 | 预算状态 |

四条回调原先就在核心上，只开给全范围；⑤a 把它们开给 `proxy` 范围的窄调用方，并加上声明（§5.4）。同时 `proxy` 范围从六条校验路由（`Locked`、`PassOn`、`PassPub`、`PassPubPrev`、`ParsePass`、`VerifyPass`，`scVerify`）上拿掉：代理只需要那四条回调，一把 `proxy` key 在 `/v1/gw/` 上什么都调不到。

**自查**（窄 key 在新路由上能不能碰到别人的凭据、通行证、用量、文档）：

- 空主体：`EvalBudgets` 的空主体 403（`TestNarrowEvalBudgets`「an empty subject」）；回调里没有主体参数，人只从通行证来。
- `c:<自己>`：`EvalBudgets` 403（「c:<itself>」）。调用方自己的 `c:` 不是预算主体。
- 倒填的时间：`EvalBudgets` 用核心的时钟——调用方的 `now` 早 10 小时、晚 10 小时，读到的用量都一样（测试里把时钟替换去掉就红）；回调本来就用核心的时钟（③c 审查 C）。
- 调用方给的开关和上限：`EvalBudgets` 的上限是调用方自己文档里的，只能拿来读自己的用量；规则数和文档数有上限。回调不认调用方的开关。服务的自有上限在调用方记录上，只有核心管理员能写。
- 按 id 查而不查归属：`EvalBudgets` 不按 id 查；回调只认通行证（签名 + 核心库里那一行）。远程的任务执行器 / 服务运行通行证由 hub（全范围）签，吊销用的 id 是核心刚交回给 hub 的。

**测试**：`TestRemoteHubPass`、`TestRemoteHubPassRefused`、coretest `hubpass.*`（签、验、端点、吊销、两种 svc 的矛盾、过期，两种接法比对）；`TestProxyCallbackGates`、`TestProxyKeyAndOnePass`、`TestProxySignerInterop`、`TestCoreSignerOffByDefault` / `Signs` / `Env`；`TestCredgateSecondFullRange`；`TestNarrowEvalBudgets`；`TestCallerOwnCeiling`、`TestCredgateKeyNeedsBudget`。BREAK-IT：`credgate-remote-hub-pass`、`credgate-proxy-key-leaked`、`credgate-narrow-reads-other`。

**独立审查**（两份，只读代码，对着 ⑤a 的代码提交）：开关不设时没有行为变化（hub 和代理都是）；授权模型没有严重和高危。本 PR 里修的（都只在核心的命令行、服务端和测试，内嵌不变）：

1. （中）`pass:self` 的上限只在 `key mint` 时把关，而 `caller add` 整行覆盖：对已有的 `pass:self` 调用方再跑一次不带 `--budgets` 的 `caller add`，上限被抹掉、key 还活着；给已有 key 的调用方加上 `pass:self` 也一样。现在 `caller add` 对 `pass:self` 也要 `--budgets` 或 `--no-budget`；已存在的 id 不加 `--replace` 就拒绝，`--replace` 逐条列出改了的字段（`TestCredgateCallerReAdd`）。
2. （低）`--subjects 'p:*,svc:*,m:*,org:*'`（或超集）不带 `--full-range` 也能写出全范围的行；`caller enable` 第二个全范围调用方不查。现在两处都按最终的主体列表判断（`server.IsFullRange`，`TestCredgateFullRangeBySubjects`）。
3. （低）调用方记录上的上限在 resolve 上读不出时放行。现在读不出或格式坏，签发、resolve、兜底一律当超限（hub 推来的文档读失败时 resolve 放行那条不动，和内嵌一致）；`caller add` 限制 id 的字符集，服务端遇到不合规 id 的记录拒绝、不再跳过（`TestCallerOwnCeiling` 每个用例走签发、resolve、兜底三条路，`TestCredgateCallerIDCharset`）。
4. 测试：`TestDenyMatrix` 和 `TestNarrowCallerRefused` 的回调行逐条写明状态码和 code，不再「401 或 403」；`TestProxyKeyAndOnePass` 的兜底必须真的批下来、rebind 带上 credential_id 跑到标记那一段；store 测试钉住 fallback 列写空串、旧值被忽略。

写进 §5.8 留给 ⑤b 的：用量回调收过期、吊销的通行证且数量和账号取自请求体（新条目）；`fallback` 交出池子的 AWS 密钥对、`rebind` 先标到限后核对绑定（§5.4 的例外，`resolve.go` 本步不改）；「错误原文过线」和「重放缓存」两条现在也够得着窄的代理调用方。

**留给 ⑤b 的**：§5.8 还剩的几条（用量回调的迟到与来源、重放缓存落库、错误原文过线、认证之前的开销、「其它」四条、预算读失败放行），和 ④ 审查留下的低危项——⑤b 做完，见下。

#### ⑤b 实现记录

⑤ 的下半：§5.8 剩下的条目（重放缓存、错误原文、用量回调、换号顺序、认证之前的开销、「其它」四条、预算读失败）和 ④ 审查留下的低危项。一项一个提交。开关仍是 `CCQUOTA_FLEET_CREDGATE_URL`，默认关；远程接法只在测试里接。

**内嵌接法不变**：改动只在核心的服务端（`credgate/server`）、核心的命令行（`cmd/ccquota/credgate.go`）、hub 远程分支里的启动检查（`hubseal`、`cmd/ccquota/hub.go` 只在 `rem != nil` 时走的那几行），和一处内嵌的 `api/svc_pass.go`（见下）。`credgate/resolve.go` 没改；`credgate/wire.go` 的 `EncodeError` 只有远程的服务端用。存储只加了一张新表（`credgate_seen`：一句 `CREATE TABLE IF NOT EXISTS`、一句它自己的 `until` 索引）和两个只核心用的读法（`CredgateCallerKeyDigests`、`CredgateSeenCounts`）；内嵌的 hub 不读也不写这张表，合并后自动部署时建出来是空的。

| 项 | 怎么关的 | 测试 | BREAK-IT |
|---|---|---|---|
| 1 重放缓存落库 | `credgate_seen`，单键插入；每个调用方一份份额，在内存里计数（审查 3）；库读不了就拒，只由 `serve` 清 | `TestReplay*`、`TestCredgateSeen*` | `credgate-replay-restart` |
| 2 错误原文不过线 | 存储、令牌端点、锁原因在核心入口各包一层；过线只有码 + 固定文字 + ref | `TestErrorTextStaysOnCore`、`TestScrubbedStoreGenerated`、`TestLockedReasonNarrow` | `credgate-error-text-wire` |
| 3 用量回调 | 过期、吊销各有 `UsageGrace` 的宽限（审查 1）、账号必须在这个 provider 下绑过、`bedrock` 必须批过、每字段上限 | `TestUsage*` | `credgate-usage-callback-abuse` |
| 4 换号顺序 | 核心的 rebind 回调先查绑定，不对 409 `rebind_not_bound`，`resolve.go` 不改 | `TestProxyRebindNotBound`、`TestProxyKeyAndOnePass` | `credgate-proxy-key-leaked`（锚点随之改） |
| 5 认证之前的开销 | key → 读体 → 声明；库里有的 key 不碰限速（内存里的摘要集合，审查 2），编的按地址或前缀限速 | `TestKeyBeforeBody`、`TestUnknownKeyFlood`、`TestRealKeyThroughFlood`、`TestSourceTableFull`、`TestKeyLimiterBounded` | `credgate-unknown-key-flood` |
| 6 其它四条 | `--trusted-proxy` / `--proxy-header` / unix socket；`/version` 要 key；`caller rotate/enable/disable/set`；拨号时的地址检查 + `--remote-allow` | `TestCredgateListenPlan`、`TestTLSForwarded`、`TestVersionNeedsKey`、`TestCredgateCallerOneField`、`TestDialGuard` | — |
| 7 预算读失败放行 | 已定：保持，两种接法一致 | `TestBudgetReadFailureAtCallSites`、coretest `fail.budget.*` | — |
| 8 ④ 的低危项 | 见下 | 见下 | — |

**④ 审查留下的低危项**：

- `call` 的 `recover` 不再把一切 panic 都当「保险箱关着」：读空保险箱的路由在调用之前就答 `vault_off`（`vaultRoutes` 补上 `Peak`、`MintRelayPass2`——把无保险箱核心的每条路由都打一遍找出来的）；别的 panic 带着栈记进日志、答 500 `internal` + ref（代理回调也一样），不断连接。`TestVaultOffAnswered` 现在要求名单完整：无保险箱的核心只有在「同样的参数在有保险箱的核心上也 panic」时才许答 500（目前是 `CodexSelect`、`FileLimits` 拿全零参数时，参数的错，不是保险箱的）；`TestPanicAnswered`。
- `encodeOut`：只有 `Refresh` 的结果和错误一起过线（`resultsWithErr`），别的方法出错只回错误；`TestResultsBesideErrorOnlyRefresh` 钉住。coretest 两边的结论不变。
- 兜底：核心没有这个人的推送文档时拒绝（`FallbackNoPerson`；`TestFallbackVerifiesToken`、`TestProxyKeyAndOnePass`）。
- 路由计数：任何接收者的 `.Handle(` / `.HandleFunc(` 都数，包里恰好一个 `NewServeMux(`（`TestDenyMatrix`）。
- hubseal（只在远程接法下读）：全零的 key 拒绝；hub 自己也持有保险箱 key 时，两把一样就启动拒绝（用一个探针封了再用保险箱开，不比 key 本身；`TestLoad`、`TestSameAs`）。按检查单保险箱 key 只在核心上，hub 这一侧就比不出来——那一步由核心核对（`seal-probe` / `seal-check`，审查 4）。`seal-check` 等保险箱解封（KMS 的在后台解，`--wait` 默认 30 秒），还锁着就退出码 1、说「没比成」，不当成「不一样」；旧 key（`CCQUOTA_FLEET_CRED_KEY(_FILE)`）还和 KMS 一起设着的，也拿它比一次（核对改正）。
- `api/svc_pass.go` 两处「ok」审计挪到签名之后（见下）。
- `LiveEndpointPasses`：核心把调用方的截止时间按它的 `now` 和核心时钟的差挪到核心的时钟上；`api/fleet_recycle.go` 和内嵌不变（`TestLiveEndpointPassesCoreClock`）。

**`api/svc_pass.go`（唯一动到的内嵌文件）**：

| 处 | 改前 | 改后 | 为什么等价 |
|---|---|---|---|
| `handleSvcPassIssue`（约 195 行）、`handleSvcPassRenew`（约 276 行） | 先 `svcAudit(…, "ok", …, now)`，再 `signSessionPass`，签不出答 500 | 先 `signSessionPass`，签出来再 `svcAudit(…, "ok", …, now)` | 内嵌的 `SignPass` 是纯签名（`credgate/pass.go`：`return e.signPass(c), nil`），不写库、从不出错；审计的时间是显式传进去的 `now`，两步之间没有别的写入。所以成功路径的审计行和回答逐字节一样；只有远程核心拒签时不同——不再留下一条「ok」 |

**coretest 的已知差别**：加一条 `fail.locked.state`（锁原因：内嵌是 KMS 的原话，远程是固定的词 + ref）。错误的比较从原文换成调用方读到的词（`credgate.PublicWord`），ref 归一成 `(ref <ref>)`。

**新变量**（都只在核心的命令行上，登记在 `conf/fleet.conf.reference`）：`CCQUOTA_CREDGATE_REPLAY_MAX`、`CCQUOTA_CREDGATE_TRUSTED_PROXIES`、`CCQUOTA_CREDGATE_PROXY_HEADER`、`CCQUOTA_CREDGATE_REMOTE_ALLOW`；`CCQUOTA_CREDGATE_BEHIND_TLS` 的意思收紧（不在本机时要配 `TRUSTED_PROXIES`）。

**仍然成立、照写的**（不是 §5.8 的条目）：

- `fallback` 交出池子的 AWS 密钥对（§5.4 例外，和经 hub 一样）。
- 同一会话两个 429 几乎同时到时，第二个 rebind 被拒，那个请求回原来的 429（§5.4）。
- 真 key 不受限速，编的 key 按来源地址（前缀谁都没有）或按前缀（真前缀配编的密钥）限速。一把刚在别的进程里签出、而它的来源地址正被洪水占满的 key，最多等一个摘要的重读（≤ 1 秒，`KeyKnownMinGap`）。在受信代理后面按代理追加的 `X-Forwarded-For` 的最后一跳计地址；代理没覆盖这个头时，按代理自己的地址算（检查单第 3 步）。
- 多个核心副本共用一个库时，每个调用方的重放份额每分钟按库重新对齐一次，两次之间各自计数，最多超到「副本数 × 上限」。

##### 第一次在内部环境打开远程接法

只在一套内部环境里做，按顺序；每一步不对就停在那一步，照最后的「回到内嵌」退回。

**一台在用的 hub 照 [CREDGATE-CUTOVER.md](CREDGATE-CUTOVER.md) 切**（P2a）。它按这里的步号对齐：A0 是第 1–5 步加第 7 步的 seal-probe / seal-check；A1 是第 6 步在 hub 照常服务时先跑的那一遍；A2 是窗口——停 hub，第 6 步再搬一遍增量，重新封存 hub 自己的密文，然后第 7、8 步；A3 是第 9 步加观察期；R1 / R2 是第 10 步。和这 10 步不同的地方有两处：

- 第 8 步要**紧接着**第 7 步全部做完。远程接法下 hub 不替代理转问核心，还指着 hub 的代理答 503（P2a 演练实测）。
- 第 10 步多出导回和重封回去两件事。


核心作为独立服务的 k8s 清单（Deployment / Service / PVC、示例覆盖层）和 hub、中心代理切到远程的配置清单在 [`deploy/k8s/credgate`](../../deploy/k8s/credgate/README.md)。

1. **核心的机器和库**：一台只有核心跑的机器（或容器；内部 hub 第一次切换时和 hub 同一台主机、各自的进程和库，见 [CREDGATE-CUTOVER.md](CREDGATE-CUTOVER.md)「第一次切内部 hub 时核心放哪」），一个新库（`CCQUOTA_CREDGATE_DB` 指向 SQLite 文件，或在核心自己的环境里设 `CCQUOTA_DB_URL` 用 Postgres）。不要和 hub 共用一个库。
2. **核心的密钥**（读法和 hub 一样，只放在核心的环境里）：保险箱 key（`CCQUOTA_FLEET_CRED_KMS_KEY_ID`，或 `CCQUOTA_FLEET_CRED_KEY[_FILE]`）、通行证 key（`CCQUOTA_FLEET_SESSION_CRED_KEY`，轮换期加 `_PREV`）、转发签名 key（如果用 fcp-h2）。`CCQUOTA_FLEET_OAUTH_REFRESH_VIA` 只能是 `direct` 或不设（§5.6）。池子额度由核心读：`CCQUOTA_CREDGATE_QUOTA=direct`（§5.6 末尾；不设就没有人读，额度页和 `pool.skip_pct` 没有读数）。
3. **核心的监听**：`CCQUOTA_CREDGATE_ID=<核心 id>`；`CCQUOTA_CREDGATE_LISTEN` 是本机地址或 `unix:/path`，或者是对外地址加 `--tls-cert/--tls-key`，或者 `CCQUOTA_CREDGATE_BEHIND_TLS=1` + `CCQUOTA_CREDGATE_TRUSTED_PROXIES=<代理的 CIDR>`（代理设的头默认 `X-Forwarded-Proto`）。用前置的 TLS 代理时，代理必须**覆盖**（不是透传、不是追加到客户端带来的那份后面）`X-Forwarded-Proto`（或 `CCQUOTA_CREDGATE_PROXY_HEADER` 指的头）和 `X-Forwarded-For`：核心只信它们的最后一跳，客户端自己写的那份会被当成 https / 当成来源地址。借别处的来源时，内网的出借方地址要列进 `CCQUOTA_CREDGATE_REMOTE_ALLOW`。
4. **起核心**：`ccquota credgate serve`。日志里应有 `core <id> listening on …`，没有「多个全范围调用方」的 WARNING。库是 `serve` 第一次启动时建的：第 5 步的 `caller` / `key` 命令要在它之后跑（之前跑答「start `ccquota credgate serve` once」）。核心的启动日志说「credgate: credential vault on — the sources are held and refreshed here; nodes lease them through the hub」（第一轮补验前是 hub 的旧话「nodes lease at /v1/node/credentials」）。
5. **调用方**（在核心机器上）：
   - hub：`ccquota credgate keygen --out <文件>`（标准输出最后一行是公钥）；`caller add --id hub --full-range --scopes pass:mint,lease,usage:write,proxy,relay,budget:read,budget:write,policy:write,ledger:read,sources:admin,events:read --public-key <公钥>`；`key mint --caller hub`（只显示一次）。`--scopes` 没有 `all` 的写法，要逐个列出。上面是除 `pass:self` 以外的 11 个：hub 用 `pass:mint` 签，用不到 `pass:self`；列了 `pass:self` 的调用方算「自己签自己的服务」，`caller add` 和 `key mint` 都要再加 `--no-budget`（或 `--budgets`），否则拒绝（P1 验收用的是全部 12 个加 `--no-budget`）。
   - 代理：同样 `keygen`；`caller add --id credproxy --scopes proxy --public-key <公钥>`；`key mint --caller credproxy`。
   - `caller list` 核对：全范围只有 hub 一个。
6. **数据搬进核心**：hub 库里保险箱相关的行搬进核心的库（来源 `fleet_credentials` 及其 key 行 `fleet_cred_key`、通行证 `fleet_session_creds`、绑定 `fleet_session_binds`、吊销 `fleet_cred_revocations`、账本 `pool_usage`、审计 `fleet_cred_audit`、读数 `limit_snapshots` / `quota_snapshots` / `fleet_credential_quota`、`fleet_codex_affinity`、`subscription_capacity_head`）。工具是 `ccquota credgate migrate --hub <hub 的库> --core <核心的库>`（先 `--dry-run`；规则、表和核对见 §7「P2a 数据搬运和导回」）。核心第一次启动之前就可以跑：目标库不存在时它建库，和 `serve` 第一次启动建的一样。
7. **hub**：在 hub 的环境里设 `CCQUOTA_FLEET_CREDGATE_URL`、`_KEY`（hub 的调用方 key）、`_CALLER=hub`、`_SIGN_KEY`（hub 的声明私钥）、`_ID=<核心 id>`、`CCQUOTA_FLEET_HUB_QUOTA=core`（原来的 `direct` / `relay` 在远程接法下拒绝启动；`_INTERVAL` 和核心的一样），以及 hub 自己的 `CCQUOTA_FLEET_HUB_SEAL_KEY`（新生成的 32 字节，不能是保险箱 key，也不能全零）。全零的 hub 会拒绝启动；和保险箱 key 一样的，只有 hub 自己也拿着保险箱 key 时才比得出来——按第 2 步保险箱 key 只在核心上，hub 比不出。所以起 hub 之前人工核对一次：在 hub 的机器上（hub 的环境）跑 `ccquota credgate seal-probe`，把打出来的一行（用 hub 的 key 封的一个固定的词，不含 key）拿到核心的机器上跑 `ccquota credgate seal-check --probe <那一行>`：答「不是保险箱的 key」（退出码 0）才往下走。退出码 1 有两种：说 hub 的 key 就是保险箱的（或旧 key）——换一把 hub 的 key；说「没比成」——保险箱在 `--wait`（默认 30 秒）内没解封，先查 KMS，再跑一次，不能当通过。**先起核心，再重启 hub**：hub 启动时就会推策略和预算。一台**在用的** hub（库里已经有聊天副本、活页 key、试用对话）在重启成远程之前，停着的时候在它原来的环境里（还拿着保险箱 key）加上新的 `CCQUOTA_FLEET_HUB_SEAL_KEY` 跑一次 `ccquota credgate reseal-hub`（先 `--dry-run`），否则这些在远程下全打不开（§7「P2a 重新封存 hub 自己的密文」）。
8. **代理**：`CCQUOTA_CREDPROXY_HUB_URL` 指向核心，`CCQUOTA_FLEET_CREDPROXY_TOKEN` 换成代理的 key，`CCQUOTA_CREDPROXY_CLAIMS_KEY`、`_CALLER=credproxy`、`_CORE_ID=<核心 id>`。三个变量都不设就还是指向 hub、只带 bearer（逐字节和今天一样）。
   - 远程接法下 hub 的启动日志说「the credential vault is the credential gateway core's … this hub holds no vault key」「session passes are the credential gateway core's … this hub holds no pass key」，和「the credential gateway core runs on its own at …」一起看（第一轮补验前说的是「credential vault off」「session passes are off」）。
   - hub 上改变推送文档的写入（名单、新机器加入、组织、成员上限、试用、付费……）不等核心：写入唤醒后台推送，通常几百毫秒内到核心；经 hub 的签发、续期、预检、租约之前先把它要判的文档推到当前，推不过去这次调用答 503 `credgate_unavailable`，写入不撤。设置、cred policy、machine policy 三条路径照 #5880：答 2xx 之前推，推不过去答 503 `credgate_push_failed` 并撤回。远程接法下 `/healthz` 多出 `credgate_push`（ok / behind）、`credgate_push_failures`（核心不可达连续几趟）、`credgate_push_refused`（核心拒了几份文档）、`credgate_push_behind_s`；核心不可达时后台推送从 1 秒起翻倍、最多 30 秒重试（退避期间的写入由结束退避的那一趟带上），连续失败打一行 WARNING 带次数，这之间核心按它最后收下的文档判；单个文档被拒不退避，键名进一行 WARNING。中心代理直接问核心，写入到核心收到之前按旧文档判。
   - 代理把 hub（核心）的每个回答缓存最多 30 秒（`--cache`），拒绝和「兜底关着」也一样：吊销一张通行证、改好名单、打开兜底，最多 30 秒后才在代理上生效（内嵌接法同一段代码，也一样）。核对时等够 30 秒再看。
9. **核对**：
   - 核心的 `/healthz` 答 200；带 hub 的 key 读 `/version` 有 id，不带没有。
   - **第一次打开之前必做：`credgate_push_refused` 的告警到位（M1 由 #5894 和 #5896 关掉：被拒的共用文档过了窗口，经 hub 的签发 / 续期 / 预检 / 租约 fail closed，已经签出的通行证在核心暂挂（resolve / 续期答可重试的 `credgate_stale`）——那都是挡人，告警要在它之前响）；**hub、核心和中心代理同一个版本**（老核心没有 `gw.HoldStale`，暂挂不生效，hub 每趟一行 WARNING；老核心把 hub 解除时带的负 ttl「多久以前看到收下」当成普通解除，会撤掉之后另一副本新声明的暂挂（#5900 L4 只在新核心上成立）；老核心对空正文不答 400 `args`；老中心代理把 `credgate_stale` 答成 403）；hub 的 `/healthz` 里推送的数接进监控并告警**（没接好就不打开）——代码只把它们写出来，没有任何东西替你盯：`credgate_push_failures` 大于 0（核心不可达，中心代理按旧文档判，服务运行停着）、`credgate_push_refused` 大于 0（有文档核心不收，键名在 hub 日志的 WARNING 里）、`credgate_push_behind_s` 超过 60（改动没推上去）。三个都在 `credgate_push: behind` 里，至少盯这一个；`credgate_push_refused_oldest_s` 接近窗口（`CCQUOTA_FLEET_CREDGATE_REFUSED_WINDOW`，默认 300）时，依赖那份文档的调用就要开始答 503 `refused_stale`。
     - **hub 的告警通道**（P2b）：告警领头的副本每 15 秒一拍（`CredPushAlertTick`，`api/cred_push_alerts.go`），起两条告警，主题都是 `core`，配了通知就推给管理员（同一种 30 分钟最多推一次，`fleet.alert.quiet_mins`）；详情只有数和时长，不带键名。
       - `credgate_push_refused`：有文档被核心拒满 **min(60 秒, 窗口 / 2)** 就起，一趟好的推送看到核心一份都不拒才撤；开着时详情跟着更新（几份、最老的被拒多久、窗口）。理由：拒收今天只在要人处理的情况下发生（空 key、key 超过 512 字节、版本超前、正文超过上限），一趟推送看到一次就够确定，不需要再等；但窗口要留给人：默认 5 分钟时告警在挡人之前 4 分钟，窗口设得再小也至少留一半。
       - `credgate_push_failing`：推送连续失败满 **2 分钟**（从最后一趟好的推送算；hub 启动后一趟都没好过的，从这个副本开始领头告警算），或最老的没推上去的改动等了 2 分钟，就起；一趟好的推送之后、没有改动等过 30 秒（`CredPushEvery`）才撤。理由：推送失败后从 1 秒起翻倍重试、最多 30 秒一次，核心重启、滚动部署一般几趟失败、几十秒内恢复，2 分钟不会为这个响；超过 2 分钟，核心一直按旧文档判、服务运行一直停着，要人看。改动等 2 分钟这一半管「核心在答、但这一趟总推不完」。
       - `credgate_push_ingress`（#5909 核对第一轮）：核心前面的入口或 WAF 对某些键答 4xx、不带核心的码（`credIngress`：核心连得上，这几个键核心根本看不到），满 2 分钟就起，点名这些键（最多 8 个，每个截到 120 字节；入口挡的是哪条规则只能按键去查），一趟好的推送才撤。原来这种情况每趟都算失败，2 分钟后报成 `credgate_push_failing`「连不上核心、去看核心的 /healthz」，两点都不对。现在只剩入口拒键时 `credgate_push_failing` 撤下、不起；它的详情多了 `cause`：`unreachable`（核心没回答）或 `hub`（hub 自己读库或翻译失败，文案让人查 hub 日志）。**入口的拒绝不进 `credgate_push_refused`**：那个只数核心自己拒的文档（#5900 H1 那一条：入口键不进「被拒」，也不起暂挂的钟）。入口键挡不挡新暂挂归 #5910 管，这个告警不依赖它。测试 `TestCredPushAlertIngress`。
       - 不在两趟失败的推送之间撤（#5909 核对第一轮）：推送都失败时（比如入口拒了别的键），一份被拒文档的记忆只算 30 秒（`credRefusedTTL`），正好等于推送最慢的重试间隔，计数可能短暂掉到 0、下一趟又回来，告警就会撤了又起。所以 `credgate_push_refused` 只在**一趟好的推送**看到核心什么都不拒时才撤。没有把 30 秒拉长：那份记忆也决定服务运行何时放行（`credRefusedFor`），拉长会让核心收下之后服务运行晚最多 30 秒才起（`TestSvcDispatchLearnsOtherReplicaRefusal`）。测试 `TestCredRefusedAlertHoldsAcrossFailedPasses`。
       - #5909 最后核对的低危（另一个小 PR）：推送还在失败、眼下一份都没拒时，开着的 `credgate_push_refused` 不再留着上次的份数和时长，详情改成 `settling`，文案「眼下没拒收，等一趟成功的推送确认后才关」（不新起）；`credgate_push_ingress` 在失败不再只是入口拒键时就撤（入口放行后核心又挂了，原来要等一趟好的推送才撤、和 `credgate_push_failing` 同时挂着）；`TestCredPushAlertEmbeddedNothing` 也查 `credgate_push_ingress`。#5912 核对的中危：入口拒键和核心超时一趟一趟交替时，这两条告警原来每 30 秒一开一关、每次开都推送管理员（入口的起点只在到达核心的趟里动）。现在加迟滞：推送器记下最后一趟只因入口失败、最后一趟别的失败的时间，以及各自之后又失败了几趟（好的一趟全清零）。入口告警要等**连续 3 趟**（`credPushAlertHoldPasses`）**且** 95 秒（`credPushAlertHold` = 3 × `CredPushEvery` + `credPushTimeout`）没有入口趟，才因「失败不再只是入口」撤；`credgate_push_failing` 同样要等 3 趟且 95 秒没有别的失败，才因「只剩入口」撤。第二轮核对指出光按时间不够：失败后退避到 30 秒、一趟本身最多 30 秒，严格交替时同一种失败约 65–70 秒（最慢 120 秒）才来一次，60 秒的 hold 每分钟左右仍开关一次；光按趟数也不够，快速重试几秒就数够。严格交替永远数不到 3 趟；交替时两条都开着，各一行。好的一趟照旧立刻撤。顺手：settling 之后又有拒收、还没过阈值时，详情按真实份数和时长改写。测试 `TestCredPushAlertsAlternatingFailures`（按生产的间隔交替——35 秒和 60 秒一趟——20 趟各一行，中间连着两趟入口也不撤，各自的失败停了 3 趟且 95 秒后才撤；旧的 60 秒 hold 在两种间隔下都红）、`TestCredPushAlertHoldByTime`（几秒一趟的快速重试数够了趟数也不撤），`TestCredRefusedAlertHoldsAcrossFailedPasses`。
       - 已知、不改（低危，只记）：拒收和入口键在领头副本上最多晚一趟推送看到（上面「多副本」）；告警开着时每 15 秒写一次详情（`UpdateFleetAlertDetail`，一行）；恢复时没有「已恢复」的推送消息，告警只是撤下（和别的告警一样，`GET /v1/fleet/fleet_alerts` 里看得到 `cleared_at`）。
       - 多副本：只在领 `alerts` 的副本判；每个副本的推送器从同一个库推同一批文档，领头那个自己的推送就看得到所有拒收和核心不可达。另一个副本上 ensure 看到、推送还没看到的拒收，最多晚一趟推送（30 秒）。
       - 内嵌接法什么都不读、什么都不起（`TestCredPushAlertEmbeddedNothing`）。测试：`TestCredPushAlertRefused`（真的核心自己拒）、`TestCredPushAlertFailing`（真的核心停掉、再起来）；BREAK-IT `credgate-push-refused-silent`。
       - 告警通道和 `/healthz` 的监控至少要有一个真能送到人；第一次打开之前验一次：在验收环境里让核心拒一份（池暂停的键超过 512 字节）、停一次核心超过 2 分钟，看告警到了管理员那里、恢复后撤了。
   - 核心在前置 TLS 代理后面时：绕过代理直接用明文 HTTP 打核心（任何 `/v1/gw/` 路径）答 403 `tls_not_forwarded`；经代理、自己带一个 `X-Forwarded-Proto: https` 的请求也只看代理写的那一份。`CCQUOTA_CREDGATE_TRUSTED_PROXIES` 只能是代理自己的地址：和调用方同一台机器、同一个网段时（比如都是 `127.0.0.1/32`），调用方自己写 `X-Forwarded-Proto: https` 绕过代理照样能进——这一条在一台机器上的验收环境里验不出，要在真的分开部署时再看一次。
   - 一个会话从头到尾：签通行证、resolve、换号（429）、兜底（如果开着）、报用量、超预算被拒、吊销后被拒。
   - 核心日志里每个拒绝一行、带码；hub 和代理的日志里没有核心那边错误的原文，只有 ref。（hub 每 5 秒读一次事件和账本，核心日志里每次两行 200；数拒绝时滤掉 `/v1/gw/events`、`/v1/gw/ledger`。）
   - 节点续期和核验自己会话的通行证（`/v1/fleet/session-cred/renew`、`/inspect`）答 200（P1 验收发现两条在远程接法下一直 403，BREAK-IT `credgate-remote-renew`）。
   - 用无效 key 连打几百次：先 401 再 429 `key_rate_limited`，hub 的请求不受影响；打的同时重启核心，hub 和代理的第一个请求照样过。
   - 重启核心后，重放一个刚用过的请求：401 `claims_replay`。
   - 一个会话的请求进行中吊销它的通行证：那次的用量照记（`pool_usage` 多一行，预算照计）。
   - 代理的审计里没有带错误的 `credproxy_usage` 行：上报不重试，有这样一行就是那次请求的用量没进账（核心那时拒了或答不了；内嵌也是这样）。
10. **回到内嵌**（任何一步出问题）：
    - 去掉 hub 的 `CCQUOTA_FLEET_CREDGATE_URL`（连同 `_KEY`、`_CALLER`、`_SIGN_KEY`、`_ID`）、代理的三个签名变量，把代理的 `CCQUOTA_CREDPROXY_HUB_URL` / token 指回 hub；先重启代理再重启 hub 都可以，hub 回到内嵌，读它自己的库。
    - 远程期间写进核心库、hub 库里没有的数据要导回 hub 的库，按影响排：来源和 key（`fleet_credentials`：远程期间新存或换过 refresh token 的——不导回就是旧 token，续不上）、通行证和吊销（`fleet_session_creds`、`fleet_cred_revocations`：不导回则远程期间签的通行证在内嵌下全是「unknown pass」，远程期间的吊销失效）、账本（`pool_usage`：不导回则预算少算）、绑定（`fleet_session_binds`）、审计和读数（可后补）。工具是 `ccquota credgate migrate --back --hub <hub 的库> --core <核心的库>`；导回之后 hub 要拿回核心的两把通行证 key（`CCQUOTA_FLEET_SESSION_CRED_KEY`、`CCQUOTA_FLEET_RELAY_SIGN_KEY`，原来就是 hub 的）和保险箱 key，远程期间签的通行证才在内嵌下核验得过（§7「P2a 数据搬运和导回」）。
    - `credgate_seen` 和 `credgate_*` 调用方表留在核心库里，不导回：内嵌不用它们。
    - hub 自己的封存在重启成内嵌之前 `ccquota credgate reseal-hub --back --hub-stopped` 重封回保险箱 key：远程期间 hub 用自己的 key 封的聊天副本、活页 key、试用对话，内嵌下只用保险箱 key 开。这条命令要临时同时拿着两把 key（hub 的环境里有自己的；保险箱 key 照第 2 步只在核心上，只给这一条命令）。


##### ⑤b 独立审查

两个独立审查对着 ⑤b 的代码（只读）：开关不设时只多一张空表，别的不变。加固这边一条「高」、两条「中」、几条「低」，各一个提交（`credgate ⑤b review (n/5)`），都只在 `credgate/server`、`store`（`credgate_seen.go`、`credgate_tables.go` 新加的读法）、`cmd/ccquota/credgate.go`、测试和文档里。

| 级 | 问题 | 怎么修的 | 测试 |
|---|---|---|---|
| 高 | 吊销的通行证的用量被丢：机器可以吊销自己签的通行证，请求中途吊销，代理的上报得到 403 就丢了，个人、组织预算和 Bedrock 月上限都不计。任务说明当初写的「吊销之后的不收」是错的 | 吊销按过期处理：通行证、人或机器最早的那次吊销之后 `UsageGrace` 之内照收（核心的时钟）；旧通行证仍靠宽限、绑过的账号、每个数的上限挡 | `TestUsageRevokedMidRequest`（新）、`TestUsageOldPassFillsBudget`（改）；BREAK-IT `credgate-usage-callback-abuse` |
| 中 | 不认识 key 的限速能把真 key 锁在外面：真 key 要在本进程成功过一次才豁免，重启就忘；同一来源地址的洪水让 hub 和代理在核心重启后、或新签的 key 第一次时一直进不来；4096 个来源能把表填满、之后拒所有新来源 | 内存里的 key 摘要集合（启动时读、每 10 秒、遇到不认识的最多每秒一次）：库里有的 key 不碰限速；真前缀配编的密钥按前缀限速、不查库；没人有的前缀按来源限速、查一次行；来源表满了淘汰最久没用的 | `TestRealKeyThroughFlood`、`TestSourceTableFull`（新）、`TestUnknownKeyFlood`、`TestKeyLimiterBounded`（改）；BREAK-IT `credgate-unknown-key-flood` |
| 中 | 重放份额靠每个请求先数一遍行（`COUNT … LIMIT max`、`until` 没索引、唯一的写句柄）：塞满的调用方每个被拒的请求都扫 10 万行，拖住所有调用方；先数再插还能超份额 | 份额在进程内存里计数：第一次用到时、和每分钟清理之后从库里数一次（所有副本的行），两次之间花费先在锁里占格、没花掉就退回；请求只做单键插入；`until` 有了索引。两次清理之间多副本各加各的，最多超到副本数 × 上限 | `TestReplayShareFull`（写明的码，库只数一次）、`TestReplayConcurrent`、`TestReplayShareRestart`、`TestReplayShareReplicaPrune`（别的副本清掉的行不卡住这一个）、`TestReplayAcrossReplicas`（两个独立的库句柄）、`TestCredgateSeenConcurrentSpend`；BREAK-IT `credgate-replay-restart` |
| 低 | hub 的封存 key 检查（`SameAs`）只在 hub 自己也拿着保险箱 key 时比得出；检查单说「两种 hub 都拒绝启动」过头了 | 检查单如实写；加 `ccquota credgate seal-probe`（hub 上，打出用 hub 的 key 封的一个固定词）和 `seal-check --probe`（核心上，保险箱 key 打得开就退出码 1） | `TestCredgateSealCheck` |
| 低 | 日志伪造：「TLS 头不对」的拒绝把任何路径用 `%s` 记进日志，`%0a` 能伪造一行（含 `ref=`） | 路径和方法用 `%q`；错误原文和其它外来文字过 `oneLine`（控制字符转义，可打印字照旧）——核心里每一处 `Logf` 都查过 | `TestLogOneLine` |
| 低 | 检查单漏了：前置代理要覆盖 `X-Forwarded-Proto` / `X-Forwarded-For`；没有「明文 HTTP 打核心得 403」这一步 | 检查单第 3、9 步补上 | — |
| 低 | rebind 的预检在第一次 `VerifyPass` 不通过时被跳过，交给 `Rebind` 再验一次；两次之间一个瞬时错误就会不经预检而标到限 | 第一次验不过就在这里答（200 `valid:false` + 原因，和 `Rebind` 的回答一样），不往下走 | `TestProxyRebindVerifyFirst`（第一次读库失败：不标到限） |
| 低 | 用量标记不带 provider，一个 provider 的标记能满足另一个 | `accountMark` 带上 provider | `TestUsageAccountBound`（换 provider 403） |
| 低 | jti 什么字符都收，带 NUL 的在 Postgres 上每个请求一个 503 加一行日志 | 只收 base64url（含十六进制，两种签名方都是这样发的），别的 401 `claims_malformed`，不碰重放表 | `TestJTIWord` |

##### ⑤b 独立核对

对着修完审查的代码（4516fe5c7）再独立核对一次：高和两条中都关了，没带出新的高或中。剩六条低，各一个提交（`credgate ⑤b verification (n/6)`），同样只在 `credgate/server`、`store/credgate_tables.go`（新加 `EarliestRevocationFor`）、`credgate/caller.go`（一行导出 `KeyPrefix`，`KeyAuth` 不变）、`cmd/ccquota/credgate.go`、测试和文档里；内嵌接法一处没变。

| 级 | 问题 | 怎么修的 | 测试 |
|---|---|---|---|
| 低 | KMS 保险箱上 `seal-check` 永远「通过」：保险箱在后台解封，打开时还锁着，答成「不是保险箱的 key」、退出码 0；旧 key 不比 | 等解封（`--wait`，默认 30 秒）；还锁着或打开时 `ErrLocked` 就退出码 1、说「没比成」；旧 key 设着也比 | `TestCredgateSealCheck`（锁着的 → 出错；等待中解封 → 比得出；旧 key → 一样） |
| 低 | 编的 key 进「库里有」的集合：`key_malformed` 也加进去；前缀读法比 `splitKey` 宽 | 只有库里有这一行的 key 才加；前缀用 `splitKey` 读 | `TestMadeUpKeyNotKnown` |
| 低 | 用量宽限从最晚的那次吊销算（`RevokedFor` 按 `revoked_at DESC`），再吊销一次就重开宽限 | 核心自己的 `EarliestRevocationFor`（三行里最早的，按时间比，不按文字 MIN——`revoked_at` 是长短不一的 RFC 3339 文字）；内嵌的方法不动 | `TestUsageRevokedEarliest` |
| 低 | 没写时间的吊销永远不过期：每次上报都当「现在吊销」 | 服务 key 用 key 的 `revoked_at` / `expires_at`；别的从核心第一次看到起，记在 `credgate_seen`（重启、多副本同一个时刻，清理后不重开） | `TestUsageRevokedUnstamped` |
| 低 | 来源表满了在锁里扫整张表淘汰；换个地址就是一份新的份额 | 链表 LRU，O(1) 淘汰；IPv6 按 /64；加全局桶，超了所有不认识的 key 都 429，真前缀和库里有的 key 不受影响 | `TestKeyLimiterIPv6AndGlobal`、`TestKeyLimiterBounded`（改）、`TestSourceTableFull`（改成不同的 /64） |
| 低 | 摘要第一次读到之前不限速 | 没读到之前每个格式对的 key 都按来源（和全局桶）算 | `TestKeyLimitBeforeLoad` |

另加一句文档（§5.4、检查单第 9 步）：代理的用量上报被拒或核心一时不可用（含 5xx、429）都只记一行就丢、不重试，核心短暂不可用时用量少算；内嵌接法是同一段代理代码，也一样。

每条新测试都先对着把修复改回去跑红，再跑绿。

#### P1 验收记录

2026-12-08，照上面「第一次在内部环境打开远程接法」的 10 步，在一套新开的空环境里从头走了一遍。所有订阅都是假的：本机起了一个假上游，代替消息接口和令牌续期，可以按要求答 200 / 429 / 401 / 500。环境留着可以再起，下一轮换真订阅时用。

**环境**

- 一台 macOS 机器上，五个前台进程，都只听 `127.0.0.1`，端口都是空闲的：
  - 核心：`ccquota credgate serve`，自己的 SQLite 库；
  - hub：`ccquota hub`，自己的 SQLite 库；
  - 中心代理：`ccquota credproxy --direct`，上游指向假上游；
  - 假上游：消息接口、OAuth 令牌端点，Bedrock 的路径也由它答；
  - 本机 TLS 前置：第 3 步用，自签证书，覆盖 `X-Forwarded-Proto` / `X-Forwarded-For`。
- `ccquota` 从 master 构建。核心的令牌端点用生产的变量 `CCQUOTA_FLEET_CLAUDE_TOKEN_URL` / `_CODEX_TOKEN_URL` 指向假上游，没有加任何后门。
- 所有 key 都是新生成的（0600），只放在仓库外这套环境自己的目录里。
- 核心里放了三个假来源：两个池子的、一个个人自己的。另外有一把池子的 Bedrock key，供兜底用。
- 一台用加入码加入的假机器，登录名 `<login>`，这个登录被认领成一个人。
- 机器和人都设了名单 `all`。严格策略下没有名单就一律拒；这一点内嵌接法也一样。

**10 步的结果**

| 步 | 结果 |
|---|---|
| 1 核心的库 | 通过：新的 SQLite 库，不和 hub 共用 |
| 2 核心的密钥 | 通过：保险箱、通行证、转发签名三把 key 用文件给；`REFRESH_VIA=direct` |
| 3 监听 | 通过。本机地址这条路通。`BEHIND_TLS=1` 加 `TRUSTED_PROXIES=127.0.0.1/32`、前置自签 TLS：明文直连 `/v1/gw/` 答 403 `tls_not_forwarded`，`/healthz` 答 200；经前置、不带 key 答 401 `key_missing`；客户端自己写的 `X-Forwarded-Proto` 被前置覆盖。见下面「低」的第 3 条 |
| 4 起核心 | 通过：`core <id> listening on …`，没有 WARNING。日志里有一行 hub 的旧话（见「低」） |
| 5 调用方 | 通过，但和检查单不一样：`--scopes` 没有「全部」的写法；列了 `pass:self` 的调用方要加 `--no-budget`。已改检查单。`caller list` 里全范围的只有 hub |
| 6 数据搬运 | 跳过：空环境，没有可搬的数据 |
| 7 hub 和封存 key 核对 | 通过。`seal-probe` → `seal-check` 正常时退出码 0。hub 的封存 key 故意设成保险箱 key 时：`seal-check` 退出码 1；hub 自己也拿着保险箱 key 时拒绝启动；按检查单的布局（hub 不拿保险箱 key）`--check` 比不出、照常通过，所以人工核对这一步是必要的。全零的 key 拒绝启动。先起核心、再起 hub，hub 一启动就推了策略和预算 |
| 8 代理 | 通过：代理指向核心，带签名的声明；`/version` 带 key 时有 id |
| 9 核对 | 见下表；有一条「高」，已修 |
| 10 回到内嵌，再回远程 | 通过。去掉 hub 的远程变量和代理的三个签名变量、把代理指回 hub、重启：hub 读自己的库，签发、核验、凭据列表、凭据写入、设置写入、`/healthz`、节点租约都照常答；核心日志里不再有 hub 的请求。远程期间核心签的通行证在内嵌下答「not issued by this hub」，这是预期的：key 和数据都没导回，导回工具属于 P2。再切回远程一次，原来的通行证照常能用，切换可以重复 |

**第 9 步各项**

| 项 | 结论 |
|---|---|
| `/healthz`、`/version` | 通过：`/healthz` 200；`/version` 带 hub 的 key 有 id，不带 key 时没有 id |
| 一个会话从头到尾，全程经代理 | 通过。签发（hub → 核心 `MintPass`）→ resolve 到第一个池子来源 → 上游 429 → rebind 到第二个，核心日志有 `credproxy rebind` → 两个都 429 时：兜底关着答 429 `bedrock: off`；兜底开着走 Bedrock，答 200，带 `fallback_from` → 用量记进核心的 `pool_usage`，Bedrock 的也算进人的预算 → 超预算 403 `person_budget_exceeded` → 吊销后 30 秒内代理还用缓存放行，过了缓存期 403 `revoked`。缓存期已写进检查单 |
| 任务执行器的通行证 | 通过：真人登录 → MCP `session_new` → 执行器 claim，通行证由核心签出；列表能读到，`verify` 答 valid；吊销后 `valid:false`、`revoked` |
| 服务运行的通行证 | **没做成**：运行一直停在 queued，没有分到执行的位置（`CCQUOTA_FLEET_SVC_RUNNER=node`、`fleet.svc.logins`、节点程序带 `CCQUOTA_FLEET_SVC=1` 和一个替身执行脚本），限定时间内没查出原因。签发这一段（远程接法下走核心的 `MintPass`、结束时 `RevokePass`）由 Go 测试管着（BREAK-IT `credgate-remote-hub-pass`），这次没有在真进程上补验 |
| 拒绝的日志、错误原文 | 通过。上游令牌端点答 500、正文里带一个标记：代理和 hub 的回答、日志里只有 `ref a418e44d`，标记只出现在核心日志同一个 ref 那一行。核心的库被另一个进程独占锁 20 秒：hub 答 503「the core answered 503」，原文「database is locked」只在核心日志里。这次是重放表先插不进，所以走的是 `replay_unavailable`，没走到存储错误的 ref 那条路。核心日志里每个拒绝一行、带码 |
| 几百个无效 key | 通过：先 401 `key_unknown`，之后 401 和 429 `key_rate_limited` 交替出现，每出一个 401 跟着约 80–100 个 429（一轮 6000 个：265 个 401、5735 个 429）。期间 hub 的调用都是 200。打的同时重启核心：核心回来后 hub 的第一个签发、代理的第一个请求都是 200 |
| 重启后重放 | 通过：用一个只转发的录制器录下代理刚发的 resolve 和 usage，重启核心后原样重放，都是 401 `claims_replay`，账本没有多出一行 |
| 请求进行中吊销 | 通过：假上游 8 秒才答，期间吊销那张通行证。请求照样 200 结束，`pool_usage` 多了一行，代理的审计里没有带错误的 `credproxy_usage` 行 |
| 核心停掉 | 和 BREAK-IT `credgate-down` 一致，回来后自己恢复。代理：缓存过的通行证在「缓存 30 秒 + `STALE`」内照常 200（这次把 `STALE` 设成 90 秒来看，生产默认 15 分钟），之后 503「the hub cannot check this pass right now」；没缓存过的立刻 503。hub：签发、续期、节点租约、凭据列表、设置写入都答 503 `credgate_unavailable`，什么都不收回；`verify` 答 200 `valid:false`，原因是 `credgate_unavailable`，不当成吊销；`/healthz` 照常。只有凭据写入答 400，见「低」。核心重新起来，hub 和代理都不用重启，原来的通行证照常能用 |
| 续期、核验（检查单原来没有这一项） | **失败，已修**：远程接法下节点续期自己会话的通行证一直答 403 `no_principal`，核验一直 403 `unverified`。见「高」 |

**问题，按级别**

| 级 | 问题 | 处理 |
|---|---|---|
| 高 | 远程接法下 `/v1/fleet/session-cred/renew` 一律 403 `no_principal`，`/inspect` 一律 403 `unverified`。原因：核心判「这个登录现在是不是这个人」只看声明的 `Sub`（`pushedHub.PrincipalForLease`），而 hub 续期时只带了 `Endpoint`，核验时什么声明都没带——生成的 `InspectPass` 没有 Claims 参数。后果是会话的通行证到期就断。两种接法共用的测试套件（coretest）调用时带着 `Sub`，所以没测出来 | 已修：hub 在远程接法下给这两条调用带上自己判定的人（`nodePassClaims`；判不出就不带，核心照内嵌那样拒），核验改走 `Remote.Call`、带上声明。内嵌接法一处没变。BREAK-IT `credgate-remote-renew`，`TestRemoteRenewInspect` 先红后绿。在这套环境里换上修好的 hub 再续期：403 → 200 |
| 中 | 服务运行的通行证没能在真进程上走通：运行停在 queued，原因没查出来 | 只记录，没有改代码。下一轮先查执行位置为什么没分出来；查清之前，远程接法下服务运行的签发只靠 Go 测试。**第一轮补验查清了：是环境里 `fleet.svc.logins` 写错了，补验时在真进程上走通了（见「第一轮补验」）** |
| 低 | 核心停掉时，`PUT /v1/fleet/credentials`（存一个来源）答 400，内容是「the credential gateway core did not answer: Put: unreachable」；别的路都答 503 | 只记录。文字是对的，状态码应该是 503；没改，因为这个处理函数内嵌接法也在用 |
| 低 | 日志的话不对：核心启动时说「nodes lease at /v1/node/credentials」（那是 hub 的路由）；远程 hub 说「credential vault off」「session passes are off」（其实都在核心上，照常可用） | 检查单第 4、8 步写明了；代码没改 |
| 低 | 前置 TLS 的可信地址如果和调用方是同一个（一台机器上都是 `127.0.0.1/32`），调用方自己写 `X-Forwarded-Proto: https` 就能绕过前置 | 设计上就是这样（只信可信地址写的头）。检查单第 9 步写明：可信 CIDR 只能是代理自己；分开部署时再看一次 |
| 低 | 一台新机器加入后最多 30 秒，核心里还没有它的文档，resolve 答「machine identity unknown」；内嵌接法没有这段等待 | 检查单第 8 步写明了；要不要在加入时同步推一次，留着以后定 |
| 低 | 个人自己的来源续期失败（上游 500）时答 403，不退到池子里的来源 | 只记录。两种接法共用这段代码，不是远程接法特有的问题 |
| 信息 | 代理把拒绝和「兜底关着」也缓存 30 秒；核心日志每 5 秒有两行事件、账本的 200；`--scopes` 没有 `all`；CLI 要在 `serve` 建库以后才能用 | 都写进了检查单 |

**和检查单不一致的地方**都已经在检查单里改了：

- 第 4 步：建库的先后；核心启动日志里那行旧话。
- 第 5 步：要逐个列出 scope；`pass:self` 要配 `--no-budget`。
- 第 8 步：远程 hub 的日志；新机器要等 30 秒；代理缓存 30 秒。
- 第 9 步：可信 CIDR；数拒绝时滤掉事件、账本那两行；加上续期、核验这一项。

第 5 步改成的 11 个 scope（不含 `pass:self`、不加 `--no-budget`）是照代码推出来的，这次验收用的是 12 个加 `--no-budget`，这 11 个没在真进程上跑过（第一轮补验跑过了，见下）。

#### 第一轮补验

2026-12-08，#5880 合并、独立审查之后，在同一套环境（同样只听 `127.0.0.1`、假上游、假订阅）里换上这一轮的分支，补验 §5.8 新加的几条里能在真进程上看的部分。做完进程都停了。

| 项 | 结果 |
|---|---|
| A 推送滞后 | **第一版**（每个写请求回答前同步推、推失败 503 并撤回）在这里通过过：机器加入、加组织、改组织预算答 200 时核心已有；核心停掉时写设置、写组织预算答 503、值不变；连续失败一行 WARNING 带次数、恢复说一次。这一版被独立审查否掉（§5.8），下面是**换做法以后重做的**（同一套环境，做完进程都停了）：改组织预算答 200 用 2 毫秒，60 毫秒后核心已是新值；新机器（假的 `accept3`）加入答 200，49 毫秒后核心有 `m:accept3`；经 hub 签一张通行证 200。停掉核心：改组织预算照样 200，hub 上是新值（不撤）；写设置（#5880 的三条路径之一，没改）照旧 503 `credgate_push_failed` 并撤回；签通行证 503 `credgate_unavailable`（「the documents it is judged by could not be pushed」）；`/healthz` 6 秒后 `credgate_push: behind`、`credgate_push_failures: 3`、`credgate_push_behind_s: 6`，再过 6 秒是 4 次、13 秒；日志从第二次起每次一行 WARNING 带次数和开始时间，退避 1 → 2 → 4 秒翻倍。核心回来：推送在当时的退避间隔到了才重试（这次是回来后约 7 秒，退避最长 30 秒），然后核心是 4100、`/healthz` 回到 ok / 0、日志一行「after 4 failed pushes」，签通行证 200。核心里文档的版本等于 hub 库 `credgate_push_seq` 的值。**两个副本**：这套环境只起一个 hub，两个副本对一个核心靠 `TestCredPushTwoReplicas`（两个各有连接的 Server、一个真核心）；**付款回调**靠 `TestCredPushPayNotify`（环境里没有微信支付） |
| B5 服务运行的通行证 | 通过。第一轮停在 queued 的原因查清了：不是代码问题，是环境配置错了。hub 给执行位置定名用的是「机器上报的名字 + 加入时的登录」，`fleet.svc.logins` 写的两条都对不上，所以一个执行位置都没有（`FreeSlots` = 0）。改对以后立即分出去。接着因为池子里没有 claude 来源、`svc:<名>` 没有名单，选引擎那一步答「0 accounts」，照规矩结束运行（重试一次）。补上一个假的池子来源和名单后：执行脚本读 spec，核心签出通行证（行在核心库里，hub 库里没有）；hub `verify` 答 `svc:<名>`、`svc-run`、`svc/R3/a1`；经代理用一次，200（用量记在核心）；把 `fleet.svc_budget.<名>` 设成低于已用量，过了代理缓存答 403 `person_budget_exceeded`「svc:<名> over its 24-hour budget」；关掉 `svc:<名>` 的名单，答 403「has no allowlist」；再打开，200；运行结束时通行证被吊销，`verify` 答 `revoked … by svc-run`，过了缓存代理答 403 `revoked`。每次判定都要等代理缓存过期（30 秒），和第 8 步说的一致 |
| B6 签发失败 | 由 Go 测试管（`TestRemoteSvcPassMintFails`），环境里没有重做：这套环境里做不出「核心只拒签、不影响选引擎」的情形，核心不可达的放回要停核心时有排着的服务运行。审查后改了：明确拒签按 `credential_refused` 结束、不重试；核心不可达不算失败，尝试放回队列，单引擎也照样再起，推送报核心不在时不起新的 |
| B7 / B8 / B9 | B7：节点核验自己会话的通行证（`/inspect`，`provider: codex`），经生成的方法答 200（审查后 `/inspect` 只在远程分支里算声明、经 `Remote.Call`，核心不可达答 503，由 `TestRemoteInspectCoreDown` 管）。B8 / B9：上一轮核心停掉时已在真进程上看过（当时答空结论和 400）；这一轮由 `TestCredgateE2E` 的核心进程管，两条都先红后绿，环境里没有重做 |
| B10 启动日志 | 通过。核心：「credgate: credential vault on — the sources are held and refreshed here; nodes lease them through the hub」。远程 hub：「the credential vault is the credential gateway core's … this hub holds no vault key」「session passes are the credential gateway core's … this hub holds no pass key」 |
| B11 hub 的 11 个 scope | 通过，和检查单第 5 步一致：`caller add --id hub --replace --full-range --scopes <11 个> --public-key …` 不要 `--no-budget`（标准错误列出 scopes 改前 → 改后），`key mint --caller hub` 照常。hub 换上这把 key 重启后：签发、续期、核验、预检、存来源、写设置、凭据列表都 200，经代理 resolve 200。节点租约答 403 `not_separated`，原因是这个假登录没有报隔离状态，和 scope 无关（第一轮也一样）。检查单不用改 |
| C | Go 测试：`TestCredgateE2E`（核心是单独的进程）走签发、rebind、续期、核验、预检、租约、用量、预算、兜底、吊销、核心停掉再回来；`TestRemoteHubPass` 在真的核心服务上 resolve 任务执行器的通行证和服务运行的通行证，后者按推过去的 `p:svc:<名>` 和 `svc:<名>` 预算判，吊销后拒 |

这一轮补验本身没有新发现；之后的两次独立审查否掉了 A 的第一版做法，换法见 §5.8，A 按新做法在上表重做过。

#### 第二轮（真订阅）

2026-12-10，同一套环境（五个进程都只听 `127.0.0.1`），把假订阅换成一份真的 Claude 订阅，走了一次真会话。用量很小：两次真会话各一句提示，总共约 4 万 token（大部分是缓存写入和读取）。做完后，核心里的来源删了，进程都停了。

**环境和第一轮的差别**

- `ccquota` 从 master（7de45ba61）重新构建。
- 核心去掉了 `CCQUOTA_FLEET_CLAUDE_TOKEN_URL` / `_CODEX_TOKEN_URL`，中心代理去掉了 `CCQUOTA_CREDPROXY_ANTHROPIC_URL` / `_CODEX_URL` / `_BEDROCK_URL`，全部用默认的真地址。假上游没有起。
- 第一轮的假来源（池子三个、个人一个、服务运行一个）和池子的 Bedrock key 都删了，`fleet.fallback.bedrock` 关掉，所以选号只可能落到这份真来源上。hub 库里还留着第一轮第 10 步（内嵌）存的一行假来源，远程接法下不读它。
- 机器、人、名单、预算沿用第一轮的。

**怎么登录的**

- 远程接法下，管理员导入池子的两条页面路都走不通（见「中」第 1 条）。唯一能把 Claude 来源存进核心的，是 `POST /v1/fleet/credentials`（`action: put`，`principal_id: pool`，`secret.setup_token`），所以这次用的是 `claude setup-token` 的长期令牌。这种令牌没有刷新令牌，不会轮换掉别处的登录。
- `claude setup-token` 在环境自己的目录里运行，用单独的 `HOME` / `CLAUDE_CONFIG_DIR`，没有碰本机的配置。它要打开浏览器时，被一个替身拦下，替身只把完整的授权地址写进文件。发起人在自己的浏览器里授权，再把跳转地址交回。会话核对 `state` 一致后，把它交给本机在等的回调口，令牌随即生成，只存在环境目录里（0600）。
- 第一次给出的链接是从终端画面上抠的，被换行和光标控制吃掉了一大半，作废重来。这是环境的问题，不是产品的。

**每步结果**

| 项 | 结果 |
|---|---|
| 存来源 | 通过。`put` 答 200，核心日志是 `sources/one`（`no_credential`）→ `sources/put` → `audit/write`。行在核心库里（kind `setup_token`）。hub 库里没有这份来源，两个库里都扫不到令牌的明文 |
| 额度能读 | **读不到**。来源列表里的额度一直是 `read_status: unknown`（「No endpoint on this subscription has been able to read its account-wide limits」），真流量之后也一样；核心的 `fleet_credential_quota`、`quota_snapshots` 都是 0 行。见「中」第 2 条 |
| 签发 | 通过。假机器用节点 token 和 worker 断言签发，hub → 核心 `passes` 200 |
| 一次真会话 | 通过。真的 `claude -p`（haiku，一轮）跑在隔离目录里，`ANTHROPIC_BASE_URL` 指向中心代理，令牌用通行证。回复是真的；代理日志：`account pool/real1`、`route direct`、200，tokens 20200 |
| resolve | 通过。代理经核心 resolve 到唯一的池子来源 `pool/real1`，绑定在这个会话上 |
| 用量记账 | 通过。核心的 `pool_usage` 多了一行：人、worker、`pool/real1`、`claude-haiku-5-5`、输入 / 缓存写 / 输出与上游答的一致，组织 `acme`，source `subscription`。hub 拉账本以后，自己的库里也有同样的一行 |
| 预算 | 通过。组织预算（第一轮设的 5h=4300）被这一轮的 20200 用掉以后，下一个请求代理答 403 `org_budget_exceeded`。调高预算，等过代理缓存（30 秒）后放行 |
| 续期 | 通过。节点 `POST /v1/fleet/session-cred/renew` 200，id 不变，到期时间延后，令牌串换了新的；hub 对新旧两串 `verify` 都是 valid。拿续期后的通行证再跑一次真 `claude -p`：200，回复是真的，账本又多一行（缓存读 14436），和上游答的一致 |
| 日志、库里的秘密 | 通过。环境里所有日志、证据文件，和两个库的每个字段都扫过，令牌和两串通行证都没出现 |
| 核心的令牌端点 | **没测到**：长期令牌不需要续期，所以核心对上游令牌端点的续期没有用真上游走过 |

**问题，按级别**

| 级 | 问题 | 处理 |
|---|---|---|
| 中 | 远程接法下，管理员页面导入 Claude 池子的那条路（粘贴 `claude setup-token` 的输出，`POST /v1/admin/subscriptions/token`）答 502「暂时无法验证或保存凭据，请稍后重试」，Codex 的网页登录（`/login`）答 503「授权服务暂不可用」。两条路在远程接法下其实是永久不通：前者走 `ImportBrowser`，远程答 `remote_unsupported`；后者是 hub 没有 `OAuthExchange`。「稍后重试」的文案会让管理员一直重试。§7 ③c「留给 P2 的」只写了「浏览器登录导入」，没写粘贴 token 这条也在里面。还能用的 `POST /v1/fleet/credentials` 不探测令牌：存进一个坏令牌也答 200，要到第一次使用才发现 | 只记录。P2 做 `LoginFinish` / `ImportToken` 时一起改；之前文案至少该说「远程接法下不支持」 |
| 中 | 远程接法下没有谁读池子额度。hub 的 `CCQUOTA_FLEET_HUB_QUOTA` 要 hub 自己有保险箱（没有时只打一行日志、不读），核心又没有读取器。后果：额度页看不到额度；按额度跳过的规则（`pool.skip_pct`）没有读数可依，快到上限的账号照样被选中，只能等上游 429 再换号。「留给 P2 的」列了这一条，但 §5.6 末尾写的是「远程接法下由核心进程读」，和现状不符 | P2b 关：核心带上读取器（`CCQUOTA_CREDGATE_QUOTA=direct`），hub 从 `quota_read` 事件归档读数、照旧起 `pool_relogin`（`CCQUOTA_FLEET_HUB_QUOTA=core`），测试见 §5.6 末尾；BREAK-IT `credgate-remote-quota-unread` |
| 中 | 远程接法下，管理员页面导入 Claude 池子的那条路（粘贴 `claude setup-token` 的输出，`POST /v1/admin/subscriptions/token`）答 502「暂时无法验证或保存凭据，请稍后重试」，Codex 的网页登录（`/login`）答 503「授权服务暂不可用」。两条路在远程接法下其实是永久不通：前者走 `ImportBrowser`，远程答 `remote_unsupported`；后者是 hub 没有 `OAuthExchange`。「稍后重试」的文案会让管理员一直重试。§7 ③c「留给 P2 的」只写了「浏览器登录导入」，没写粘贴 token 这条也在里面。还能用的 `POST /v1/fleet/credentials` 不探测令牌：存进一个坏令牌也答 200，要到第一次使用才发现 | P2b 关：核心的 `LoginStart` / `LoginFinish` / `ImportToken` / `PutChecked`，hub 转发；坏令牌当场拒绝，走不通的路答 501「远程接法不支持」（§5.8）；BREAK-IT `credgate-remote-login-retry` |
| 中 | 远程接法下没有谁读池子额度。hub 的 `CCQUOTA_FLEET_HUB_QUOTA` 要 hub 自己有保险箱（没有时只打一行日志、不读），核心又没有读取器。后果：额度页看不到额度；按额度跳过的规则（`pool.skip_pct`）没有读数可依，快到上限的账号照样被选中，只能等上游 429 再换号。「留给 P2 的」列了这一条，但 §5.6 末尾写的是「远程接法下由核心进程读」，和现状不符 | 只记录。打开远程接法之前，要么核心带上读取器，要么在 §5.8 里写明这是已知缺口 |
| 低 | 用订阅令牌从不是 Claude Code 的客户端（裸的 messages 请求）打上游，上游答 429 `rate_limit_error`「Error」。代理照常把 429 交回，兜底关着；这次池子只有一个来源，没有走到 rebind。池子有多个来源时，这种 429 会不会触发 rebind、把一个好好的来源标成到限，这次没有验 | 只记录，下一轮在多来源时验一次 |
| 低 | 核心日志里，代理四条回调成功时没有行（resolve、usage 的 200 都不记），只有 hub 调的 `/v1/gw/` 路由有。对一次会话的账，要靠代理日志和账本 | 只记录 |
| 信息 | 一次真的 Claude Code 首轮就有约 2 万 token（主要是缓存写入），全算进人和组织的预算。第一轮按假用量设的预算，真流量一轮就超 | 设预算时按真量估 |

**收尾**：PR 开完以后，先吊销了那张通行证（续期前后是同一个 id，吊销后 `verify` 答 `revoked`），再经 hub 删了核心里的这份来源（核心库 0 行、来源列表为空）；环境里令牌和通行证的文件都删了，进程都停了，目录留着。长期令牌本身在上游一年内有效，账号主人可以在自己的 Claude 账号设置里撤销它。

#### P2a 数据搬运和导回

`ccquota credgate migrate --hub <库> --core <库>`：把核心的行从 hub 的库搬进核心的库；加 `--back` 反过来，核心 → hub（切回内嵌之前）。两端各是一个 SQLite 路径、一个 `postgres://` 地址，或 `env:<变量名>`（地址从环境变量读，不出现在命令行和 `ps` 里）。**不读 `CCQUOTA_DB_URL`**：那个变量一个进程只能指一个库，搬运有两个。源库只读打开、不跑建表和迁移。往核心搬时，目标库不存在就建（和 `serve` / `hub` 启动时建的一样），所以核心第一次启动之前就能搬；`--back` 时目标是 hub 的库，必须已经存在，打开时不跑建表、迁移和回填。两端要是同一个 `ccquota` 版本：源有、目标缺的列直接拒绝。两端是不是同一个库按库本身判（SQLite 看文件的设备号和 inode，符号链接、相对路径都认得出；Postgres 看服务器（启动时间、端口）、库的 oid 和来源表的 oid，不看任何名字），不按写法判。**往核心搬时目标看起来是 hub 的库就拒绝**（`ErrMoveTargetIsHub`：`endpoints` 或 `hub_users` 有行——核心从不写这两张），在任何建表、迁移之前判，防的是 `--hub` 和 `--core` 填反；**目标已经有来源时（再切一次：核心库里已经有来源），往核心搬也要 `--yes`**。

**搬哪些表**（`store.CredMoveTables`，顺序就是「不导回的影响」的顺序）：

| 表 | 两边都有的行怎么判 | 备注 |
|---|---|---|
| `fleet_cred_key` | 一样就跳过；同一把数据 key（`created_at` 相同）后来重新包过的（`rewrapped_at` 晚，可能换了 KMS key）算新；别的不一样是冲突，**冲突时整趟一行都不写**（`KeyConflict`：密文换一把数据 key 就打不开）。目标已经有来源时，**一边有这一行（KMS）、另一边没有（环境变量里的 key）也是钥匙冲突**，同样一行都不写——两种封法的密文互相打不开 | 目标库还没有任何来源时（核心先启动过、用 KMS 自己生成了一把数据 key），用源的替换它、或在源没有时删掉它，但**只在加了 `--replace-core-key` 时**：不加就拒绝、一行不写，说清楚核心要先配成 hub 的同一把保险箱 key（同一个 KMS key 和解密权限，或同一把 `CCQUOTA_FLEET_CRED_KEY`）——不然重启之后照样打不开（§5.8 N4）；替换之后报告最后一行要求重启核心 |
| `fleet_credentials` | 先看 `created_at`（晚的新：删掉又重存的来源从 version 1 重来，它仍是新的那份），再看 `version`，再看 `updated_at` | `--prune` 删目标里源已经没有的（删了的来源）。`pool_id` 为空和它的默认池算同一个值（`hub_orgs.go`：空就是默认池，启动时会补写） |
| `fleet_session_creds` | 合并：签发的内容必须一样（否则冲突）；到期、续期取晚的，吊销哪边有就留哪边的 | 所以远程期间的续期和吊销、内嵌期间的吊销都不丢 |
| `fleet_cred_revocations` | `revoked_at` 晚的新 | `--prune` 删源里已经撤销了的吊销 |
| `pool_usage` | **按 id**：同 id 同内容跳过，同 id 不同内容是冲突 | hub 在远程期间按 id 把核心的账本拷进自己的库（`CredgateLedgerTick`），两边必须是同一个 id 空间；Postgres 上插完把序列推到最大 id |
| `fleet_person_usage` | `tokens`、`requests` 大的新 | 已不再写入，留着历史 |
| `fleet_session_binds` | `rev` 大的新，同 rev 看 `updated_at` | |
| `fleet_codex_affinity` | `expires_at` 晚的新 | |
| `fleet_pool_login_used` | `expires_at` 晚的新 | 防重放的一次性登录 |
| `subscription_capacity_revisions` / `_head` | 修订按号，内容不变；head 取大的修订号 | |
| `fleet_credential_quota` | `at` 晚的新 | |
| `fleet_cred_audit` | **按内容**（除 id 以外的每一列）：目标里同样内容的行有几行，就少搬几行 | `--audit-since 48h` 只看近 48 小时（切换窗口里用；核心判读数合格只看 1 小时内的租约审计） |
| `limit_snapshots` / `quota_snapshots` | 前者按内容，后者按主键 | 只搬记在某个来源身份下的读数：身份要解开密文才算得出，这里取 `fleet_credential_quota` 里出现过的身份（读过额度的来源） |

**不搬的**：`credgate_*`（调用方、key、推送的文档、事件、重放表）是核心自己的，hub 不用；`fleet_revocations`（和证书吊销共用的那张单）核心不读；`fleet_settings` 等 hub 的表由推送交给核心（§5.8 已定 2–4），不搬。`model_claims`、`accounts` 是 hub 的账号视图，不搬。

**一次搬运**：每张表读两边、按上表判，插入 / 更新（`--prune` 时还有删除）写进目标库，每 1000 个写入一个事务。**每个写入都和读到的比**：更新和删除只在目标那一行还是读到的值时生效（`WHERE` 带上判新旧的那几列，通行证是到期、续期、吊销三列），插入只在键还空着时生效（`ON CONFLICT DO NOTHING`）；读之后目标自己写过的行（续了 refresh token、续了通行证）不覆盖，计 `changed meanwhile`，退出码 1，再跑一次就按新的判。同龄不同内容的行不写、记冲突、最后非零退出，最多列 10 个键。写完马上**逐表重读一遍**：再搬一次还要写的行数必须是 0；再从源里随机挑 `--sample`（默认 20）个有键的行，两边各按键单独读一次，目标里的要么一样、要么更新。哪一张不对就在那一行写 `DIFFER`，退出码 1。每张表打印 `source N · target N · insert · update · only-target（或 delete）· kept-newer · conflict` 和用时；`--dry-run` 只读两边、打印同样的数，什么都不写。

**幂等**：第二次跑只写源里新出现的、比目标新的行。所以**hub 正在服务时就能先搬一遍**（读的是那一刻的快照，各表之间不是同一个时刻，没关系；加 `--source-live`：写完之后的核对把源这期间新写的行报成「moved on since the read」，不算失败，冲突和 changed meanwhile 照样失败）；切换窗口里 hub 停写之后**再跑一遍**，只搬这期间的增量，窗口的长短看这一遍——第一遍的每表用时就是上限。

**密文：原样搬，核心用同一把保险箱 key**（§8 第 8 条把 hub 自己的封存挪到 `CCQUOTA_FLEET_HUB_SEAL_KEY`，保险箱 key 整个交给核心）。来源的封存用 (主体, provider, 账号, 哪一半) 做附加数据，不带任何库的标识，所以同一把 key 在核心库里照样解得开；KMS 包着的数据 key（`fleet_cred_key`）一起搬，核心要有同一个 KMS key 的解密权限（或同一把 `CCQUOTA_FLEET_CRED_KEY`）。用 KMS 时核心启动就打开一行来源核对（`Envelope.check`），key 对不上就锁住、大声说；用 `CCQUOTA_FLEET_CRED_KEY` 时没有这一步，key 不对要到第一次租出才失败，所以搬完要租一次核对。没有选「搬的时候重新封」：那要搬运工具同时拿着新旧两把 key，多一个持有明文 key 的进程，换来的东西 §8 没要。

**导回之后，远程期间签的通行证在内嵌下照样核验**：通行证的核验是「签名 + 库里那一行 + 吊销」（`credgate/pass.go` 的 `VerifyPass`）。导回把行和吊销带回来；签名要 hub 拿着核心签它用的 key——`CCQUOTA_FLEET_SESSION_CRED_KEY`（fcp-h1）和 `CCQUOTA_FLEET_RELAY_SIGN_KEY`（fcp-h2）。这两把本来就是 hub 的（第 2 步把它们挪到核心），回退时放回 hub 的环境。没导回时是「unknown pass」，key 不对时是「signature does not verify (not issued by this hub)」（P1 验收第 10 步看到的就是这一条）。中心代理按 resolve 交来的 `session_pub` 核 fcp-h2，同一把 key，不受影响。

**没做的、要知道的**：

- 删除只在 `--prune` 时、只对来源和吊销传过去；别的表没有删除这回事（绑定、亲和、读数只会变或过期）。`--prune` 只在目标不是正在写的那一边时用：切换窗口里（hub 停写、核心还没接流量）、导回时（核心已经不接流量）。一张表要删的超过目标那张表的五分之一（至少允许 1 行、最多 50 行），或者**源里一个来源都没有**（指到空的、新的或错的库）而这张表要删任何一行，这张表一行都不写、退出码 1（`prune refused`），确认无误再加 `--force`——指错库时的 `--prune` 是这里最大的破坏。小表删两三行也会被拦（4 行删 2 行），那是故意的：看一眼 dry run 列的键再 `--force`。
- **导回的护栏**：`--back` 写的是 hub 的库，不加 `--yes` 就只是 dry-run；`--yes` 还要 `--hub-stopped`（人确认这个库上所有 hub 副本都停了），`--source-live` 不能同时给。工具自己再查两样：
  - `--hub-url`：那个地址的 `/healthz` 答 **200** 就是 hub 还在服务，拒绝；答 404 / 421（入口在 hub 缩到 0 后答的）算没有 hub；答 5xx 或别的、**根本没答上**（DNS、TLS、超时、连不上）都说明不了 hub 停没停（hub 启动中、过载也答 5xx），拒绝，除非 `--hub-probe-unsure-ok`。所以给集群内的服务或 pod 地址，不给入口。
  - **Postgres 上问库**：`pg_stat_activity` 里这个库上除了搬运自己（`application_name` 是 `ccquota-credgate-migrate`）以外还有会话，就拒绝并列出来（pid、application_name、来源地址、状态）——一个忘了停的 hub 副本、一个定时任务都在里面；确认每个都不写才加 `--hub-sessions-ok`。**跑搬运要用 hub 自己的数据库角色，或带 `pg_read_all_stats` 的角色**：别的角色读不到别人会话的详情（`backend_type`、状态、语句；pid、角色名、application_name 读得到），那些会话列成「读不到的」（`Hidden`，带 pid、角色、application_name），也拒绝——hub 在不在里面说不清（§5.8「P2a 搬运工具」N1）。没有角色（`usename` 为 NULL）的是服务器自己的进程（autovacuum 之类），不算。**SQLite 看不到别的进程开着这个文件**，只有 `--hub-stopped` 这句话和 `--hub-url` 的探测。
  往核心搬不要这些（核心库在切换之前没人读），但核心已经有来源时要 `--yes`。
- **搬的时候核心不能在跑**（往核心搬时、导回时都一样）：比较式写入看的是判新旧的那几列，有的写入不动它们——把来源挪到别的池（`SetCredentialPool`）不改 `version` / `updated_at`，读之后核心挪的池子会被源那份盖掉而不计 `changed meanwhile`（第二次核对 L1）。第一遍（hub 在服务、核心还没接流量）没有这个问题；窗口里和导回时核心都已经不接流量（导回前先停用调用方，见切换手册）。
- **中途断了**：`--timeout`（默认 1 小时）到了、进程被杀、库断开——已经提交的批留着，没提交的不在；再跑一次，比较式写入保证只补没写完的，不重复。
- **内存**：每张表一趟读进内存（目标的键或每行的摘要，加上要写的源行）。账本和审计大的库，`--audit-since` 先把审计限在窗口需要的那段；账本按 id 每行几十字节的摘要。
- **账本 id 冲突**（`pool_usage` 的 `conflict <id>`）：远程期间 hub 自己也写了账本（不该有：远程接法下 hub 的账本只来自核心），或核心被别的 hub 写过。工具不替你改号，按这几步处理：① 在报告列出的 id 上两边各读一行比一比，确认是两条不同的用量（同一条用量只是列不同，就是版本不一致，先查版本）；② 在**写错的那一边**把它自己的那几行挪到两边都没用过的 id 上：`UPDATE pool_usage SET id = id + <两边最大 id 之和> WHERE id IN (…)`，Postgres 上再 `SELECT setval(pg_get_serial_sequence('pool_usage','id'), (SELECT MAX(id) FROM pool_usage))`；③ 再跑一次 `migrate`，那几行按新 id 补到对面，`conflict 0`。hub 在远程期间按 id 镜像核心的账本，所以挪的永远是不来自核心的那几行。
- 读数只按 `fleet_credential_quota` 认身份：从没读过额度的来源的读数不搬——远程接法下本来就没人读池子额度（P1 第二轮「中」第 2 条），读数切过去以后重新读。

**内嵌和中心代理为什么不变**：这是一个只有人手动跑才运行的子命令，不改任何路由、处理函数、启动路径和库表；hub、核心、中心代理的代码一处没改。store 加了 `OpenMoveEnd`（只给搬运用，两端各开各的）和 `CredMove`，写的都是核心自己的表（`TestCredMoveTablesNoDocs`：没有一张是推送文档读的表，所以不用唤醒推送）。

测试：`TestCredMoveDryRunThenMove`（dry-run 不写；搬完逐表核对；第二次一行不写）、`TestCredMoveKeepsNewerTarget`（核心里换过的来源不被覆盖；两边各改一次同一个来源是冲突、不覆盖、非零；核心的续期和 hub 的吊销合并）、`TestCredMovePrune`、`TestCredMoveLedgerIDs`（同 id 不同行是冲突；hub 按 id 镜像之后再搬只补新的；目标下一行不撞已用的 id）、`TestCredMoveDataKey`、`TestCredMoveContentAndReadings`、`TestCredMoveSourceUntouched`、`TestCredMoveTablesNoDocs`、`TestCredMoveRestoredSource`（删了重存的来源两个方向都赢旧的高 version）、`TestCredMoveKeyConflictWritesNothing`、`TestCredMoveDataKeyRewrapped`、`TestCredMoveComparesWhatItRead`（读之后目标续的来源、占的键不被覆盖，计 changed）、`TestCredMovePruneLimit`、`TestCredMoveSourceLive`、`TestCredMoveTargetExisting`、`TestMoveIdentity`、`TestCredMoveTablesClassified`（`corestore.Store` 每个方法实际写的表——从 store 的源码读出它和它调用的函数里的 `INSERT INTO` / `UPDATE` / `DELETE FROM`——要么搬、要么写明为什么不搬）、`TestCredMoveKeySourceMismatch`（一边有数据 key 行、一边没有，两个方向都不写）、`TestCredMovePruneSmallTable`（4 行删 2 行被拦；从空的核心库导回，来源和吊销一行不删）、`TestCredMoveRefusesHubTarget`、`TestCredMoveTargetLacksColumn`、`TestMoveOtherSessions`（Postgres 上别的会话被列出、搬运自己的不列）、`TestMoveOtherSessionsAnotherRole`（store，SQLite 和 Postgres 两条腿）；`TestCredMigrateRoundTrip`（api，真核心：内嵌带一个来源和一张通行证 → 搬进核心 → 核心解得开来源、远程接法下那张通行证核验通过 → 远程期间核心签新通行证、存新来源、吊销旧通行证 → 不导回就切回内嵌：新通行证是 unknown pass → `--back` 导回：新通行证有效、吊销还在、新来源租得出 → 再搬回核心：两张都有效）；`TestCredgateMigrateCLI`、`TestCredgateMigrateBackGuards`（`--back` 不加 `--yes` 不写、`--yes` 没有 `--hub-stopped` 拒绝、hub 答 200 拒绝、5xx 和没答上拒绝（`--hub-probe-unsure-ok` 放行，`--hub-sessions-ok` 不放行）、404 / 421 算停了、`--source-live` 和 `--back --yes` 一起拒绝、符号链接指到同一个库拒绝、核心已有来源时没有 `--yes` 拒绝、两个库填反拒绝）。BREAK-IT `credgate-cutover-unmoved`。

#### P2a 重新封存 hub 自己的密文

§8 第 8 条：内嵌时 hub 自己的封存（`hubSeal()`）就是保险箱，聊天副本（`hub_chat_mirrors.sealed`，一个人的 Codex 那份键是 `<主体>#codex`、封给同一个主体）、活页 key（`hub_partner_creds.enc_token`，`kind='livepage'`）、试用对话（`hub_trial_convos.sealed`）都封在保险箱 key 下；远程时 `hubSeal()` 只是 `CCQUOTA_FLEET_HUB_SEAL_KEY`。所以切换时这三张表的密文要从一把搬到另一把，切回内嵌时搬回来。

`ccquota credgate reseal-hub [--db] [--back] [--dry-run | --hub-stopped [--hub-url URL] [--hub-unsure-ok]] [--expect-target-fp FP] [--force] [--wait 30s]`，在 hub 的机器上、对 hub 的库跑（`--db` / `CCQUOTA_DB` / `CCQUOTA_DB_URL` 和 hub 读法一样；打开时不跑建表、迁移和回填，`store.OpenExisting`，SQLite 文件不存在就报错、不新建），**两把 key 都要在这条命令的环境里**：保险箱 key 照 hub 的读法，hub 自己的 `CCQUOTA_FLEET_HUB_SEAL_KEY`。保险箱 key **只读地打开**：KMS 时库里必须已经有包好的数据 key（`fleet_cred_key`），没有就拒绝，不生成、不重新包、不写审计行；`--wait` 内 KMS 没解开就退出 1、什么都没读。两把一样就拒绝（远程下 hub 的 key 不能是保险箱的，⑤b）。不带 `--back`：保险箱 key → hub 的 key（切到远程）；带：反过来（切回内嵌）。

每一行：目标 key 打得开就跳过（`already`：搬过了，或者之后用目标 key 写的）；源 key 打得开就解开、用目标 key 封（同一个主体、同一个用途）、写回——**只在这一行还是读到的那份密文时写**（`UPDATE … WHERE sealed = <读到的>`），之后又写过的不覆盖，计 `changed meanwhile`，退出 1，要再跑一次；两把都打不开的留着不动，计 `opens under neither`（不算失败）。每张表打印 `rows · moved · already · changed meanwhile · opens under neither`；`--dry-run` 只读、只解开，什么都不写。所以**可以重跑**，第二遍 `moved 0`。已经过期的（对话、副本过了 `expires_at`，活页 key 吊销了或过了 `until`）不读也不搬：hub 不会再打开它们。每次读 500 行；中途出错时，报告里到出错那一行为止的数都已经写好，再跑一次接着做。

**几道护栏**：
- 真写要 `--hub-stopped`（人确认这个库上所有 hub 副本都停了：内嵌的 hub 用保险箱 key 开、远程的用自己的 key 开，换到一半的它都当坏的）。给了 `--hub-url` 时探 `/healthz`：答 **200** 是 hub 还在服务，拒绝；答 404 / 421（hub 缩到 0 以后入口答的）算没有 hub；答 5xx 或别的（hub 启动中、过载也答 5xx）、**根本没答上**（DNS、TLS、超时）都说明不了什么，拒绝，除非 `--hub-unsure-ok`（这里只有探测这一项，§5.8 N2 一起改的）。所以给集群内的服务或 pod 地址。
- **钥匙指纹**：每次运行都打印两把 key 的指纹（`keys — vault key fp … · CCQUOTA_FLEET_HUB_SEAL_KEY fp …`：key 的 HMAC-SHA256 前 8 字节，十六进制，一点 key 都不带）。`--fingerprint` 只打印这里有的 key 的指纹就退出（KMS 时数据 key 从 `--db` 的 `fleet_cred_key` 解开），在 hub **之后要跑的环境**里跑它，把目标那把的指纹交给 `--expect-target-fp`：对不上就退出 1、什么都不写。防的是这条命令手里的 `CCQUOTA_FLEET_HUB_SEAL_KEY` 和之后部署给 hub 的不是同一把（打错、Secret 重建）——那样全部「moved」、退出 0，远程 hub 却一样都打不开；`--back` 时目标是保险箱 key，同理比对核心环境里的。
- **没有一行搬得动、剩下的全打不开**（`moved 0`，`opens under neither` 等于 `rows` 减 `already`——第一次跑是整张表，部分跑过之后是剩下的那些）时退出 1——多半是源 key 给错了、或者指错了库。剩下的确实是早就打不开的那几行（重跑时会这样）才加 `--force`。
- 写完以后**自动再读一遍**，还有要搬的就退出 1（这期间有人写过，hub 没真停）。

**为什么三样都重封，不只聊天副本**（§8 原话是「只有聊天镜像需要迁移」）：三张表同一种封法、同一段代码，多两张表不多一行逻辑；而不重封的代价都落在人身上——活页 key 打不开时 hub 会重新开通一次（`fleet_schedule_delivery.go`：一次外部调用，可能失败，失败就这次推送发不出去），试用对话打不开就是那个人回来时对话没了（最长 24 小时）。重封之后都不用发生。两把都打不开的行仍照原来的路子自己恢复：聊天副本下一次读到家机就替换，活页 key 重新开通，试用对话 24 小时内过期。

**什么时候跑**：在切换窗口里，**hub 停着的时候**（和 `credgate migrate` 的第二遍同一个窗口）。内嵌的 hub 还在服务时跑会把它自己还在用的密文换成它打不开的；远程的 hub 已经起来时跑，没换过来的那一刻它会把活页 key 当成打不开、重新开通（写回会被 `changed meanwhile` 挡住，不覆盖它新的，但白开通了一次）。切到远程：停 hub → `migrate` 第二遍 → `reseal-hub` → 带远程变量起 hub。切回：停 hub → `migrate --back` → `reseal-hub --back` → 去掉远程变量起 hub。切回时保险箱 key 照第 2 步只在核心上，要临时给这一条命令（KMS 时是 hub 机器上能解那个 KMS key 的身份；之后内嵌的 hub 本来就要拿回它）。

**内嵌和中心代理为什么不变**：只有人手动跑才运行的一个子命令；hub、核心、中心代理的路由、处理函数、启动路径和库表一处没改，`hubSeal()` 不变。store 加了 `HubSealedPage` / `SwapHubSealed`（只读写这三张表的那一列；`TestHubSealedTablesNoDocs`：没有一张是推送文档读的表，不唤醒推送）和 `OpenExisting`（只被这个子命令调用），api 加了 `ResealHub`（同上），credvault / hubseal 加了只读的 `Fingerprint`（没有别的调用方）。

测试：`TestHubSealedRowsAndSwap`（分页、过期 / 吊销的不读）、`TestHubSealedTablesNoDocs`、`TestHubSealedPageNoTable`（没有这几张表的库什么都不建）、`TestOpenExisting`（不存在的文件不建；已有的库照读）（store，SQLite 和 Postgres 两条腿）；`TestResealHubRoundTrip`（api：内嵌下三张表各有保险箱 key 封的行、另有一行两把都打不开 → dry-run 不写 → 重封后远程接法的 `hubSeal()` 打得开、第二遍 `moved 0` → 远程期间用 hub 的 key 写一行 → `--back` 后内嵌打得开五行，打不开的那行始终计数、不动）；`TestResealHubPages`（超过一页的行全搬、过期的跳过、一行都打不开的表说出来）；`TestCredgateResealCLI`（没有 hub 的 key、没有保险箱 key、两把一样都拒绝；不加 `--hub-stopped` 不写、hub 答 200 拒绝、入口的 404 算停了、503 拒绝、没答上拒绝（`--hub-unsure-ok` 放行）；`--fingerprint` 打印指纹、不带 key，`--expect-target-fp` 对不上不写、对上了照搬；dry-run、搬、自动再读、重跑、`--back`；key 给错时非零、`--force` 才过；输出里没有 key）、`TestHubResealWrongKeyPartial`（部分跑过之后剩下的全打不开也算 key 错）、`TestCredgateResealKMSNoKey`（KMS 下库里没有数据 key 就拒绝，什么都不装）。BREAK-IT `credgate-cutover-hub-sealed`。

### 最费工的部分和风险

1. **最费工：把选号和通行证校验搬出 hub/api。**
   - `sessionBindChoices` / `credPolicyFor` / `codexSelect` 依赖设置缓存、试用、备用、pod、组织池子。
   - `verifySessionCred` 依赖吊销、机器策略、服务 token、租户名单。
   - 要先把这些依赖整理成推送的策略和声明（§3.2），才能搬。估计占 ③ 的一半以上。
2. **吊销的即时性。** 今天 hub 写完设置，下一次 resolve 就看到。远程接法下变成「hub 推 → 核心存」：推失败要重试，期间状态陈旧。缓解：推送和设置写入在同一个处理里同步完成，失败就让设置写入报错，不悄悄成功。
3. **`limitMemo` 只在单个副本内有效。** 429 的记忆在多副本时不共享，今天就是这样。远程核心如果多副本，应该把它放进库里。见 §8。
4. **账本的读者很多**：套餐扣量、组织用量、管理页、静默告警、Review 的花费。每个都要改成读核心接口，漏一个就是读到空表。守卫的 store 计数就是这份清单。
5. **KMS 锁。** 远程核心有自己的锁状态，hub 要把「锁住」原样显示出来，不能当作「没有凭据」。
6. **延迟。** resolve 多一跳。中心代理本来就有 ≤ 30 秒的缓存，影响有限；机器租约每次多一跳，但调用频率低。

---

## 8. 已定的问题（发起方 2026-12-06 拍板，全部按「建议」定）

| # | 问题 | 已定 |
|---|---|---|
| 1 | 正式名字 | 「凭据网关」/ `credgate` / 子命令 `ccquota credgate`。 |
| 2 | 远程接法下通行证由谁签 | **核心签**，只签 fcp-h2（Ed25519）。fcp-h1（HMAC）只在内嵌时保留，P2 退役。理由：校验方（代理、转发机）只需要核心的公钥，hub 不再握签名钥匙。 |
| 3 | Claude 续期离开节点 | 给转发机加 Claude 换令牌路由，远程接法不支持 `node`（§5.6）。 |
| 4 | 机器的用量和读数直连核心还是经 hub | 经 hub 中转（§5.5）。 |
| 5 | 429 记忆（`limitMemo`）要不要跨副本 | 远程核心放进库里（带 TTL 的行）；内嵌保持今天的进程内存。 |
| 6 | `quota_snapshots` / `limit_snapshots` 的归属 | 池子账号的读数归核心（按凭据身份落行）；collector 采到的个人机器读数留 hub；看板读两边。② 把表拆开或者加 `source` 列，二选一，倾向加列（不动现有行）。③b 已加列：`limit_snapshots.source`，默认 `hub`（§7 ③b 第 3 条）。 |
| 7 | 用量记到哪个任务 | 声明带 `task: T<n>`（可选带 `repo`/`issue`），签发时写进通行证行。账本行多一列 `task`，旧的 repo/issue 列保留一个版本。 |
| 8 | hub 自己的封存（聊天镜像、LivePage key、试用对话）今天借用了保险库钥匙 | hub 另起一把封存钥匙，P2 做一次重新封存。试用对话 24 小时就过期，LivePage key 可以重新签发，只有聊天镜像需要迁移。④ 之前接口上先分开（守卫 (c) 组）。P2a：三样一起重封，不只聊天镜像（§7「P2a 重新封存 hub 自己的密文」）。 |
| 9 | 转发机通行证（frl1/frl2）归核心还是 hub | 归核心：它是「准许出门」的凭证，和上游访问同属一类。 |
| 10 | Bedrock 回落的开关和上限放在哪 | 调用方记录上。hub 的 `fleet.fallback.bedrock*` 设置变成推送。③b 已有记录（`BedrockCaller`），内嵌时由 hub 现填。 |
| 11 | 签发通行证和机器租约时要不要也判预算（今天不判） | 保持不判。行为不变，预算仍在 resolve 和报用量时判。 |
| 12 | 事件交付用拉还是推 | 拉（`/v1/gw/events?after=`）。核心不需要知道 hub 的地址，hub 停了也不丢事件。 |

---

## 9. ① 的接缝（#5858）

- `hub/credgate/credgate.go`：`Core` 接口（20 个方法）；`Embed(*credvault.Vault)`，每个方法原样转发给同名方法。vault 为 nil 时 `On()` 为 false，其余方法照旧以 nil 接收者调用，所以 nil 时的行为和改之前一模一样。
- 包里还重新导出了 hub 用到的保险库词汇：10 个类型别名、12 个常量、5 个错误变量、3 个函数。都是别名或同一个值，`errors.Is` / `errors.As` 和比较结果完全不变。
- `hub/api/cred_core.go`：`func (s *Server) cred() credgate.Core { return credgate.Embed(s.Vault) }`。每次调用都从字段现取，测试里换掉 `Server.Vault` 照样生效。
- 机械替换（行为不变）：
  - `s.Vault.<方法>(…)` → `s.cred().<方法>(…)`
  - `s.Vault.Refresher == nil` → `!s.cred().CanRefresh()`
  - `s.Vault.Refresher.Refresh(…)` → `s.cred().Refresh(…)`
  - 除封存那 5 个文件外，`s.Vault == nil` / `!= nil` → `!s.cred().On()` / `s.cred().On()`
  - `credvault.X` → `credgate.X`
- 结果：hub/api 不再有任何文件 import `hub/credvault`。`Server.Vault` 的类型写成 `*credgate.Vault`，是别名，同一个类型。
- **没有替换的**：`SealPerson` / `OpenPerson` 和守着它们的 `s.Vault == nil`（5 个文件）。它们不是核心，是 hub 自己的封存借用了保险库钥匙；放进核心接口会把非核心的东西算到核心头上。所以列入豁免 (c) 组，见 §8 第 8 条。
- **守卫** `hub/api/cred_core_guard_test.go`（`TestCredCoreSeam`）：
  - 用语法树扫描 hub/api 的每个非测试文件，按文件计三种绕过：
    - 读 `Server.Vault` 字段（cred_core.go 除外）
    - import `hub/credvault`
    - 以 `<x>.Store.<方法>` 的形式调用定义在核心存储文件里的 `*store.Store` 方法
    - （② 加）调用 `s.credStore()`：核心逻辑经核心自己的存储接口，但人还在 hub/api，③ 搬走
  - 计数必须和豁免名单逐个相等：多了说明有新的绕过，少了要求划掉。名单只减不增。
  - `CRED_CORE_GUARD_PRINT=1 go test ./api -run TestCredCoreSeam` 打印当前计数。
  - 已知局限：只认语法形式。把 `*store.Store` 放进局部变量再调（`st.X`）看不到；方法归属按「定义在哪个存储文件」算。核心存储文件里读 hub 表的方法单独排除（`notCoreStoreMethods`：① 是 `LeaseForWorker`，② 加了 4 个，见 §7 ②）。
- 不加环境变量、不加进程、不改路由、不改库表。
