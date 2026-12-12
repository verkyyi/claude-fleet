# 在用 hub 切远程（凭据网关）

把一台**正在服务的** hub 从内嵌核心切到远程核心（`ccquota credgate serve`），出事时切回来，两个方向都不丢数据。设计和每一步的理由见 [CRED-GATEWAY.md](CRED-GATEWAY.md)：§5（远程接法的线上形态）、§5.8（打开之前必须做完的）、§7「第一次在内部环境打开远程接法」（10 步）、「P2a 数据搬运和导回」「P2a 重新封存 hub 自己的密文」、§8（已定的问题）。本页只管**顺序、命令、核对点和回退点**。

切换的时间由发起人定。本页只是写下来的步骤，不会自动跑任何东西。

## 顺序

1. **内部 hub**：先切内部 hub，然后观察（A0–A3）。
2. **云上 hub 和各份中心代理**：内部 hub 观察完再切，做法相同（B）。
3. 任何一步不对，就停在那一步，从最近的回退点退回（R1 / R2）。
4. **恢复 hub 的库（从备份、快照或任何更早的状态）时，所有 hub 副本都停着；恢复完再起。** 原因：hub 判断「核心的下限是不是这个库的」靠的是每个副本自己的记忆（见过核心立这张表的下限、读到过的最高版本，CRED-GATEWAY.md §5.8「#5919 第二轮核对」）。副本不停、库在它底下换回去，而恢复后的计数器又不低于它记得的最高版本时，它认不出库回退了：没时间读下限的签发 / 续期会按核心留着的（可能比恢复后的库更松的）文档放行，最多到下一趟后台推送（约 30 秒）跳过计数器为止。重启后的副本什么都不记得，不信任核心的下限，没时间读就让那次调用失败（fail closed），所以先停后起是安全的。

## 前提

- **闸门：§5.8 清空之前，任何在用环境——内部 hub 也算——都不设 `CCQUOTA_FLEET_CREDGATE_URL`。** 本页不是打开的许可，只写打开那天怎么做。以 CRED-GATEWAY.md 的文字为准，每条划掉才算。下面是按 master（2026-12-10，#5917、#5916 和 #5918 合进之后）核对的状态：
  - **还挡着的**：没有。
  - **已关，不再挡**（除了推送告警，都在 §5.8 里划掉了，测试写在各条里）：#5916 关掉的「【P1 验收】推送滞后」（L1 下限 + 按正文和版本抬、L4、L10、L11，含 #5916 第一轮核对的 M1、M2、L-a–L-e、L-g；L-f 写在 §5.8，不挡）；#5918 关掉的 #5916 第二轮核对的 M-F1（下限高过 hub 的计数器）、M-F2（抬版本占签发预算）、M-F3（抬版本和同版本推送争）和低危 L-1、L-B、L-4、L-6、L-D；#5919 关掉的 #5918 第二轮核对的 G1（慢核心上读下限 503）和低危 G-a–G-e（G-f 写在 §5.8，不挡）；#5894 / #5896 的 M1、M-b、R1–R7；#5900 关掉的 #5896 第二轮 M1、L1–L7；#5910 关掉的 #5900 第二轮 **H1**、**M-A**、**M-B**（第二版）、L1、L2 和「#5910 核对留下的」几条；推送告警（`credgate_push_refused` / `_failing` / `_ingress`：不是 §5.8 的条目，写在 CRED-GATEWAY.md §7「第一次在内部环境打开远程接法」第 9 步的「hub 的告警通道（P2b）」里，含 #5909 核对第一轮的两条和最后核对的低危、入口与核心超时交替时的迟滞，测试 `TestCredPushAlertIngress`、`TestCredRefusedAlertHoldsAcrossFailedPasses`）；P2b 的管理员导入、个人订阅登录、`put` 探测（#5908）和核心读池子额度（#5903）；P2a 搬运工具的 N1–N4、N8（#5914 的修法由 #5915 落到 master：#5914 合进的是 `credgate-migrate` 分支，那时 #5904 已经把那个分支合进 master，修法没到 master）；#5917 关掉的两条：「#5900 第二轮核对留下的」低危（不相干的入口键不再让闸门里的管理写入撤销、答 503，入口键的日志按键 10 分钟一行；`TestCredPushGateUnrelatedIngress`、`TestCredIngressLogPerKey`），§7「留给 P2 的」守卫 (b)（核过代码：远程下任务执行器和服务运行的通行证由核心的 `MintPass` 签、由核心吊销，hub 不写行；剩下的只是内嵌那条路，不挡打开远程；`TestRemoteHubPass`）。
  - 写着「已定」「取舍，不改行为」「已知、不改」的不挡，但要知道它们。最要紧的一条：入口键过了窗口一律挂上，WAF 误伤一份全队文档的放宽时，默认 5 分钟后全队 503——靠下面的 `credgate_push_ingress` 告警发现。
- **告警**：第 9 步要求的已经到位：hub `/healthz` 上的 `credgate_push`、`credgate_push_failures`、`credgate_push_refused`、`credgate_push_behind_s`、`credgate_push_refused_oldest_s` 已接进监控；hub 自己的告警通道（P2b，`api/cred_push_alerts.go`）起的 `credgate_push_refused`、`credgate_push_failing`、`credgate_push_ingress`（主题 `core`）配了通知、推得到管理员。代码只把它们写出来、起告警，没人看就等于没有。
- **同一个版本**：hub、核心、每一份中心代理都是同一个 `ccquota` 版本，而且包含 `ccquota credgate migrate` 和 `ccquota credgate reseal-hub`（本页用到的参数都要有：`migrate` 的 `--source-live`、`--prune`、`--yes`、`--replace-core-key`、`--hub-stopped`、`--hub-url`、`--hub-probe-unsure-ok`、`--hub-sessions-ok`（#5914 的修法，要包含本页这次改动的 PR），`reseal-hub` 的 `--hub-stopped`、`--hub-url`、`--hub-unsure-ok`、`--fingerprint`、`--expect-target-fp`；`ccquota credgate migrate -h` / `reseal-hub -h` 看得到就是有）。理由（§7 第 9 步）：
  - `migrate` 两端要求同一个 schema，`--back` 打开 hub 的库不跑建表，缺列就拒；
  - 老核心没有暂挂（`gw.HoldStale`），hub 每趟一行 WARNING；
  - 老核心没有下限和同正文抬版本（`gw.FloorPolicy` / `gw.FloorBudget`、`gw.BumpPolicy` / `gw.BumpBudget`，#5916），hub 记一行 WARNING（10 分钟问一次）、照旧信任旧版本（§5.8 L1 对它不关）；hub 的计数器回退（从备份恢复）时老核心也答不出下限，推送那一趟只能靠核心持有的文档版本跳过去（§5.8 M-F1）；新 hub 对老核心的 bump 回答会读错（老核心同版本别的正文答 `BumpNewer`，§5.8 M-F3）；
  - 老核心把 hub 解除暂挂时带的**负 ttl**（「多久以前看到收下」）当成普通解除，会撤掉之后另一副本新声明的暂挂；
  - 老核心对空正文不答 400 `args`；
  - 老中心代理把 `credgate_stale` 答成 **403**（应该是可重试的 503），暂挂期间在跑的会话会被当成被拒。
    中心代理只要求**不低于下限**（认 `retryable` 的版本，README「版本」）：够下限的代理把核心标了 `retryable` 的任何回答
    都当 503 重试，所以切换以后列车升了 hub 和核心、深圳那份代理落后几个版本也不会 403。
- **hub 库有快照**：窗口开始前做一份。PG 用云快照或 `pg_dump`，SQLite 用 `sqlite3 <库> ".backup <文件>"`。`migrate --back` 本身不需要它，它是最后的退路。
- **哪些 key 搬家**：

| key | 内嵌时在 | 远程时在 | 说明 |
|---|---|---|---|
| 保险箱 key：`CCQUOTA_FLEET_CRED_KMS_KEY_ID` 加 `CCQUOTA_FLEET_CRED_KMS_REGION`（或 `_ENDPOINT`）和 KMS 身份，或 `CCQUOTA_FLEET_CRED_KEY[_FILE]` | hub | **核心**（同一把） | 来源的密文原样搬过去，所以必须是同一把 key（P2a）。用 KMS 时，核心要有同一个 KMS key 的解密权限。`reseal-hub` 两个方向都要临时拿到它 |
| 通行证 key：`CCQUOTA_FLEET_SESSION_CRED_KEY`（轮换期还有 `_PREV`） | hub | **核心**（同一个值） | 换成别的值，在用的通行证全部「signature does not verify」 |
| 转发签名 key：`CCQUOTA_FLEET_RELAY_SIGN_KEY`（fcp-h2） | hub | **核心**（同一个值） | 同上 |
| 借用别的 hub 的来源：`CCQUOTA_FLEET_CRED_UPSTREAM_URL` 加 `_TOKEN_FILE`（设了才有） | hub | **核心**（同一个地址、同一个 token） | 远程接法下由核心借、核心续（启动日志「borrowed Codex accounts lease from upstream …」在核心上，hub 上不再出现）。核心没有它，借来的来源过了 access 的有效期就续不上。`CCQUOTA_FLEET_CLAUDE_TOKEN_URL` / `_CODEX_TOKEN_URL` / `CCQUOTA_FLEET_CRED_MIN_TTL` 设过的也一样跟着搬（CRED-GATEWAY.md §1.5） |
| `CCQUOTA_FLEET_HUB_SEAL_KEY` | —— | hub（新生成） | hub 自己的封存。不能是保险箱 key（第 7 步的 seal-probe / seal-check） |
| hub 的调用方 key 和声明私钥 | —— | hub（新的） | 第 5 步 |
| 代理的 key 和声明私钥 | —— | 每份中心代理（新的） | 第 5、8 步 |

回退到内嵌时，前三把 key 放回 hub 的环境：远程期间核心签出的通行证要靠它们在内嵌下核验。

## A. 内部 hub

### A-1 hub 先升到同一个版本（仍是内嵌，照常服务）

上面「同一个版本」的那个版本，hub 先升上去，接法不变（还是内嵌、环境不改）。理由：`migrate` 和 `reseal-hub` 在 hub 的老版本里没有；升级时 hub 会跑一次 schema，`migrate --back` 要求两端同一个 schema。真实库副本演练时，内部 hub 比要用的版本旧，正好是这种情况。

**核对点**：`ccquota version` 和核心的一样；`ccquota credgate migrate -h`、`reseal-hub -h` 里有本页用到的参数；hub `/healthz` 200。

**回退**：换回原来的版本之前，先看两个版本之间的 store 迁移有没有删表、删列；有的话，从前提里那份 hub 库快照恢复。

### A0 准备（hub 照常服务）

照 CRED-GATEWAY.md「第一次在内部环境打开远程接法」第 1–5 步：

- 准备核心的机器和一个新库，核心的 key 用上表里 hub 的那几把（内部 hub 第一次切换时放哪、怎么起，见下面「第一次切内部 hub 时核心放哪」）；核心设 `CCQUOTA_CREDGATE_QUOTA=direct`（池子额度远程时由核心读，CRED-GATEWAY.md §5.6 末尾）；
- 配好监听，起核心；
- 加调用方 `hub`、`credproxy`，各发一把 key。

