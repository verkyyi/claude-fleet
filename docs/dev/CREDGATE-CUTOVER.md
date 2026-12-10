# 在用 hub 切远程（凭据网关）

把一台**正在服务的** hub 从内嵌核心切到远程核心（`ccquota credgate serve`），出事时切回来，两个方向都不丢数据。设计和每一步的理由见 [CRED-GATEWAY.md](CRED-GATEWAY.md)：§5（远程接法的线上形态）、§5.8（打开之前必须做完的）、§7「第一次在内部环境打开远程接法」（10 步）、「P2a 数据搬运和导回」「P2a 重新封存 hub 自己的密文」、§8（已定的问题）。本页只管**顺序、命令、核对点和回退点**。

切换的时间由发起人定。本页只是写下来的步骤，不会自动跑任何东西。

## 顺序

1. **内部 hub**：先切内部 hub，然后观察（A0–A3）。
2. **云上 hub 和各份中心代理**：内部 hub 观察完再切，做法相同（B）。
3. 任何一步不对，就停在那一步，从最近的回退点退回（R1 / R2）。

## 前提

- **同一个版本**：hub、核心、每一份中心代理都是同一个 `ccquota` 版本，而且包含 `ccquota credgate migrate` 和 `ccquota credgate reseal-hub`。`migrate` 两端要求同一个 schema；老核心没有暂挂（§7 第 9 步）。
- **§5.8 处理完**：§5.8 里没划掉的条目都已处理。第 9 步要求的告警已经到位：hub `/healthz` 上的 `credgate_push`、`credgate_push_failures`、`credgate_push_refused`、`credgate_push_behind_s` 已接进监控。
- **hub 库有快照**：窗口开始前做一份。PG 用云快照或 `pg_dump`，SQLite 用 `sqlite3 <库> ".backup <文件>"`。`migrate --back` 本身不需要它，它是最后的退路。
- **哪些 key 搬家**：

| key | 内嵌时在 | 远程时在 | 说明 |
|---|---|---|---|
| 保险箱 key：`CCQUOTA_FLEET_CRED_KMS_KEY_ID`（加 KMS 身份），或 `CCQUOTA_FLEET_CRED_KEY[_FILE]` | hub | **核心**（同一把） | 来源的密文原样搬过去，所以必须是同一把 key（P2a）。用 KMS 时，核心要有同一个 KMS key 的解密权限。`reseal-hub` 两个方向都要临时拿到它 |
| 通行证 key：`CCQUOTA_FLEET_SESSION_CRED_KEY`（轮换期还有 `_PREV`） | hub | **核心**（同一个值） | 换成别的值，在用的通行证全部「signature does not verify」 |
| 转发签名 key：`CCQUOTA_FLEET_RELAY_SIGN_KEY`（fcp-h2） | hub | **核心**（同一个值） | 同上 |
| `CCQUOTA_FLEET_HUB_SEAL_KEY` | —— | hub（新生成） | hub 自己的封存。不能是保险箱 key（第 7 步的 seal-probe / seal-check） |
| hub 的调用方 key 和声明私钥 | —— | hub（新的） | 第 5 步 |
| 代理的 key 和声明私钥 | —— | 每份中心代理（新的） | 第 5、8 步 |

回退到内嵌时，前三把 key 放回 hub 的环境：远程期间核心签出的通行证要靠它们在内嵌下核验。

## A. 内部 hub

### A0 准备（hub 照常服务）

照 CRED-GATEWAY.md「第一次在内部环境打开远程接法」第 1–5 步：

- 准备核心的机器和一个新库，核心的 key 用上表里 hub 的那几把；
- 配好监听，起核心；
- 加调用方 `hub`、`credproxy`，各发一把 key。

然后生成 hub 自己的封存 key，按第 7 步做一次 `seal-probe` / `seal-check`。

**核对点**

- 核心 `/healthz` 答 200。
- `ccquota credgate caller list` 里，全范围的调用方只有 hub 一个。
- `seal-check` 答「不是保险箱的 key」，退出码 0。
- 核心的启动日志说「credential vault on — the sources are held and refreshed here」，没有「locked」。