然后生成 hub 自己的封存 key，按第 7 步做一次 `seal-probe` / `seal-check`。

**核对点**

- 核心 `/healthz` 答 200。
- `ccquota credgate caller list` 里，全范围的调用方只有 hub 一个。
- `seal-check` 答「不是保险箱的 key」，退出码 0。
- 核心的启动日志，按保险箱 key 的两种模式分别看：
  - **裸 key**（`CCQUOTA_FLEET_CRED_KEY[_FILE]`）：「credgate: credential vault on — the sources are held and refreshed here」。
  - **KMS**（`CCQUOTA_FLEET_CRED_KMS_KEY_ID` 加 `_REGION` / `_ENDPOINT`）：先「credential vault on, key in KMS … — locked until KMS unwraps it」，几秒内跟一行「credvault: vault unlocked — …」，之后没有「ALERT vault LOCKED」。空库上它这时生成的是**核心自己的**数据钥匙，A1 搬过去 hub 的以后要重启（见 A1）。

**回退**：hub 一点没动，停掉核心即可。

#### 第一次切内部 hub 时核心放哪

**这一节只影响内部 hub。** 云上 hub 的环境、库、中心代理和所有机器的配置都不动；内部 hub 的核心是它自己的核心、自己的库、自己的调用方，云上 hub 不连它。

**放法**：核心和内部 hub **放在同一台主机上**，是两个进程。

- **独立的库**：核心用自己的库，不和 hub 共用库文件，也不共用数据库。SQLite 就是一个新文件（`CCQUOTA_CREDGATE_DB`），不在 hub 的数据目录里；Postgres 就是一个新库加它自己的账号（核心环境里的 `CCQUOTA_DB_URL`），hub 的账号连不上它。`migrate` 也按库的身份拒绝两端是同一个库。
- **只听本机回环或私网地址**：hub 在同一台上，所以默认的 `127.0.0.1:8790` 就够，hub 的 `CCQUOTA_FLEET_CREDGATE_URL=http://127.0.0.1:8790`。中心代理也在这台上，同样走回环；代理在别的机器上时，核心改听私网地址，而且必须自己起 TLS（`--tls-cert` / `--tls-key`）——`credgate serve` 绑非回环地址又没有 TLS 就拒绝启动。不听 `0.0.0.0`、不听公网地址，也不经入口暴露。
- **单独的系统用户**（能做到就做）：核心用一个只给它的用户跑，数据目录和 key 文件只有这个用户读得到。同一台主机上隔离靠的是用户、目录权限和库，不是机器；这是第一次切内部 hub 时的取舍，云上的正式核心是单独部署的（下面最后一段）。
- **密钥从文件读**：保险箱 key、通行证 key、转发签名 key 都有 `_FILE` 的读法（`CCQUOTA_FLEET_CRED_KEY_FILE`、`CCQUOTA_FLEET_SESSION_CRED_KEY_FILE`、`CCQUOTA_FLEET_RELAY_SIGN_KEY_FILE`），值不进服务定义、不进命令行。key 文件的目录 0700、文件 0600，属主是核心的用户。值就是 hub 今天用的那几把（上面「哪些 key 搬家」），文件里只有值，末尾换行无所谓。用 KMS 时保险箱那一项是 `CCQUOTA_FLEET_CRED_KMS_KEY_ID` + `_REGION` / `_ENDPOINT` 加 KMS 身份，不是文件。

下面的目录和名字是示例，换成你的。数据目录里放库，`keys/` 里放 key 文件：

```
<数据目录>/                 0700  核心的用户
<数据目录>/credgate.db      核心第一次启动时建（SQLite 还有 -wal / -shm）
<数据目录>/keys/            0700
<数据目录>/keys/cred.key    0600  保险箱 key（裸 key 时）
<数据目录>/keys/session.key 0600  通行证 key
<数据目录>/keys/relay.key   0600  转发签名 key（用 fcp-h2 时）
```

**macOS（launchd）**：一个 LaunchDaemon，`/Library/LaunchDaemons/<标签>.plist`，属主 root、0644：

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string><标签></string>
  <key>UserName</key><string><核心的用户></string>
  <key>ProgramArguments</key><array>
    <string><ccquota 的路径></string><string>credgate</string><string>serve</string>
  </array>
  <key>EnvironmentVariables</key><dict>
    <key>CCQUOTA_CREDGATE_LISTEN</key><string>127.0.0.1:8790</string>
    <key>CCQUOTA_CREDGATE_ID</key><string><核心 id></string>
    <key>CCQUOTA_CREDGATE_DB</key><string><数据目录>/credgate.db</string>
    <key>CCQUOTA_CREDGATE_QUOTA</key><string>direct</string>
    <key>CCQUOTA_FLEET_CRED_KEY_FILE</key><string><数据目录>/keys/cred.key</string>
    <key>CCQUOTA_FLEET_SESSION_CRED_KEY_FILE</key><string><数据目录>/keys/session.key</string>
    <key>CCQUOTA_FLEET_RELAY_SIGN_KEY_FILE</key><string><数据目录>/keys/relay.key</string>
  </dict>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>StandardOutPath</key><string><日志目录>/credgate.log</string>
  <key>StandardErrorPath</key><string><日志目录>/credgate.log</string>
</dict></plist>
```

起：`sudo launchctl bootstrap system /Library/LaunchDaemons/<标签>.plist`；看：`sudo launchctl print system/<标签>`；重启（A1 用 KMS 时要的那次）：`sudo launchctl kickstart -k system/<标签>`。

**Linux（systemd）**：`/etc/systemd/system/credgate.service`：

```ini
[Unit]
Description=credgate core (internal hub)
After=network-online.target

[Service]
User=<核心的用户>
ExecStart=<ccquota 的路径> credgate serve
Environment=CCQUOTA_CREDGATE_LISTEN=127.0.0.1:8790
Environment=CCQUOTA_CREDGATE_ID=<核心 id>
Environment=CCQUOTA_CREDGATE_DB=<数据目录>/credgate.db
Environment=CCQUOTA_CREDGATE_QUOTA=direct
Environment=CCQUOTA_FLEET_CRED_KEY_FILE=<数据目录>/keys/cred.key
Environment=CCQUOTA_FLEET_SESSION_CRED_KEY_FILE=<数据目录>/keys/session.key
Environment=CCQUOTA_FLEET_RELAY_SIGN_KEY_FILE=<数据目录>/keys/relay.key
Restart=always
RestartSec=2
UMask=0077
NoNewPrivileges=yes

[Install]
WantedBy=multi-user.target
```

起：`sudo systemctl daemon-reload && sudo systemctl enable --now credgate`；看：`systemctl status credgate`；重启：`sudo systemctl restart credgate`。日志进 journal：`journalctl -u credgate`。

**容器**（hub 的镜像就有 `ccquota`，但它的 ENTRYPOINT 固定是 `ccquota hub --addr 0.0.0.0:8787 --db /data/ccquota.db`（`tokenledger/Dockerfile`）：不换入口，`docker run … <镜像> credgate serve` 起来的是一个 hub，不是核心，加上 `--network host` 就在所有网卡的 8787 上开了一个空库的 hub。所以一定要 `--entrypoint ccquota`，后面跟 `credgate serve`，和 `deploy/k8s/credgate/base/deployment.yaml` 的 `command: ["ccquota", "credgate", "serve"]` 一样）：用主机网络，核心在容器里也只听 `127.0.0.1`——不用 `-p` 发布端口：容器里听 `0.0.0.0` 是非回环地址，没有 TLS 会拒绝启动。

```sh
docker run -d --name credgate --restart unless-stopped --network host \
  --entrypoint ccquota \
  --user <核心的 uid>:<gid> --read-only --tmpfs /tmp \
  -v <数据目录>:/data -v <数据目录>/keys:/keys:ro \
  -e CCQUOTA_CREDGATE_LISTEN=127.0.0.1:8790 -e CCQUOTA_CREDGATE_ID=<核心 id> \
  -e CCQUOTA_CREDGATE_DB=/data/credgate.db -e CCQUOTA_CREDGATE_QUOTA=direct \
  -e CCQUOTA_FLEET_CRED_KEY_FILE=/keys/cred.key \
  -e CCQUOTA_FLEET_SESSION_CRED_KEY_FILE=/keys/session.key \
  -e CCQUOTA_FLEET_RELAY_SIGN_KEY_FILE=/keys/relay.key \
  <hub 的镜像> credgate serve
```

起来以后核对：日志里是 `core <核心 id> listening on 127.0.0.1:8790`，主机上 8787 没有新的监听（有就是起成了 hub，马上 `docker rm -f credgate`）。日志：`docker logs credgate`。`--network host` 只在 Linux 上是主机的回环；macOS 上用 launchd 那份，不用容器。

三份都一样的：不用 fcp-h2 就去掉 `CCQUOTA_FLEET_RELAY_SIGN_KEY_FILE` 那一项（指着一个不存在的文件会读失败）。库在核心第一次启动时建，之后才跑 A0 的 `caller` / `key` 命令（命令在同一台主机上、用核心的用户、加 `--db <数据目录>/credgate.db`）。用 KMS 时去掉 `CCQUOTA_FLEET_CRED_KEY_FILE`，加 KMS 那几项。

**日志**：核心只写标准错误；launchd 那份写进 `<日志目录>/credgate.log`（目录 0700，用 newsyslog 之类轮转），systemd 进 journal，容器进 `docker logs`。日志里没有 key 和令牌：拒绝只有码和 ref（§5.8「错误原文过线」）。

**备份**：
- SQLite：核心在跑也可以，`sqlite3 <数据目录>/credgate.db ".backup '<备份目录>/credgate-<日期>.db'"`；Postgres：`pg_dump` 核心自己那个库。A1 之后做一份，A2 之后再做一份，观察期每天一份。
- 备份里有封存好的来源和通行证行：备份目录 0700、文件 0600，和 key 文件分开放——拿到备份没有 key 打不开，两样放一起就等于什么都没封。
- key 不用另备：就是 hub 今天那几把，它们原来在哪就在哪备。

**停掉**：
- A0 / A1 期间（hub 还是内嵌）：随时停，什么都不影响。
- A2 之后（hub 是远程）：**不能直接停**。核心停了，内部 hub 签不出通行证、续不了期，中心代理靠缓存最多撑 15 分钟。先走 R2 切回内嵌，再停。
- 停的命令：`sudo launchctl bootout system/<标签>`；`sudo systemctl disable --now credgate`；`docker stop credgate`。

**删除**（只在切回内嵌、R2 第 6 步核对过、也不打算再切过去之后）：
1. 照上面停掉，再删服务定义（plist、unit 文件、容器）。
2. 删 `<数据目录>`（库、key 文件的副本）和备份。key 的原件在 hub 那边，删的只是核心这份副本。
3. hub 的环境里去掉 `CCQUOTA_FLEET_CREDGATE_*`（R2 第 5 步已经做了）、调用方 key 和声明私钥的文件。
4. 还要再切的话不删：核心库是下次切换的起点（「再切过去」）。

**观察一天之后**：内部 hub 远程跑满至少一天（跨过一次 4 小时的通行证寿命和一次日间高峰，A3 的那些项都没问题），再切云上 hub。云上 hub 的正式核心用 [`deploy/k8s/credgate/`](../../deploy/k8s/credgate/README.md) 那套部署——它自己的 Deployment、PVC 或 Postgres 库、Secret、TLS 证书，不复用内部 hub 的核心和库——然后照 B 走。内部 hub 的核心留在它那台主机上，不搬到云上。

### A1 第一遍搬运（hub 照常服务）

**本页所有 `migrate` 的数据库角色**：PG 上 `HUB_DB` 用 **hub 自己的那个数据库角色**，或者一个带 `pg_read_all_stats` 的角色。`migrate --back` 写 hub 的库之前会查这个库上还有谁连着（`pg_stat_activity`）；换一个既不是超级用户、也没有 `pg_read_all_stats` 的角色，读不到 hub 那些会话的详情（`backend_type`、状态、语句都读不到；pid、角色名、`application_name` 谁都看得见），工具只能把它们列成「读不到的会话」（带 pid、角色、application_name）、拒绝。没有角色（`usename` 为 NULL）的是 PG 自己的进程（autovacuum 之类），不算——hub 在不在里面说不清（CRED-GATEWAY.md §5.8「P2a 搬运工具」N1）。

```sh
# 在一台同时连得到两个库的机器上；PG 的地址放进环境变量，不出现在命令行里
export HUB_DB='postgres://…hub…'  CORE_DB='postgres://…core…'   # SQLite 就直接写路径
ccquota credgate migrate --hub env:HUB_DB --core env:CORE_DB --source-live --prune --dry-run
ccquota credgate migrate --hub env:HUB_DB --core env:CORE_DB --source-live --prune
```

- `--source-live`：hub 还在服务，读完之后它写的行由核对报出来（`(source live: N row(s) moved on since the read …)`），不算失败；窗口里那一遍再核。
- `--prune`：第一次切换时核心库是空的，没有可删的；**再切一次**（从 R2 回来）时，回到内嵌以后在 hub 上删掉的来源、解除的吊销要在核心也删掉。
- 核心库已经有来源时（再切一次），第二条还要加 **`--yes`**；不加就拒绝。先看 dry run 的两端对不对。
- 两个库填反了（`--core` 指到 hub 的库）会被拒绝：目标里有机器或人的行就不是核心的库。

**核对点**

- 退出码 0；`conflict` 全是 0；没有 `prune refused`、`changed meanwhile`。
- 每张表第二行是 `check: … — ok`；`still to move` 大于 0 的只能是带着 `source live` 那一行的表。
- 记下最后一行的总用时。窗口里那一遍只搬增量，不会超过这个时间；整趟的截止是 `--timeout`（默认 1 小时），中途断了已经提交的是整批，重跑即可。
- **用 KMS 时**：核心在 A0 空库上起过、生成了它自己的数据钥匙，第一次跑会被拒，说核心库里有一把自己的钥匙、要 `--replace-core-key`。先确认核心配的就是 hub 的那个 KMS key、有它的解密权限（A0 的「哪些 key 搬家」），再给两条命令都加上 `--replace-core-key` 重跑。输出里有「fleet_cred_key: the target's own data key sealed nothing and was replaced (--replace-core-key) — restart the core」。**马上重启核心**，再看一次 A0 的 KMS 日志（unlocked、没有 LOCKED）。不重启，核心手里还是它自己那把数据钥匙，搬过去的来源它打不开。裸 key 没有这一行，不用重启。
- 可选：在 hub 的机器上跑 `ccquota credgate reseal-hub --dry-run`（要两把 key，见 A2 第 3 步）看三张表各有多少行。`opens under neither` 大于 0 的行和 A2 第 3 步一样处理：记下数目，它们会照原来的方式自己恢复。

**回退**：不用退。核心库里的行在切换之前没有任何东西读。A1 可以重跑多少次都行。

### A2 切换窗口

下面的 `--hub-url` 一律给 hub 的**直连地址**（k8s 的 Service 或一个 pod 的地址；容器或进程就是它监听的本机地址），不给经入口的公网地址：hub 缩到 0 以后入口还在，答的是它自己的 404 / 503。工具把 `/healthz` 的 **200** 当「hub 还在服务」、只把 **404 / 421** 当没有 hub；5xx（hub 启动中、过载也这么答）、别的回答、根本连不上（连接被拒、DNS、TLS、超时）都算说不清、拒绝。

**hub 真停了以后，直连地址答的就是「连接被拒」**（真实库副本演练实测：停掉的进程、停掉的容器都是这样；k8s 上没有 pod 的 Service 也一样，入口才会答 404）。所以探测这一项，正确的做法是：

1. 按部署方式确认一个副本都不剩：k8s `kubectl get pods` 里没有 hub 的 pod（包括 Terminating 的）；容器 `docker ps` 里没有 hub 的容器；进程看那个端口没有监听（`lsof -iTCP:<端口> -sTCP:LISTEN`）。
2. 再跑命令，加上 `--hub-probe-unsure-ok`（`reseal-hub` 上叫 `--hub-unsure-ok`）。输出里那一行是「did not answer (… connection refused) — … taken as stopped」。

探测答 200（hub 还在）照样拒绝，这个旗子不放过它。**没有先做第 1 步就不要加这个旗子**；命令退出非 0 就停在这里，不要往下起 hub（照 R1 退）。

1. **停 hub**（所有副本：k8s 缩到 0，或停掉进程）。**窗口从这里开始。**
   - 窗口里，新签通行证、续期、机器租约都答不了。
   - 在跑的会话靠中心代理的缓存继续：每个回答缓存 30 秒，核心或 hub 答不了时，按旧回答最多再撑 15 分钟（`STALE`）。
   - 窗口应该比这短得多。
2. **增量搬运**：先确认 hub 的库**没有别的写入者**——每个副本都停了（k8s 看 `kubectl get pods` 里没有 hub 的 pod，包括 Terminating 的），没有别的进程、cron、管理脚本连着它写。然后：
   ```sh
   ccquota credgate migrate --hub env:HUB_DB --core env:CORE_DB --prune --dry-run
   ccquota credgate migrate --hub env:HUB_DB --core env:CORE_DB --prune --yes
   ```
   - `--yes`：A1 之后核心库里已经有来源，往一个有来源的核心库写要它。
   - 数据库角色同 A1（hub 自己的，或带 `pg_read_all_stats` 的）。
   - 不加 `--source-live`：hub 停了，读完之后再有行变就是有东西还在写，要失败。
   - `--prune`：A1 之后在 hub 上删掉的来源、解除的吊销，核心那边也删掉。不加，删掉的来源会在核心复活、解除的吊销还在。
   - 核对点：退出码 0；每张表 `still to move 0`、`conflict 0`、`changed meanwhile` 没有；来源和吊销两张表那一行写的是 `delete N`（不是 `only-target N`），N 和 dry run 说的一样，也和 A1 之后你知道的删除对得上。
   - `prune refused`：一张表要删的超过它的五分之一（至少允许 1 行、最多 50 行），或者源里一个来源都没有。先看 dry run 列的是不是真的该删——多半是指错了库。小表删两三行也会拦（4 行删 2 行），确认了才加 `--force`。
   - 有冲突就停下，进 R1：它说明两边对同一行各写过一次，要人看。账本（`pool_usage`）的 id 冲突见 CRED-GATEWAY.md「P2a 数据搬运和导回」里的处理步骤。
3. **重新封存 hub 自己的密文**（§8 第 8 条）：在 hub 停下前的那个环境里跑（那个环境还拿着保险箱 key），加上新的 `CCQUOTA_FLEET_HUB_SEAL_KEY`：
   ```sh
   # 先在第 4 步要部署给 hub 的环境里取 hub 自己那把 key 的指纹（见下面「--fingerprint 在哪跑」）
   ccquota credgate reseal-hub --fingerprint          # → CCQUOTA_FLEET_HUB_SEAL_KEY fp <16 位>
   # 再在这一步的环境里
   ccquota credgate reseal-hub --dry-run
   ccquota credgate reseal-hub --hub-stopped --hub-url http://<hub 的直连地址> --hub-unsure-ok --expect-target-fp <上面的 16 位>
   ```
   - **`--fingerprint` 在哪跑**：k8s 上用一个一次性 Pod，挂第 4 步要给 hub 的那份**新的** Secret（`CCQUOTA_FLEET_HUB_SEAL_KEY`），hub 的镜像，命令就是上面那一行；它只读这一把 key，不连库、不需要保险箱 key，跑完删掉。不是 k8s 的，就在第 4 步起 hub 用的那份环境文件下跑。不要在这一步自己的环境里取——那比的是它自己，什么都没核。
   - `--expect-target-fp`：要搬去的那把 key（这里是 `CCQUOTA_FLEET_HUB_SEAL_KEY`）的指纹不是这个就退出 1、一行不写。防的是这条命令手里的 key 和第 4 步部署的不是同一把（打错、Secret 重建过）——那样会全部「moved」、退出 0，远程 hub 起来却一样都打不开。每次运行也都会打印两把 key 的指纹（`keys — vault key fp … · CCQUOTA_FLEET_HUB_SEAL_KEY fp …`），记下来。指纹不带 key 的任何内容。
   - `--hub-stopped` 是你声明每个 hub 副本都停了，不给就不写；`--hub-url` 再探一次 `<地址>/healthz`，答 200 就拒绝；连接被拒要先按上面确认没有副本，再给 `--hub-unsure-ok`。
   - 用 KMS 时这个身份要有那个 KMS key 的解密权限，环境里有 `CCQUOTA_FLEET_CRED_KMS_KEY_ID` 和 `_REGION` / `_ENDPOINT`；库里必须已经有包好的数据钥匙，工具不新建、不写审计。
   - **k8s**：hub 缩到 0 以后，这条命令用一个一次性的 Job / Pod 跑：hub 的镜像、hub 的环境（保险箱 key、库地址），再加上新的 `CCQUOTA_FLEET_HUB_SEAL_KEY`；跑完删掉。不要在一个 hub 的 pod 里 `exec`——那等于 hub 没停。
   - 核对点：退出码 0；`changed meanwhile 0`；每张表 `moved` + `already` + `opens under neither` = `rows`（过期的行不在 `rows` 里）；最后一行「read again — nothing left to move」。`opens under neither` 大于 0 的行会照原来的方式自己恢复（CRED-GATEWAY.md「P2a 重新封存」），记下来就行。
   - 一行都没搬动、剩下的**全是** `opens under neither` 时工具非零退出（第一次跑是整张表，部分跑过之后是剩下的行）：多半是 key 给错了。查 key，不要加 `--force` 硬过；只有确认剩下的就是早就打不开的那几行（重跑时）才加。
   - 记下一条这一步 moved 了的数据，第 4 步读回用：某个人的聊天副本，或者一段还没过期的试用对话。dry run 里三张表都是 `rows 0`（这个 hub 没有聊天副本、活页 key、试用对话——内部 hub 的真实库就是这样）时没有可读回的，第 4 步只核对指纹。
4. **hub 换成远程的环境，然后起 hub**（第 7 步）：
   - 去掉保险箱 key、通行证 key、转发签名 key；
   - 加上 `CCQUOTA_FLEET_CREDGATE_URL`、`_KEY`、`_CALLER=hub`、`_SIGN_KEY`、`_ID`、`CCQUOTA_FLEET_HUB_QUOTA=core`（原来的 `direct` / `relay` 在远程接法下拒绝启动），以及 `CCQUOTA_FLEET_HUB_SEAL_KEY`。

   核对点：
   - 启动日志说「the credential gateway core runs on its own at …」「the credential vault is the credential gateway core's … this hub holds no vault key」「session passes are the credential gateway core's」。
   - `/healthz` 答 200，`credgate_push: ok`。
   - 用一个机器的 token 签一张通行证，答 200。签出来的是一张真通行证，会留在核心；事先定好用哪台机器、哪个人的登录。hub 库里本来一张通行证都没有时（内部 hub 的真实库就是这样），这一项和 R2 第 6 步「远程期间签的通行证」用的是同一张。
   - **hub 拿到的封存 key 就是第 3 步搬去的那把**：在新起的 hub 的环境里（k8s：一个 hub pod 里 `exec`，这时 hub 已经在跑，可以）跑 `ccquota credgate reseal-hub --fingerprint`，`CCQUOTA_FLEET_HUB_SEAL_KEY fp` 和第 3 步打印的一样。
   - **服务账号（`svc:*`）由核心答**：在一个 hub 副本里（k8s：`exec` 进 hub pod）跑 `ccquota credgate svc-check`，每一行 `ok` 或 `skip`、退出码 0。它问的是每个在用的服务（启用、token 有效、30 天内用过），**走 hub 自己的路由代码**（服务调用时跑的那几个处理函数，含 scope 检查；只省掉 token 的查表——它不持有任何服务的 token，用的是那个服务最新一把有效 token 的前缀）：
     - 有 `pass:issue` 的：`/v1/svc/pass` 签一张（先推文档、核心签）→ `/v1/svc/pass/renew` 续期（核心续）→ 续出来的那张由核心 resolve（中心代理问的就是这个）答出 Codex → 在核心吊销；
     - 有 `creds:lease` 的：`/v1/svc/credentials`，核心对池子每一行 Codex 真的借一次，至少借出一行；
     - 核心上每张还有效的常驻通行证（切换前 hub 签、搬过来的），核心的判断要和 hub 一致：hub 认的核心也认，hub 不认的（token 吊销 / 到期、服务停用）核心也不认。
     - 没有自己允许清单的服务、借号时被 hub 自己的策略全部扣下的，是 `skip`：内嵌接法同样被拒，与切换无关，不挡。
     - **一个服务都没问到就失败**（全停用、没有有效 token、30 天没用——正是会让切换「零项通过」的情况）；这个 hub 确实没有服务流量时，加 `--allow-none`（盒子上是 `deploy.env` 的 `CREDGATE_SVC_ALLOW_NONE=1`）。
     - 不打印、不留存任何 access token 或通行证。留下的：每张检查通行证作为**已吊销**的行留在核心（吊销人 `svc-check`，原因写明是切换核对），`migrate --back` 会把它当已吊销的行带回 hub；路由自己的审计行（`svc.call`、`svc.pass.issue` / `renew`、借号的凭据审计）。
     - **人工核对（工具不替你做）**：
       - 每个在用的服务都要有一行 `ok`；**`skip` 当失败看**——只有被策略全部扣下的借号服务时，工具会说 `0 ok, 1 skipped`、退出 0，要查清（那个服务切换前是不是也借不到）再往下。
       - 核对后在核心上确认没有留下还有效的核对通行证：`svc-check` 每行写出了它签的通行证 id（`sc_…`），在核心库里 `SELECT id, revoked_at, revoked_by FROM fleet_session_creds WHERE id IN (…)`，每一行都要有 `revoked_at`、`revoked_by = 'svc-check'`。没有的（撤销失败不会显示在那一行里）：它是按最短寿命签的，到期自己失效；在那之前它和那个服务自己的常驻通行证一样能用，记下 id，过期前不要把它当作已清理。
       - 它借 Codex 是真借：临近到期的来源会在核心续期、轮换 refresh token。从这一刻起核心的来源比 hub 新——**之后走 R1 也必须 `migrate --back --prune`**（见下面 R1）。
       - 远程接法下吊销 / 停用服务，在 hub 的 pod 里跑 `ccquota svc …`（那里有 `CCQUOTA_FLEET_CREDGATE_URL`）；在没有这组变量的 shell 里跑，它不告诉核心、照样退出 0，要再 `ccquota svc push <名>`。
     - 一行 `FAIL` 就是切过去以后那个服务会断：回到 R1。一行说 `is not on record`（并提示升级核心）：核心比 hub 旧，读不懂推过去的服务文档——核心要先换到 hub 的镜像（盒子上 `bootstrap.sh` 本来就先换核心）。
     这一项是云端第一次切换补上的：人的会话全过，服务账号三条路（`/v1/svc/pass`、`/v1/svc/credentials`、切换前的常驻通行证经代理用 Codex）全不通，70 分钟后按 R2 回退（CRED-GATEWAY.md §5.8）。**内部环境的演练也要带一个在用的服务账号**——那次在内部演练没暴露，就是因为那边没有服务流量。
   - **读回一条重封过的数据**：第 3 步记下的那个人的聊天页，在家机答之前就能看到历史（聊天副本打开了）；或者那段试用对话还在。打不开说明 hub 拿的不是那把 key：回到 R1（hub 停、`reseal-hub --back`），查清 Secret 再来。

5. **中心代理，紧接着第 4 步全部切完**（第 8 步）。
   - 每一份：把 `CCQUOTA_CREDPROXY_HUB_URL` 改成核心的地址，`CCQUOTA_FLEET_CREDPROXY_TOKEN` 换成代理的 key，再加上 `CCQUOTA_CREDPROXY_CLAIMS_KEY`、`_CALLER=credproxy`、`_CORE_ID`。
   - 先切一份，核对点：用切换前签的一张通行证发一个请求，答 200，核心日志里有这份代理的 resolve。这一份没问题就**马上**切剩下的，不在这里观察。
   - **远程接法下 hub 不替代理转问核心**：还指着 hub 的代理，它的 `/v1/fleet/credproxy/resolve` 答 503「the hub cannot check this pass right now」（演练实测）。在跑的会话靠缓存撑，最多 15 分钟；新会话的第一个请求直接失败。所以对代理来说，窗口要算到最后一份代理切完。
   - 也不能在第 4 步之前切代理：核心收到 hub 推送的文档（策略、预算、机器）以后才判得了，而 hub 要起来以后才推。

   **窗口在所有代理切完时结束。**

**回退点 R1**（第 4 步的 hub 还没开始服务之前，任何一步出问题）：

- **hub 的库要换回去（恢复备份）时，每个 hub 副本都停着，恢复完再起**——理由见「顺序」第 4 条：副本不停时它认不出库回退了，会按核心留着的旧文档放行一段时间。
- 第 3 步已经跑过：先在同一个环境里跑 `ccquota credgate reseal-hub --back --hub-stopped --hub-url http://<hub 的直连地址> --hub-unsure-ok`（核对点同第 3 步，方向相反；旗子的前提同 A2 开头）。
- 然后用原来内嵌的环境起 hub。