**回退**：hub 一点没动，停掉核心即可。

### A1 第一遍搬运（hub 照常服务）

```sh
# 在一台同时连得到两个库的机器上；PG 的地址放进环境变量，不出现在命令行里
export HUB_DB='postgres://…hub…'  CORE_DB='postgres://…core…'   # SQLite 就直接写路径
ccquota credgate migrate --hub env:HUB_DB --core env:CORE_DB --dry-run
ccquota credgate migrate --hub env:HUB_DB --core env:CORE_DB
```

**核对点**

- 退出码 0。
- 每张表第二行都是 `check: … still to move 0 · sample a/a — ok`，没有 `DIFFER`，`conflict` 全是 0。
- 记下最后一行的总用时。窗口里那一遍只搬增量，不会超过这个时间。
- 可选：在 hub 的机器上跑 `ccquota credgate reseal-hub --dry-run`（要两把 key，见 A2 第 3 步）看三张表各有多少行。`opens under neither` 应该是 0。

**回退**：不用退。核心库里的行在切换之前没有任何东西读。A1 可以重跑多少次都行。

### A2 切换窗口

1. **停 hub**（所有副本：k8s 缩到 0，或停掉进程）。**窗口从这里开始。**
   - 窗口里，新签通行证、续期、机器租约都答不了。
   - 在跑的会话靠中心代理的缓存继续：每个回答缓存 30 秒，核心或 hub 答不了时，按旧回答最多再撑 15 分钟（`STALE`）。
   - 窗口应该比这短得多。
2. **增量搬运**：命令和 A1 第二条一样。
   - 核对点：退出码 0，`still to move 0`，`conflict 0`。
   - 有冲突就停下，进 R1：它说明两边对同一行各写过一次，要人看。
3. **重新封存 hub 自己的密文**（§8 第 8 条）：在 hub 停下前的那个环境里跑（那个环境还拿着保险箱 key），加上新的 `CCQUOTA_FLEET_HUB_SEAL_KEY`：
   ```sh
   ccquota credgate reseal-hub --dry-run
   ccquota credgate reseal-hub
   ```
   - 核对点：退出码 0；`changed meanwhile 0`；三张表的 `moved` 加 `already` 等于 `rows`。`opens under neither` 大于 0 的行会照原来的方式自己恢复（CRED-GATEWAY.md「P2a 重新封存」），记下来就行。
4. **hub 换成远程的环境，然后起 hub**（第 7 步）：
   - 去掉保险箱 key、通行证 key、转发签名 key；
   - 加上 `CCQUOTA_FLEET_CREDGATE_URL`、`_KEY`、`_CALLER=hub`、`_SIGN_KEY`、`_ID`，以及 `CCQUOTA_FLEET_HUB_SEAL_KEY`。

   核对点：
   - 启动日志说「the credential gateway core runs on its own at …」「the credential vault is the credential gateway core's … this hub holds no vault key」「session passes are the credential gateway core's」。
   - `/healthz` 答 200，`credgate_push: ok`。
   - 用一个机器的 token 签一张通行证，答 200。

5. **中心代理，紧接着第 4 步全部切完**（第 8 步）。
   - 每一份：把 `CCQUOTA_CREDPROXY_HUB_URL` 改成核心的地址，`CCQUOTA_FLEET_CREDPROXY_TOKEN` 换成代理的 key，再加上 `CCQUOTA_CREDPROXY_CLAIMS_KEY`、`_CALLER=credproxy`、`_CORE_ID`。
   - 先切一份，核对点：用切换前签的一张通行证发一个请求，答 200，核心日志里有这份代理的 resolve。这一份没问题就**马上**切剩下的，不在这里观察。
   - **远程接法下 hub 不替代理转问核心**：还指着 hub 的代理，它的 `/v1/fleet/credproxy/resolve` 答 503「the hub cannot check this pass right now」（演练实测）。在跑的会话靠缓存撑，最多 15 分钟；新会话的第一个请求直接失败。所以对代理来说，窗口要算到最后一份代理切完。
   - 也不能在第 4 步之前切代理：核心收到 hub 推送的文档（策略、预算、机器）以后才判得了，而 hub 要起来以后才推。

   **窗口在所有代理切完时结束。**