第 4 步的 hub 还没起来就退：核心这段时间没有接过一个请求，不用导回；核心库留着，下次切换直接接着用。
**第 4 步的 hub 起来过**（签过通行证、跑过 `svc-check`）再退：核心已经写过——通行证、审计，`svc-check` 借 Codex 时还可能续期、轮换了来源的 refresh token。这时 R1 也要照 R2 第 2、3 步让核心静下来、`migrate --back --prune` 导回（不导回，hub 那份是已经用过的 refresh token，下次续期失败、要重新登录），导回后核对来源的 version 和核心一致，再 `reseal-hub --back`、起内嵌 hub。

### A3 核对，然后观察

- **当场核对**：照第 9 步的清单。
  - 一个会话从头到尾走一遍：签发、resolve、429 换号、兜底、报用量、超预算被拒、吊销后被拒。
  - 节点续期和 inspect 答 200。
  - 服务账号：`ccquota credgate svc-check` 再跑一遍；每个服务真实的流量——`/v1/svc/pass`、`/renew` 和借 Codex 的 `/v1/svc/credentials` 在 hub 日志里是 200，常驻会话经中心代理用 Codex 不被拒。
  - 核心日志里每个拒绝一行，带码。
- **观察期**：多长由发起人定，至少一天，跨过一次 4 小时的通行证寿命和一次正常的日间高峰（A0「第一次切内部 hub 时核心放哪」最后一段）。要盯的：
  - `/healthz` 的推送三项；
  - 核心日志里的拒绝码；
  - hub 库的 `pool_usage` 一直在涨（hub 每 5 秒按 id 拷一次核心的账本）；
  - 预算、组织上限照旧生效；
  - 额度页的池子读数在更新（核心读、hub 从 `quota_read` 事件归档）。

**回退点 R2**（远程期间的任何时候）——回到内嵌（第 10 步）：

- **远程期间要恢复 hub 的库（不回内嵌也一样）：先停每个 hub 副本，恢复完再起**——见「顺序」第 4 条。

1. **停 hub**，同时把每份中心代理指回 hub（换回内嵌时的环境，然后重启）。**窗口从这里开始**：代理指着的 hub 这时是停着的，新会话的第一个请求失败，在跑的会话靠代理的缓存撑（最多 15 分钟），直到第 5 步 hub 起来。
   - 核心可以留着不停，它的库是下次切换的起点。
2. **让核心静下来**，再导回（这一步至少等 30 秒，所以 R2 的窗口比 A2 长：演练实测 39 秒，其中 31 秒是等待）：
   - 停用两个调用方：在核心的机器上、对**核心的库**跑（和 `credgate serve` 同一个库：`--db`，或 `CCQUOTA_CREDGATE_DB` / `CCQUOTA_DB_URL`）`ccquota credgate caller disable hub`、`ccquota credgate caller disable credproxy`（或者直接停核心）。停用之后带这两把 key 的请求都被拒（码 `caller_disabled`），没有东西再能往核心写。
   - 等 **30 秒以上**再看：核心认过的 key 要过 `CallerKeyTTL`（30 秒）才重新查库，停用之前已经认过的那把在这 30 秒里还能用。
   - 然后看核心日志：没有新的 `credgate: "…" "/v1/gw/…"` 行（每个请求一行）。还有，说明还有 hub 副本或代理没停 / 没换，先找到它。
   - 确认 hub 的库没有别的写入者（同 A2 第 2 步）。
3. **导回**：
   ```sh
   ccquota credgate migrate --back --hub env:HUB_DB --core env:CORE_DB --prune
   ccquota credgate migrate --back --hub env:HUB_DB --core env:CORE_DB --prune \
       --yes --hub-stopped --hub-url http://<hub 的直连地址> --hub-probe-unsure-ok   # 先照 A2 开头确认没有副本
   ```
   - `--back` 不加 `--yes` 只是 dry run，第一条就是看计划。`--yes` 要 `--hub-stopped`；`--hub-url` 再探 `<地址>/healthz`，答 200 就拒绝。
   - `HUB_DB` 的角色必须是 hub 自己的那个，或带 `pg_read_all_stats` 的（见 A1 开头）：否则下一条的会话检查看不见在跑的 hub。
   - hub 的库在 Postgres 上时，工具还会查这个库上有没有别的会话（`pg_stat_activity`），有就列出来并拒绝。一个个查清：hub 副本、定时任务、管理脚本。只有确认每个都不写，才加 `--hub-sessions-ok`；它只放过这一项，探测那一项另是 `--hub-probe-unsure-ok`。SQLite 看不到别的进程，只靠 `--hub-stopped` 和探测。
   - 两端是同一个库（按库的身份判，不按字符串）时拒绝。
   - `--prune`：远程期间在核心删掉的来源、解除的吊销，hub 那边也删掉。不加，删掉的来源回到 hub 会复活、解除的吊销又生效。
   - 核对点：退出码 0；每张表 `still to move 0`、`conflict 0`、没有 `changed meanwhile`；来源和吊销两张表写的是 `delete N`，N 和 dry run 一样、和远程期间的删除对得上。`prune refused` 的处理同 A2 第 2 步。
   - 读数三张表（`fleet_credential_quota`、`limit_snapshots`、`quota_snapshots`）有 insert / update 是正常的：远程期间是核心在读额度、写读数（演练里 `fleet_credential_quota` 是 `update 5`，5 个来源每个一行）。`fleet_session_creds` 的 update 是远程期间的吊销、续期。
4. **重封回保险箱 key**：
   - 先在第 5 步要给 hub 的内嵌环境里取保险箱 key 的指纹：`ccquota credgate reseal-hub --fingerprint --db <hub 的库>`（KMS 时数据 key 从库里的 `fleet_cred_key` 解开，所以要第 3 步导回之后再取）。
   - 在 hub 的环境里跑 `ccquota credgate reseal-hub --back --dry-run`，再跑 `ccquota credgate reseal-hub --back --hub-stopped --hub-url http://<hub 的直连地址> --hub-unsure-ok --expect-target-fp <保险箱 key 的指纹>`。远程时这个环境只有 hub 自己的 key，保险箱 key 只给这一条命令。用 KMS 时，就在一个有那个 KMS key 解密权限的身份下跑（`_KEY_ID`、`_REGION` / `_ENDPOINT`）。k8s 照 A2 第 3 步用一次性 Job / Pod。
   - 核对点同 A2 第 3 步：退出码 0，`changed meanwhile 0`，`moved` + `already` + `opens under neither` = `rows`，「nothing left to move」。
5. **hub 换回内嵌的环境，然后起 hub**：
   - 去掉 `CCQUOTA_FLEET_CREDGATE_*`，`CCQUOTA_FLEET_HUB_QUOTA` 换回内嵌时的值（`core` 在内嵌接法下拒绝启动）；
   - 放回保险箱 key、通行证 key、转发签名 key，都是核心用的那几把，也就是原来 hub 的。
6. **核对**：
   - 读回一条重封回来的数据（聊天副本或试用对话），同 A2 第 4 步；
   - 远程期间签的一张通行证在 hub 上核验通过（`/v1/fleet/session-cred/verify`）；
   - 远程期间吊销的那张仍然是 revoked；
   - 远程期间存的来源在 `/v1/fleet/credentials` 里；
   - 远程期间删掉的来源不在了，解除的吊销不在了；
   - 用远程期间的通行证经中心代理发一个请求，答 200。
7. **核心的调用方**：下次再切过去之前 `caller enable hub`、`caller enable credproxy`（两个都要）。

**再切过去**（从 R2 回来以后）：先 `caller enable hub` / `credproxy`，再重新走 A1–A2，核心库还是原来那个，`migrate` 的数据库角色要求同 A1。A1 和 A2 第 2 步的 `migrate` 都要 **`--prune`** 和 **`--yes`**（核心库里已经有来源）：回到内嵌以后在 hub 上删掉的来源、解除的吊销，核心那份还留着，不 prune 就会在核心复活。`migrate` 只搬回退以后新写的行；`reseal-hub` 和第一次一样跑。用 KMS 时 A1 不会再提示重启（核心库里已经是 hub 的数据钥匙）。

## B. 云上 hub

内部 hub 观察完以后再切，A0–A3 原样再走一遍：

- 它有自己的核心和库，key 用它自己那几把；
- 调用方和 key 都是新发的；
- 它的每一份中心代理部署按 A2 第 5 步，紧接着 hub 全部切完。

**AWS k3s 盒子**（hub 由 `deploy/aws/k3s-box/bootstrap.sh` 每趟列车重新渲染）：A2 第 4、5 步不是手改 Deployment，
而是盒子 `deploy.env` 里的一个开关 `CREDGATE_REMOTE`；只用 `kubectl set env` 改，下一次合并就退回内嵌
（[deploy/k8s/credgate/README.md](../../deploy/k8s/credgate/README.md)「AWS k3s 盒子：一个开关」，BREAK-IT `credgate-remote-train-reverts`）。

- **开关只在 A2 第 4 步写、只由 R2 第 5 步撤**，别处谁也不碰。发布回滚（`fleet-hub-aws-deploy.sh` 放回上一份
  `deploy.env`）保留它当时的值，不会把 hub 在核心和内嵌之间翻过去。
- **窗口之前**（开关还是 0，hub 照常服务）：
  - 对外入口（README「对外入口」）：`CREDGATE_ENTRY_HOST` 写进 `deploy.env`、DNS 指过来、跑一次 apply、证书 Ready；
    核心上建 `credproxy-sz` 调用方，深圳集群里建它的 Secret。没有集群外代理的部署写 `CREDGATE_ENTRY_HOST=none`。
  - `bash bootstrap.sh credgate-check`：按开关为 1 的标准把核心查一遍（README 那一节的第 1 步），只读，
    窗口之前就得过。
- **冻结**（窗口开始之前，到窗口结束、核对过为止）：
  1. 列车：`gh variable set HUB_DEPLOY_PAUSED --body 1`——只挡**之后**排队的列车；已经在排队的要一张带
     `hub-deploy-paused` 标签的单（`bin/fleet-hub-pause.sh on`，人做）。然后
     `gh run list --workflow release-train.yml --status in_progress` 和 `--workflow release-images.yml` 都为空才往下。
     **`release-images.yml` 的换模板镜像那一步不看这个开关**，也跑 `bootstrap.sh apply`——所以还要第 2、3 条。
  2. 盒子：`touch /etc/fleet-core/credgate-window`。它在时 `bootstrap.sh` 的**任何** apply 都拒绝
     （列车的部署、换模板镜像、发布回滚、人手跑的）；hub 副本数为 0 时也拒（开关是 0 也拒）。
  3. 盒子：窗口期间一直拿着 `/etc/fleet-core/deploy.env.lock`（`flock`）——列车改盒子的两条路都先等这把锁，
     等 1500 秒拿不到就什么都不改、退出。
  4. 窗口自己的 apply（第 4、5 步，R1 / R2）带 `CREDGATE_WINDOW_APPLY=1`——**写在命令前面**（环境变量），
     写进 `deploy.env` 不算（留下的一行不会关掉冻结）。
  - 冻结挡住的列车：`fleet-hub-aws-deploy.sh` 说「frozen, nothing deployed, nothing changed」、退出 3（那趟列车红），
    `deploy.env` 和盒子的检出原样，不回滚、不重启任何东西。恢复后重跑那趟或等下一趟。
  - **恢复**：核对过以后删掉 `/etc/fleet-core/credgate-window`、放掉锁，`gh variable delete HUB_DEPLOY_PAUSED`
    （开过单就 `bin/fleet-hub-pause.sh off`）。下一趟列车照常发，开关是 1 就照远程的接法发。
- **第 1 步**：hub 缩到 0（`kubectl -n fleet-hub scale deploy/ccquota-hub --replicas=0`），确认一个 pod 都没有。
- **第 4 步**：`deploy.env` 写 `CREDGATE_REMOTE=1`，然后
  `CREDGATE_WINDOW_APPLY=1 CREDGATE_PROXY_HOLD=1 bash bootstrap.sh apply`。它先查（不过就拒、什么都没写）；
  核心不在 `HUB_IMAGE` 上才换；写 `ccquota-site-env-remote`；apply hub（按渲染里的副本数起来）、等它滚完、
  等每个副本的推送 `ok`，再在一个 hub 副本里跑 `ccquota credgate svc-check`（服务账号由核心答，A2 第 4 步；
  不过就停、代理不动，窗口里和切换那一下是硬的；单独跑是 `bash bootstrap.sh credgate-svc-check`）；`CREDGATE_PROXY_HOLD=1` 让它**停在这里，代理不动**。这时做第 4 步的核对
  （指纹、读回、签一张通行证）——R1 的决定在代理切走之前。
- **第 5 步**：去掉 `CREDGATE_PROXY_HOLD` 再跑一次 `CREDGATE_WINDOW_APPLY=1 bash bootstrap.sh apply`：hub 没变
  （不重启），推送和服务账号再查一遍，集群内的代理换到核心。**紧接着**深圳的代理：在深圳集群 apply
  `overlays/ack-sz-cn-credgate-remote`（[`overlays/ack-sz-cn/README.md`](../../deploy/k8s/overlays/ack-sz-cn/README.md)
  「切到核心」，镜像用核心的那个 tag）。两份代理都切完，窗口结束。深圳那份滚完后核对它的镜像就是这个 tag
  （够下限，README「版本」）：`kubectl -n <ns> get deploy fleet-credproxy -o jsonpath='{..image}'`。
- **R1**（第 5 步之前）：hub 缩到 0、照 A2 的 R1（hub 起来过、跑过 `svc-check` 就先导回：`migrate --back --prune`）`reseal-hub --back`，`deploy.env` **必须**写回 `CREDGATE_REMOTE=0`，
  `CREDGATE_WINDOW_APPLY=1 bash bootstrap.sh apply`。放弃的窗口不能留着开关 1：切换没做完（没有
  `ccquota-credgate-switched`），下一趟普通列车照样是硬的、推送不正常就被拒，但开着的开关会让每趟列车都去试切换。
  解冻之前核对：`deploy.env` 是 `CREDGATE_REMOTE=0`，或者切换做完了（`kubectl -n fleet-hub get configmap ccquota-credgate-switched` 在）。内嵌模板读的 `ccquota-site-env` 和 `ccquota-fleet-cred-key`
  开关为 1 时从没改写过，不用先补 key。
- **R2**：第 1 步缩 hub，第 5 步 `deploy.env` 写回 `CREDGATE_REMOTE=0`、`CREDGATE_WINDOW_APPLY=1 bash bootstrap.sh apply`
  （hub 和集群内代理一起回内嵌），深圳那份 apply 原来的 `overlays/ack-sz-cn`。