**回退点 R1**（第 4 步的 hub 还没开始服务之前，任何一步出问题）：

- 第 3 步已经跑过：先在同一个环境里跑 `ccquota credgate reseal-hub --back`。
- 然后用原来内嵌的环境起 hub。

核心这段时间没有接过一个请求，所以不用导回；核心库留着，下次切换直接接着用。

### A3 核对，然后观察

- **当场核对**：照第 9 步的清单。
  - 一个会话从头到尾走一遍：签发、resolve、429 换号、兜底、报用量、超预算被拒、吊销后被拒。
  - 节点续期和 inspect 答 200。
  - 核心日志里每个拒绝一行，带码。
- **观察期**：多长由发起人定，建议至少跨过一次 4 小时的通行证寿命，再加一次正常的日间高峰。要盯的：
  - `/healthz` 的推送三项；
  - 核心日志里的拒绝码；
  - hub 库的 `pool_usage` 一直在涨（hub 每 5 秒按 id 拷一次核心的账本）；
  - 预算、组织上限照旧生效。

**回退点 R2**（远程期间的任何时候）——回到内嵌（第 10 步）：

1. **停 hub**，同时把每份中心代理指回 hub（换回内嵌时的环境，然后重启）。
   - 从这时起，没有任何东西再往核心写：hub 停了，代理也不再找核心。
   - 核心可以留着不停，它的库是下次切换的起点。
2. **导回**：
   ```sh
   ccquota credgate migrate --back --hub env:HUB_DB --core env:CORE_DB --dry-run
   ccquota credgate migrate --back --hub env:HUB_DB --core env:CORE_DB
   ```
   核对点：退出码 0，`still to move 0`，`conflict 0`。
3. **重封回保险箱 key**：
   - 在 hub 的环境里跑 `ccquota credgate reseal-hub --back`。远程时这个环境只有 hub 自己的 key，保险箱 key 只给这一条命令。用 KMS 时，就在一个有那个 KMS key 解密权限的身份下跑。
   - 核对点：退出码 0，`changed meanwhile 0`。
4. **hub 换回内嵌的环境，然后起 hub**：
   - 去掉 `CCQUOTA_FLEET_CREDGATE_*`；
   - 放回保险箱 key、通行证 key、转发签名 key，都是核心用的那几把，也就是原来 hub 的。
5. **核对**：
   - 远程期间签的一张通行证在 hub 上核验通过（`/v1/fleet/session-cred/verify`）；
   - 远程期间吊销的那张仍然是 revoked；
   - 远程期间存的来源在 `/v1/fleet/credentials` 里；
   - 用远程期间的通行证经中心代理发一个请求，答 200。

**再切过去**（从 R2 回来以后）：重新走 A1–A2，核心库还是原来那个。`migrate` 只搬回退以后新写的行；`reseal-hub` 和第一次一样跑。

## B. 云上 hub

内部 hub 观察完以后再切，A0–A3 原样再走一遍：

- 它有自己的核心和库，key 用它自己那几把；
- 调用方和 key 都是新发的；
- 它的每一份中心代理部署按 A2 第 5 步，紧接着 hub 全部切完。

**机器这一边不用改**：

- 机器的租约（`/v1/node/credentials`）、用量和读数（`/v1/node/usage`）、转发机通行证，都是「机器 → hub → 核心」（§5.5）；
- 托管机上的共用凭据代理也是向 hub 拿租约。

所以切换不动机器的配置。核对点：切换后找一台托管机，租约答 200，它的用量到得了 hub 的 `pool_usage`。回退和 A 一样：R1、R2 只动 hub 和中心代理。

## 演练记录（2026-12-10）

演练环境：本机回环、假上游、假订阅，没有用任何真订阅。