- **窗口之后的列车**：推送闸门（hub 滚完、推送 `ok` 才滚代理）和 `credgate_check` 只在窗口里（`CREDGATE_WINDOW_APPLY=1`）
  和切换那一下硬挡；hub 已经在核心上以后，普通发版检查不过或推送不正常**只告警、照发**，不 `put_back`——
  修核心拒文档 / 核心挂了的那个 hub 版本才发得出去。盯 hub 的 `credgate_push_*` 告警（上面「告警」）。
- **深圳那份代理以后怎么跟**：不跟列车。它只需要不低于下限（README「版本」：镜像的提交包含 #5923 的合并提交）；人方便时用第 5 步同一条命令换到
  新的 tag，失败就 `kubectl -n <ns> rollout undo deploy/fleet-credproxy`（旧的那份照样能用）。
- **核心的镜像**：开关为 1 以后，每次换 hub 镜像的 apply 都先把核心换上同一个镜像（hub 和核心同版本，README「版本」）。
  核心是 1 副本、`Recreate`，每换一次有几秒没有核心：hub 的调用 503 后重试，代理靠缓存撑，新会话第一次签发可能慢几秒。
  镜像没变的 apply 不动核心。

**机器这一边不用改**：

- 机器的租约（`/v1/node/credentials`）、用量和读数（`/v1/node/usage`）、转发机通行证，都是「机器 → hub → 核心」（§5.5）；
- 托管机上的共用凭据代理也是向 hub 拿租约。

所以切换不动机器的配置。核对点：切换后找一台托管机，租约答 200，它的用量到得了 hub 的 `pool_usage`。回退和 A 一样：R1、R2 只动 hub 和中心代理。

## C. 把机器从一个 hub 搬到另一个 hub

两个 hub 本来是一个库（复制出一份，各自服务），后来要把一批人和他们的机器从一个（源）搬回另一个（目标），比如退役一个内部 hub。凭据不用搬：两边读的是同一个核心（或同一份来源，先核对 `created_at` / `updated_at` 一样）。要搬的是 hub 自己的行，用 `ccquota db move-principals`（BREAK-IT `hub-move-task-number-collision`）。

**为什么不能直接拷**：分开以后两边都在发 T<n>。同一个号在两边是两件事，搬过去的会话（窗口上记着 `@task T<n>`）在目标上会读到同号的另一条记录；回收器（`fleet_task_control.py closed`）读到记录就照它的结果办，读到别人的「已关闭」就把活着的会话停掉。目标再发号也会从源用过的号起。另外，机器重新加入目标后是新的 endpoint，目标上的旧副本（定时任务、ID）还挂在退役的 endpoint 上。

**一台机器只属于一个 hub**（`machine_hub_guard`）：一次搬一整台机器，它上面的每个登录都跟着走。

### 顺序

1. **冻结源**：源 hub 停止写入（`docker stop` 源 hub，或缩到 0 副本）。不要先在源上把定时任务改成停用：工具按源的 spec 照搬，停用的搬过去还是停用。源停了以后，机器上已装好的定时任务到点向 hub 申请运行会被拒（源停了，目标还没有这条），所以这段时间是「漏跑」而不是「两边各跑一次」；动手的时间避开整点任务。
2. **两边各备份一份**：源 `pg_dump -Fc`（或 SQLite `.backup`），目标做快照或 `pg_dump -Fc`。这两份是回退的依据。
3. **机器改指目标并重新加入**（换 hub）：每台机器 `sudo fleet node install --join <目标的托管加入码> --hub <目标地址>`，一条命令做完：
   - 加入前把整个 `/var/db/fleet-node` 打成 `fleet-node-backups/fleet-node-<时间>.tar.gz`（**里面有机器钥匙和每个登录的令牌**：root 600，目录 700，留最新 2 份；打包失败不留 .tmp，磁盘满会明说）。`machine.env` / `hub-url` / `expected.json` / 座位的令牌会被目标的覆盖，回退时从这里还原，不用再向源要码。
   - 机器钥匙在目标上记在本机以前的 endpoint 上（钥匙号全 hub 唯一，409 `key_taken`）时，旧钥匙挪成 `machine.key.old-<秒>`，换一把新的再登记；新钥匙也被拒就把旧的放回。别的 409 不换钥匙。
   - 然后（**每次** install 都做，不只是这次加入）跑 `account follow-hub`：`logins/<login>.env` 或凭据库 `node.env` 里的入口和 `machine.env` 不同的登录，都由机器替**自己**的登录担保拿新令牌（`POST /v1/node/login-token`：码要是托管 / 可信的，请求用 `machine.key` 签名，同名下不能另有活的 root endpoint），令牌和目标地址一起写进凭据库（`setenv --hub-switch`）和 `logins/<login>.env`，登录自己 `fleet.conf` 里的 `FLEET_HUB_URL` / `CCQUOTA_HUB_URL` 跟着换（以该登录身份改）。不用浏览器。某个登录失败：做了加入的那次 install 停在「登录」这一步并列出它们；不带码的运行（重跑、容器每次启动）只写一行「注意 登录」、照常起来，下次运行再试——所以原样重跑同一条 install（不用再带码）就会把剩下的补上。旧的 `machine.key.old-<秒>`（私钥）和 `fleet.conf.bak-rejoin-<秒>` 都只留最新 2 份。
   - **容器 / pod 不走这条命令**：`--service foreground` 的容器、镜像或边车管运行时的 pod（`FLEET_NODE_UPDATE_OWNER=image|sidecar`）只要状态目录里有令牌、入口又不认它，install 一律拒绝（「persisted machine identity could not be verified … never re-enroll a pod automatically」），带了 `--join` 也一样——这是故意的：容器每次启动都跑 install，不能因为一次连不上就悄悄换身份。要换就明着做：一个人的 pod 由目标 hub 重新开（新的 pod、新的状态卷），不搬；自己跑的容器先停掉、把状态卷照上面打一份备份，再把卷里的 `machine.env` 挪走（这一步就是「明着修复」），带目标的码启动；它的登录随后由同一次 install 的 `follow-hub` 跟过去。
   - 某个登录失败时，`✗ 登录 <login>` 那一行写的是**两条路各自的原因**：`no token — the machine's road: <机器担保那条路，入口的原话>; <login>'s own road: <登录自己设备钥匙那条路>`。先看机器那条：403「不是可信机器 / 没用可信码加入」要在目标上把这台设成可信（或换一张托管码），409 `root_twin` 见下面「回退」（回到以前待过的 hub 时，先看列出的 endpoint，再用 `--retire-previous=<id>` 点名本机以前的那个）；照第二条去跑 `fleet login` 多半是走错方向。
   - **操作员要知道的两件事**：（1）`/v1/node/admin-token` 为了兼容旧机器，对自身 trust 为空、也没登记机器钥匙的 endpoint 仍然放行（不可信码的、同名双 root 的照样拒）——这类旧机器重跑一次 `fleet node install`（会登记钥匙）后就和新机器一样严；（2）持有一张加入码的人，可以用同一个机器名、root 加入一个「孪生」endpoint，让两扇门都答 409（同名下另有活的 root endpoint）。门不会发令牌，但这台机器的担保会停住：在 `/nodes` 找到同名的两个 root endpoint，撤掉不是这台机器的那个（入册时间、最近报到、IP 对不上的），再重跑 install；顺手作废那张码。

   核对目标的 `/v1/nodes` 里每台机器、每个登录都在线（新 endpoint），源的日志里不再有这些登录。**工具必须在这一步之后跑**：活的绑定要映射到目标上当时在线的 endpoint，机器没加入就映射不上，工具拒绝、一行不写。
4. **跑工具**（下面「命令」）：先不加 `--yes` 看计划，再加 `--yes` 写。机器在第 3 步之后已经在目标上干活，所以工具不会把目标上后改的行改回去（「谁后改谁赢」）；拿不到锁或目标在算计划后变了，它什么都不写、退出，重跑。
5. **核对**（下面「核对项」）。
6. **源停用**：观察一段时间（建议一周）没问题再删源的容器和卷；之前源的数据一直在，回退靠它。

### 命令

```bash
# DB：SQLite 路径、postgres:// 地址，或 env:NAME（从环境变量读，地址不上命令行）
ccquota db move-principals --from env:SRC_DB --to env:DST_DB \
  --principal gh:<id> --principal gh:<id> \
  --machines <机器>,<机器> \
  --usage-since <分开那天，2006-01-02> \
  --schedule-limits env:CCQUOTA_FLEET_SCHEDULE_LIMITS \
  [--task-floor <N>]                 # 想让目标从一个整数起编号时
# 看完计划再加 --yes
```

- `--principal`：要搬的**人**（源上的 hub 用户）。共享的 owner（`operator` 之类）一律拒绝：它在目标上也装着管理员别的记录。**工具不建人**：目标上还没有这个 hub 用户就拒绝并列出——先让这个人在目标上登录一次（目标的 hub 用户就有了），再跑。
- `--machines`：跟着搬的机器（主机名第一段）。只撤这些机器的 `fleet.node_maintenance.<机器>`，只把活的绑定映射到这些机器上；源上这些机器还有没列出的人（`fleet_accounts`）就拒绝，明知要拆开搬加 `--allow-partial-machine`。
- **没点名的人在这些机器上的活记录**：源上绑在被搬机器 endpoint 上、owner 不在 `--principal` 里的活记录——没结束的任务记录（`execution_endpoint`）、开着的 ID、没删除的定时任务——单独列在 `live records of people not named, bound to the machines moved` 里，**拒绝**（dry-run 也是，退出码非 0）：机器搬走以后源上没人跑它们，工具也不带走它们。怎么办：在源上把它们收掉 / 解绑，或者把这些人也点名（`--principal`）。`--allow-partial-machine` 不放过这一条。
- `--online-within`（默认 15 分钟）：目标上的 endpoint 最近多久报到过才算在线；`0` 是只要没退役就算。活的绑定（开着的 ID、没结束的定时任务和运行、开着的任务记录、没过期的预览）只绑到在线的 endpoint：两边都有的同一个 endpoint（分开前的）只有在目标上还在线时才原样留，不在线（分开复制出来、目标上已经没机器用）就映射到机器重新加入的那个；映射不上、或一台机器一个登录有两个在线的，拒绝并列出。每一条映射（含「原样留」）都打在 `endpoints mapped` 里。
- `--map-endpoint SRC=DST`：某个源 endpoint 要绑到哪个目标 endpoint，手工指定（映射不上、或一台机器一个登录有两个在线 endpoint 时用）。
- `--schedule-limits`：目标 hub 的 `CCQUOTA_FLEET_SCHEDULE_LIMITS`（JSON，或 `env:NAME`）。不给就按默认限额判；搬完后某人的定时任务条数或每日时段超了限额就拒绝。
- `--renumber-open`：见下面「任务编号」。
- `--lock-timeout`（默认 10 秒）：等目标表锁的**总**上限——所有表加起来，不是每张表各自一份。
- **锁很短**：源只读打开；计划在**不加锁**的时候算好（读源可能跨网络）。然后在目标上开一个事务：按**固定顺序**一张一张锁住要写的表——`fleet_tasks`、`fleet_ids`、`fleet_id_natives`、`fleet_id_results`、`fleet_session_archives`、`fleet_history_hides`、`fleet_schedules`、`fleet_schedule_runs`、`fleet_schedule_pages`、`fleet_schedule_manual`、`fleet_schedule_owners`、`fleet_operations`、`fleet_previews`、`usage_events`、`usage_hourly`、`accounts`、`endpoints`、`fleet_settings`、`credgate_push_seq`（代码里的 `hubMoveLocked`；Postgres，`SHARE ROW EXCLUSIVE`：目标 hub 的写入等着，读不受影响）。等待共用**一份**预算 `--lock-timeout`：每张表的 `lock_timeout` 取预算剩下的部分，已拿到的锁挡着 hub 写入的时间加起来也不超过它；预算用完还有表没拿到，整个事务回滚（已拿到的锁全放掉）、什么都不写，输出 `the target hub is busy … run it again later`——hub 正忙，稍后再跑；`statement_timeout` 60 秒。锁内把计划依据的目标读数再读一遍，**只比计划依据的列**（每张表的键和决定去留的列：任务的 token / owner / 结果 / 状态（「还开着」看结果也看状态），ID 的 owner / 短码，定时任务的 revision / 删除 / 时段 / endpoint，运行的 (schedule_id, slot, attempt)，执行记录的 (actor, idem)；任务计数器、要绑的 endpoint、要写的设置、改号会留下的执行记录），活 hub 一直在变的列（ID 的 `seq`、endpoint 的 `last_seen`、定时任务的 `observed` / 同步状态）不比——有一处变了就拒绝、什么都不写，重跑即可。要改的每一行另带一个版本条件（任务 `updated_at`、ID / natives / hides `seq`、结果 `at`、归档 `archived_at`、定时任务 `revision`、执行记录 `updated`）：目标在算计划之后改过这一行，这条写入动到 0 行，整体回滚；插入撞上目标这段时间新加的行也一样。每条写入必须动到预期的行数（改号、删除、更新、插入各 1 行）。dry-run 和 `--yes` 都打印 `under the lock: N write(s), M check(s) of the target`。写完推进 `credgate_push_seq`（远程核心的推送下一轮就带上新设置和 endpoint）。输出里有 `the target's tables were held …`（锁了多久）。**用量历史不在锁里**：`usage_events` / `usage_hourly` 往往有几万行，核心行提交以后再补，每 500 行一批、各自一个短事务、`ON CONFLICT DO NOTHING`（这段时间目标自己收到的同一条就跳过），输出 `after the lock, usage_events: N added, M there already`；中途失败，已补的留着，重跑接着补。
- 拒绝时一行不写；写完再算一遍计划，必须是 0（`check: a second plan finds 0 write(s) — ok`），否则退出 1——**这时数据已经提交**（错误信息本身写着 `the move IS COMMITTED`）：不要当成「没写」重来或手工倒回，看 `still:` 几行和再跑一遍 dry-run 的结果。重跑结果不变，**也不会让目标倒退**（下面）。
- `--yes` 用的是那一刻重新算的计划，可能和之前看的 dry-run 不完全一样（中间目标又有写入）；以 `--yes` 的输出为准，逐条看。

### 每张表怎么判

两边都有的行，**谁后改谁赢**（源在平局时赢）：机器可能已经在目标上继续干活了，重跑（或回退后再搬）不会把目标改回源的旧状态；目标留下的每一行都列在 `kept — the target's is newer` 里。留下的行要是还开着、却绑在这台机器已退役的 endpoint 上（分开后目标还收到过它的事件，后来退役了），内容留目标的，**绑定照样改到机器重新加入的 endpoint**——不然机器再推这个 ID，目标会当成「别处占着」拒掉。不搬的机器（云端 pod、别人的机器）上活的绑定，目标认得那个 endpoint 就原样留着，列在 `live bindings left on machines not moved` 里；目标不认得的拒绝。

| 表 | 怎么判 |
|---|---|
| `fleet_tasks` | 这些人的记录按号：同号同一条（token 一样）→ `updated_at` 后的赢；同一条在两边是不同的号（分开前一刻在目标上建、后来才到源上）→ 它改用源的号；同号另一条（不管是谁的）→ 目标那条改号（见下）；目标没有 → 插入。源里这个号是**没搬的人**的、目标同号是搬的人的另一条 → 只列出、不动。最后把计数器抬过两边最大号（和 `--task-floor`） |
| `fleet_operations`、`fleet_previews` | 执行记录（worker 启动、会话退出、blocker；按 `task_ref`、`dependency_task`）和预览（`task_id`）跟着记录的号走：目标上改号的记录，它的执行记录和预览一起改（读者只按号查，不看 owner）。改号带不走的拒绝并列出：目标上已过期（`expired`，触发器挡住任何修改）却还指着这个号的执行记录，和 `task_ref` 为空、只在 `request` 的 `params.task` / `params.dispatch.task` 里写着这个号的旧式 worker 启动——先在目标上处理掉再跑。源里这些人的执行记录按 id 搬（`updated` 后的赢；目标上已过期的留目标的、列出；目标同一个 (actor, idem) 是另一个 id → 列出不动），没过期的预览按 id 搬 |
| `fleet_ids`、`fleet_id_natives`、`fleet_history_hides`、`fleet_id_results` | 事件多（`seq` 大）的赢（结果按 `at`）；开着的 ID 的 endpoint 映射到目标上在线的那台；短码被这个人在目标上另一个 ID 占了 → 加长一位，列出 |
| `fleet_session_archives` | `archived_at` 后的赢 |
| `fleet_schedules` + `_runs`、`_manual`、`_pages` | revision 高的赢：源的不低于目标的 → 以源的 spec 为准，endpoint 映射到目标上在线的那台，状态改 `pending` 让目标重新下发；目标的高 → 留目标的，列出。目标上这些人挂在退役（或目标不认识的）endpoint 上、源里没有的副本 → 标删除；绑在 `machine:task-runner`（集群的任务运行器，endpoints 表没有这行）或还没绑机器（endpoint 为空）的不算「不认识」，原样保留、原样搬。目标留下的定时任务不带源的运行记录、页面、手动触发。运行记录按 id 补：两边都有的**留目标的**（源里还卡在 running、目标已完成并投递的，不会被写回 running）；目标同一个 (schedule_id, slot, attempt) 是另一个 id → 冲突、列出、不写。页面目标有就留目标的；手动触发按 id 补 |
| `usage_events`、`usage_hourly`（`--usage-since`） | 这些人的登录（源的 `fleet_accounts`）在源上的 endpoint，从那一小时起：事件按去重键、小时行按主键，只补目标没有的；目标已经从别的 endpoint 收到的事件（节点把扫描重发了）不补，那一小时的小时行**整行**不补——宁可少算不重算（重发了一部分的那一小时会少算）。行里的 endpoint 原样保留，这些 endpoint 作为**已退役**的行补进目标（token 换成谁也对不上的值），缺的订阅（`accounts`）也补上。`--usage-since` 的日期是 UTC 午夜；`ts` 按字符串比较（两边都是 RFC 3339 UTC）。Codex 事件按 (source, message_uuid) 全 hub 去重，目标上别的订阅下已有的也算已有 |
| `fleet_settings` | 这些人 `fleet.auto_assign.<principal>=off`（这个人不会被自动开登录或 pod，`fleet.auto_assign` 全局不动）；`--machines` 的 `fleet.node_maintenance.<机器>` 删掉；其余两边不一样的只列出（名字里带 token / secret / pass / key / code / auth / cookie / webhook / dsn / cert / sign / url / cred 的只列长度） |

**任务编号**：目标上被占了号的那条记录改到两边最大号之上，token、ID 和短码不变（按短码查还是它），引用它的 `parent_task`、ID 的 `task` / 别名、执行记录的 `task_ref`、预览的 `task_id` 跟着改。它要是**还开着**（没有结果、不是终态，不看 version——`fleet place` 现在还建 version 0 的记录），工具拒绝：目标上那个会话窗口里记的还是旧号，改号以后它会读到搬过来的那条——先在目标上把那条收掉（或确认没有会话）再跑，或者明知道这样加 `--renumber-open`。

**回收器读到这些记录时**：搬过来的会话读到的是自己的记录（源的那条，结果照旧：开着的读 WAITING，不会停）；目标上改了号的记录，执行记录跟着走，所以搬来的号上不会挂着别人的「已启动 / 已退出」（防二次启动照常）；原来窗口里记旧号的会话如果是同一个人的，会读到搬来的那条——所以开着的要先处理（上一段）；读不到（别人的记录、404）一律 UNKNOWN、保留，不停会话。version 0 的记录回收器读成 UNKNOWN（不当权威），但改号时照样当开着的看。

### 已知限制

- 「锁了多久」从最后一张表到手算起，不含等锁的时间（等锁最多 `--lock-timeout`）。
- 小时用量（`usage_hourly`）在算计划和写入之间，机器向目标重报同一小时（重发扫描）时可能重复计：计划时目标还没有这一小时的行、写入时目标已从新 endpoint 收到，两行 endpoint 不同、主键不撞。窗口很窄（计划到提交之间），不防。
- 不搬：`fleet_home_bases`、`fleet_person_bundles`、`fleet_operation_sessions`、`fleet_work_line`、`fleet_fleets`——要的话在目标上重建 / 让机器重新报上来。
- `--online-within 0`（没退役就算在线）时，分开前两边都有的旧 endpoint 在目标上没退役就算「在线」，活的绑定走「同一个 endpoint 原样留」那条路，不会映射到机器重新加入的新 endpoint；要映射就别用 0（或 `--map-endpoint`）。
- `--yes` 之后复查不一致（`check … DIFFER`，退出 1）时数据**已提交**；错误信息里写着。
- 同一个 revision、spec 不同的定时任务按源的写（两边同号改过的情况没有更好的依据）。
- 分开那一小时的用量可能少算（上面 `usage_*` 一行）。
- `fleet_schedule_changes`（定时任务的修改历史）不搬。
- ID 短码在目标上被这个人另一个 ID 占了就加长一位（列出）；别人占了不会发生（短码按人）。
- 第一遍决定改号时只看目标记录是否开着；源里同号的那条开不开不影响。
- endpoint 的读数不在锁内复查里（复查的是要绑的那几个 endpoint 是否还在、没退役）。

### 核对项

- 工具输出里 `REFUSED` 没有、`check … ok`；改号清单逐条看过；设置差异清单看过、需要的手工改。
- 目标上抽查：搬来的会话所在机器上跑 `fleet_task_control.py closed T<n>`（挑一个开着的、一个关了的），结果和源上一样；`/v1/node/tasks/T<n>` 读到的标题是自己的。
- 新建一条任务，号大于源的最大号。
- 定时任务：目标的定时任务页里这些人的每一条都在、`synced`（重新下发完），到点有运行记录；旧副本标了删除。
- 机器的 ID 推送不再报重复（hub 日志 `/v1/node/ids` 没有 409/500）。
- 用量页里这些人分开以后的用量在。
- `fleet.node_maintenance.<机器>` 没了，这两台机器能被放任务。

### 回退