- **起点**：hub 库就是 P1 验收那套内嵌环境留下的库（带数据：两个来源、几张通行证、20 多行账本、绑定和审计）。另外按内嵌的封法种了 hub 自己的三样密文：两份聊天副本（一份是 `#codex`）、一个活页 key、一段试用对话。
- **核心库**：从 P1 的核心库复制，调用方保留，搬运涉及的表全部清空，等于做完了 A0。
- **key**：核心用 hub 的保险箱 key、通行证 key、转发签名 key。
- **用的二进制**：#5904（搬运）和 #5906（重新封存）合在一起编的 `ccquota`。

| 段 | 做了什么 | 结果 |
|---|---|---|
| 0 内嵌 | 签通行证 A，经中心代理发请求；存来源 echo | 200；hub 库有 2 个来源、3 张通行证、26 行账本 |
| 1 第一遍（hub 在服务） | `migrate --dry-run`，然后 `migrate`；之后签通行证 B、发请求、存来源 foxtrot | 15 张表全部 `ok`，冲突 0，用时 0.23 秒；B 200 |
| 2 窗口 | 停 hub → 增量 `migrate`（来源、通行证、账本、绑定、审计各补 1 行）→ `reseal-hub --dry-run` / `reseal-hub`（4 行全部 moved）→ 远程起 hub → 中心代理指向核心 | **窗口 1.1 秒**（停 hub 到远程 hub 和代理都换好）；试用对话改用 hub 自己的 key 才打得开；再跑 `reseal-hub` 是 `moved 0 · already 4`；A、B 在远程下 verify 通过，经代理请求 200 |
| 3 远程写新数据 | 核心签通行证 C、发请求；存来源 golf（进了核心）；在核心吊销 A | C 200；30 秒代理缓存过后 A 是 403；hub 库的账本按 id 跟上了核心（30 = 30） |
| 4 切回内嵌 | 停 hub 和代理 → `migrate --back`（来源 golf、通行证 C、绑定、审计各补 1 行；A 的吊销作为 update 1 合进来）→ `reseal-hub --back` → 内嵌起 hub，代理指回 hub | 窗口 1.2 秒；C 在内嵌下 verify 通过，经代理 200；A 仍是 revoked，403；四个来源都在；内嵌签的 D 200；试用对话又用保险箱 key 打得开 |
| 5 再切远程 | 停 hub → `migrate`（只补 D 和它带来的账本、绑定）→ `reseal-hub` → 远程起 hub，代理指向核心 | 窗口 1.1 秒；C、D verify 通过，经代理 200；A 仍是 revoked；核心签的 E 200 |

演练里看到的：

- **窗口的长短主要看 hub 自己重启要多久**。这套数据的增量搬运加重新封存不到 0.3 秒。真实库的增量那一遍不会超过 A1 那一遍的用时，A1 打印的每表用时就是估计窗口的依据。
- **活页 key 那一行在第一次进远程之后就被 hub 自己收掉了**（`revoked … converted`）：演练种的主体不是一个试用身份，hub 照它的规则把 key 撤了，所以后面两次重封这张表都是 0 行。这是 hub 原有的行为，不是重封造成的。第一次重封时那一行搬过去了，打得开。
- **回环环境的远程代理配置原来没有指假上游的变量**（内嵌那份有）。演练的第一次试跑里，远程期间的 6 个请求带着假令牌发到了真的上游，全部答 401。补上这几个变量以后重跑，上表是重跑的结果。这是环境本身的问题，不是产品的问题。以后在回环环境里验远程接法，代理的环境里要有 `CCQUOTA_CREDPROXY_ANTHROPIC_URL` / `_CODEX_URL` / `_BEDROCK_URL`。
- **远程 hub 不回答代理的老路径**：段 5 之后另做了一次，hub 照远程起、环境里留着代理的 token，代理指回 hub，两张有效的通行证经代理都答 503「the hub cannot check this pass right now」。A2 第 5 步因此改成「紧接着第 4 步全部切完」。
- 通行证吊销记在 `fleet_session_creds` 那一行上，不是 `fleet_cred_revocations`（那张表记的是机器和人的吊销）。所以导回时 A 的吊销算作 `fleet_session_creds` 的一次 update。