- **工具写错了、机器还没在目标上干活**：目标从第 2 步的快照 / dump 恢复（恢复时目标 hub 的副本全停，见本页开头「顺序」第 4 条），机器照第 3 步改指回源、重新加入，源 `docker start`。
- **已经在目标上跑了一阵**：机器改指回源（`fleet node install --join <源的码> --hub <源地址>`，它会照第 3 步让每个登录跟回源；源上这些登录原来的 endpoint 还在，令牌被换掉的就由机器担保轮换同一个 endpoint），源 `docker start`；目标上搬来的行留着无害（目标上这些人的设置 `fleet.auto_assign.<principal>` 想恢复就设回 `""`）。两边这段时间各自新发的号又会分叉，下次搬时工具照同样的规则处理。
- **回到一个以前待过的 hub**（上面这条，或者 A → B → A 来回换）：这台机器在那里**以前的** root endpoint 还活着、同名，重新加入又成了一个新的 endpoint，担保门因此答 409 `root_twin`。分两步：
  1. **先不带旗标跑一次**：`sudo fleet node install --join <源的码> --hub <源地址>`。它只把同名的 endpoint 列出来（`注意 旧身份`：每个一行，id · 入册时间 · 最后心跳 · 连着没有），什么都不撤，登录留在原地（`注意 登录`）。
  2. **看列表、点名再跑**：入册时间是这台以前加入的时候、最后心跳停在这台离开的时候、此刻没连着的那一个，才是本机以前的身份——`sudo fleet node install --hub <源地址> --retire-previous=<它的 id>`（几个都是就重复写几次）。install 用重新加入时换下的旧钥匙（`machine.key.old-<秒>`）签证明（绑定 `machine.env` 里的 hub 地址、新 endpoint 的号、时间、一次性 nonce），向 `POST /v1/node/retire-previous` 证明「以前那个是我」，hub **只撤点名的**，输出 `✓ 旧身份 入口撤掉了本机以前的 root endpoint <id>（入册 …，最后心跳 …）`；同名下没有别的了，登录才跟过去。
  - **为什么要人点名**：一台从这台克隆 / 迁移出来的机器有同样的主机名和同样的钥匙，钥匙证明不了「它是我以前的身份」还是「它是另一台还在用的机器」。列表里不是本机的（克隆、别的机器用了这个名字、最近还在报到）在 `/nodes` 撤掉，再原样重跑。
  - hub 只在这些都成立时撤：hub 设了 `CCQUOTA_FLEET_PUBLIC_URL`（证明要绑它；没设整扇门关着）、hub 进程已经起来 2 分钟以上（刚重启答 503，过两分钟再跑）、请求用本机当前钥匙签、这台机器用可信码加入且在 hub 上可信、被撤的是点名的、同名且**早于**新 endpoint 入册、此刻没连着、注册的正是这把旧钥匙、**2 分钟**没心跳（和撤销在同一个事务里判）；每份证明都在 `fleet_audit` 记一行 `node_retire_previous`。
  - 撤不成（旧钥匙已经不在——只留最新 2 份；旧 endpoint 两分钟内还报过到；点的号不在 hub 列出的里面；`machine.env` 的地址不是 hub 自己列出的地址；机器不可信）时，install 印 `注意 旧身份：…` 写明原因，担保门照旧 409：操作员在 `/nodes` 撤掉旧的那个，再原样重跑 install。
- 源在第 6 步之前一直保留，回退不需要恢复源。

### 演练「换 hub」那一步

第 3 步不能用模拟加入来演练：加入、机器钥匙、登录要通行证，每一下都得是**真 hub** 答的。上一次演练模拟了加入，正式搬的时候才撞上三件事：登录自己的设备钥匙在目标上没登记（404 `unknown_device`），或者有设备钥匙、但要新登记时撞上可信机器的名字（409 `trusted_name`）；`--rejoin` 按登录自己文件里的**源**地址去问；机器钥匙 409。

- **两台真 hub，在回环上（每个 PR 的 CI client-e2e 都跑）**：`bin/hub-switch-rejoin-e2e-selftest.sh --ccquota <从 tokenledger/hub 编的 ccquota>`。起两个 SQLite hub，机器带可信码加入新的那个，然后：
  1. 登录自己的 `fleet-login.py node-pass` 在新 hub 上真的被拒（exit 3）；
  2. `account adopt <login> --rejoin` 由机器担保（用登记过的机器钥匙签名）拿到新 hub 的令牌，`/v1/node/self` 认它；
  3. 再跑一次轮换同一个 endpoint；
  4. 用一张不可信码以同一个机器名 / root 加入的冒名端点，签了自己的钥匙也被拒（403）；机器的明文令牌不签名被拒（401）；
  5. 只在凭据库里有令牌的登录，`account follow-hub` 把凭据库的 `node.env` 换到新 hub、新令牌；再跑一次什么都不做；
  6. 不可信的机器两条路都拒、一个字不写；
  7. 另一台可信机器要同名登录，拿到的是它自己的 endpoint。

  本地也一样跑，几秒钟。
- **整条安装路，假 hub**：`bin/fleet-node-install-selftest.sh` H 段：加入前打包；新钥匙也被拒时旧钥匙放回、别的 409 不换钥匙；不带码重跑时钥匙 409 `key_taken` 换新、上一次落下的托管登录跟到新 hub；再跑一次什么都不做。
- **真机器演练**（正式搬之前，在一台测试机器或一个测试登录上）：
  1. 目标 hub 发一张**托管、可信**的码，在测试机器上跑第 3 步那一条命令。
  2. 看输出里 `✓ 备份`、`✓ 机器钥匙`、每个登录一行 `✓ 登录 <login> 跟到 …（the machine vouched）`。
  3. 目标 `/v1/nodes` 里这台机器和它的登录都在线，目标日志里没有这些登录的 `unrecognised enrollment token`。
  4. tmux 服务器 pid 和窗口数前后一样。
  5. 演练完照「回退」把这台改指回去，确认 `fleet-node-backups/` 里的那份能还原 `machine.env`。

## 演练记录（2026-12-10）

演练环境：本机回环、假上游、假订阅，没有用任何真订阅。

- **起点**：hub 库就是 P1 验收那套内嵌环境留下的库（带数据：两个来源、几张通行证、20 多行账本、绑定和审计）。另外按内嵌的封法种了 hub 自己的三样密文：两份聊天副本（一份是 `#codex`）、一个活页 key、一段试用对话。
- **核心库**：从 P1 的核心库复制，调用方保留，搬运涉及的表全部清空，等于做完了 A0。
- **key**：核心用 hub 的保险箱 key、通行证 key、转发签名 key。
- **用的二进制**：#5904（搬运）和 #5906（重新封存）第一版合在一起编的 `ccquota`。那一版还没有 `--yes`、`--hub-stopped`、`--prune` 的上限这些护栏，所以下表的命令比上面的步骤少这些参数；演练里没有删来源、解除吊销，`--prune` 的效果没在这里验，由两个 PR 的测试覆盖。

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

## 用真实库副本演练（2026-12-10）

切换之前，可以拿在用 hub 库的一份副本，在一台机器的回环上把 A 从头到尾走一遍。副本里是**真凭据**：续一次期，在用的那份 refresh token 就被顶掉；读一次额度，就是一次真的推理调用。所以副本上起的每个进程都不能出网。

**怎么做**

- **拷库**：只用在线一致性备份（PG `pg_dump -Fc`，SQLite `.backup`），在用的 hub 不停、不改。还原到演练机上的新库：PG 只开一个 0700 目录里的 unix socket、不开 TCP，hub 一个角色、核心一个角色。
- **key**：保险箱 key、通行证 key、转发签名 key 从 hub 原来放的地方只读拷一份，0600，值不上终端、不进日志。调用方 key、声明私钥、hub 的封存 key 在演练里新生成。演练完全部删掉（`rm -P` / `shred`），连同副本库和核心库。
- **出网封死**：核心直读额度（`CCQUOTA_CREDGATE_QUOTA=direct`）**没有**改上游地址的变量（只有测试能改），所以光靠指假上游拦不住，要在操作系统一层封。macOS 上每个 `ccquota` 都用 `sandbox-exec -f <配置>` 起，配置是 `(allow default)(deny network-outbound)(allow network-outbound (remote ip "localhost:*"))(allow network-outbound (remote unix-socket))`；Linux 上用不带外网的网络命名空间。此外这几个变量指向回环上的假上游（只答 503，不记头和正文）：`CCQUOTA_FLEET_CLAUDE_TOKEN_URL`、`CCQUOTA_FLEET_CODEX_TOKEN_URL`、`CCQUOTA_CREDGATE_CLAUDE_PROBE_URL`，设了借用的再加 `CCQUOTA_FLEET_CRED_UPSTREAM_URL`（token 文件用一个假的）。hub 环境里对外的那些（GitHub 登录、SSH CA、发布根、上游 hub）去掉。
- **核对来源打不打得开**：不去续期、不发请求，用保险箱 key 逐行打开核心库（导回后是 hub 库）的 `fleet_credentials`，只数打得开几行，不打印内容。
- **通行证**：副本里可能一张都没有。用 join code 加一台测试机器，给它的 login 一行 `fleet_accounts`，用它签。

**验不了的**：额度读数会不会更新（核心那一轮会被封住，日志 `upstream unreachable`，读数表里写的是失败）；经中心代理的请求和上游的回答；借用来源续期的那一下。

**一次的结果**（内部 hub 的库：5 个池子来源——3 个 setup token、2 个借来的 Codex，`pool_usage` 20354 行、`fleet_cred_audit` 10972 行、`limit_snapshots` 14919 行、`quota_snapshots` 2340 行；通行证、吊销、hub 自己的三张封存表都是 0 行；裸 key）：

| 段 | 结果 |
|---|---|
| A1（hub 照常服务） | 15 张表全部 `ok`，冲突 0，**13.3 秒**（pool_usage 6.9 秒、limit_snapshots 3.7 秒、审计 2.1 秒） |
| A2 窗口 | 增量 2.2 秒（只补 2 张测试通行证）；`reseal-hub` 三张表 0 行；停 hub 到远程 hub 答 200 **1.5 秒**。第一次照原来的写法 `reseal-hub --hub-url` 退出 1（连接被拒，见 A2 开头，本页已改） |
| 远程下抽查 | 5/5 来源在核心打得开；内嵌签的通行证 verify 通过、内嵌吊销的仍是 revoked、核心签的 200；续期 200；预算读数（`/v1/fleet/person-usage`、`/v1/usage`、`/v1/account-usage`、`/v1/limits`）和内嵌时逐字节一样；`/healthz` 推送三项都是 0；核心直读额度被封住 |
| R2 导回 | `migrate --back` 2.4 秒（远程签的 1 张、它的吊销 1 次、读数 5 行）；`reseal-hub --back` 0 行；内嵌下来源、通行证、吊销、读数都对；窗口 39 秒（31 秒是等待） |
| 再切远程 | 增量 0 行；窗口 **3.6 秒**；通行证和读数同上 |

本页因此改了这几处：A2 开头和每一条带 `--hub-url` 的命令（连接被拒怎么处理）；「哪些 key 搬家」加了借用那一行；加了 A-1（先升版本）；A2 第 3、4 步写明三张表 0 行、库里没有通行证时怎么核对；R2 第 3 步写明读数表有 update 是正常的；R2 的窗口比 A2 长。
