# 服务健康与首次回复计时

T1111 / K2CN，PNWW R3、S4、C3。公开入口 `/status`，接口 `GET /v1/status`，无需登录。私有扩展 `GET /v1/health` 与兼容入口 `/app/health` 继续经过 viewerOnly。归类：核心。服务稳定性、故障可见性和租户隔离属于接入层职责，不改原生 Agent 工作流，也不新增常驻服务。

## 设计判断

解决用户无法判断服务是否故障、运维靠手工拼日志的问题，直接支持可靠接入。复用 hub、数据库、主副本选举、微信签码、通知通道与已有延迟数据；没有新依赖。页面缺数据显示未知或降级，不承诺端到端可用性。只保留耗时、固定组件标识和公开事件说明，不保存探测响应、凭据或会话内容；成员的机器数据按自己的 EntryHome 过滤。功能是接入层的可观测性，不替代模型或 Agent 原生功能。

## 计时口径与漏报

`fleet_chat_timings.at` 新写入统一为 Unix 毫秒。初始化将旧秒值乘 1000；滚动发布期间读路径仍兼容旧副本写入的秒，迁移重复执行安全。

原链路有四个缺口：旧版 `newChat` 没开计时；按完整 worker 地址存储导致 `<fleet>/<fid>` 切换为 `fid:<fid>` 后找不到；必须等 home 层才上报，没有按首次可见回答停止；在发送前删除时钟，网络失败就丢失。修复分别是统一旧入口计时、FID 键、首次显示文本停止、完成结果写入 sessionStorage 队列。队列每 15 秒、联网和加载时重试，hub 用随机 ID 的 receipt 表事务去重。最多保留本标签页 50 条待发结果。

这解释了代码能够丢样本的路径，不宣称仅凭代码能还原历史六个样本之外的全部启动。只统计十分钟内成功完成且送达的网页会话；未收到回复、空会话和关闭页面不是成功样本。页面明确显示这个选择偏差；样本数只在登录后的明细显示。

`GET /v1/fleet/chat/timing?days=7` 仍为管理员接口，增加 `daily`（UTC 日期 → agent → spread）与 `agents`。公开健康页显示相同口径的 24h / 7d p50、p90，不公开 n。阶段缺失不当作零秒。

## 每分钟探测

`RunHealth` 用既有 Elector 的 `health` 锁，只由一个副本跑；单机 SQLite 沿用单副本语义。组件与分钟构成唯一键，持久化连续失败状态，跨重启、滚动发布去重。每次网络请求最多 5 秒，组件上下文最多 8 秒。记录保留八天，未结束事件保留。

| 标识 | 检查 |
|---|---|
| claudefleet / ccquota / tokenman | 从现有 PublicHosts、SiteHosts、ForwardedHosts 的已登记入口取 `/healthz`，不跟重定向 |
| core | FleetPublicURL 的 origin `/healthz`，不通过边缘别名 |
| wechat | 复用 WxGateway.qrCreate 的取令牌与签码路径；保留一个登录 scene 号，普通登录随机分配排除它；一分钟临时码不展示、不保存，不创建 cookie、登录、用户或通知 |
| workbench | 绕过本地令牌缓存，读取现有 `/internal/wx/token` 并检查响应，不存响应内容 |
| notify | FLEET_NOTIFY_KF_URL 下的 `/healthz`，只 GET，不创建通知 |
| releases | 读取当前 stable 指针所指构建的 manifest.json |
| relay | 经 FleetPublicURL 的公网入口打开 `wss://<host>/v1/node/peer-relay-canary`，收 `ready` 握手、回显一帧随机字节（任务 FQAR，见下「会话可达性」） |

`CCQUOTA_HEALTH_TARGETS` 可覆盖 HTTP 检查的目标，是 JSON 对象，键为固定组件标识。例如 `{"claudefleet":"https://fleet.example.com/healthz","notify":"https://notify.example.com/healthz"}`。配置留在部署环境，不进健康 API。微信和发布检查始终复用已有配置。没配置的组件显示 unconfigured，不是假绿。

连续 **3** 个相邻分钟失败才创建事件；中间缺一分钟、成功或未配置都会打断序列。事件首次创建调用既有 `s.notify`（FLEET_NOTIFY_CMD → ccquota notify → FLEET_NOTIFY_KF_*）；持续失败不重复通知。沿用通知器现有交付语义，不新增推送渠道。kf-notify 只入 ops 收件箱，企微策略不变。首次成功将事件 ended 写为毫秒。

**零散失败也要说**（#5798）。连续三分钟才开事件，所以 2026-12-02 12–16 UTC relay 每小时失败 9–16 分钟、wechat 9–10 分钟，却没有一条事件、没人知道。探测的 leader 在内存里记每个组件最近 60 分钟的失败分钟数，达到 `CCQUOTA_HEALTH_HOURLY_FAILS`（默认 10，`0` 关）时调一次 `s.notify`（「failed N of the last 60 probes」），同一组件一小时最多一次。换 leader 重新计数；不写库、不开事件、不进公开页。

## 公开接口与缓存

`/status` 和 `/v1/status` 在身份、trial、view-as 中间件之前处理，使用严格路径匹配和 GET / HEAD，不读取 cookie 或身份。带管理员 cookie、Authorization、as 或任意查询参数的请求也只返回相同公开内容。页面单独渲染，不启动登录后控制台的用户、配额或会话请求。

公开 DTO 只含整体状态、固定组件状态、24h / 7d 首次回复分位数、整体 RTT 平均/最高/失败率、事件与公开说明。不返回计时样本数、人数、机器数、机器列表或身份字段。当前只有整体延迟，没有足够可靠的区域维度，故不猜地区。内部接口继续复用原查询；登录后的明细始终 `no-store`，不混入公开响应。公开页按用户点击单独读取私有扩展，登录失效时清除已显示的私有数据。

每副本一个固定大小缓存，锁合并刷新，30 秒一次数据库快照，同时序列化中英文两个版本；查询参数、身份或 Host 不增加缓存项。数据库失败也缓存 30 秒，响应通用 503 + Retry-After，不返回 SQL。成功响应 `public, max-age=30, s-maxage=30`，页面每 60 秒读取；生成时间保留，不把缓存读取时间当探测时间。无 stale-if-error，客户端更新失败显示未知/旧数据。共享缓存与进程缓存叠加最多约一分钟。

页面和 API 共用每副本全局令牌桶：60 请求/秒，突发 120；超过返回 429、Retry-After: 2、no-store。无 IP / 用户键表，伪造转发头也不能绕过；限流在查库前。它保护 hub 和数据库，不替代边缘 DDoS 防护。公开说明写入仍经管理员同源校验；公开读取也过滤历史地址/凭据形态。不得填写任何机器名、登录名或身份信息。

## 权限、状态与管理数据

普通成员只读固定服务标签、时间、状态、耗时、聚合计时、公开事件，以及自己家机器的 24h RTT 汇总；机器名和 login 不序列化。管理员机器也用匿名编号。查询错误返回通用 503，不暴露 SQL 或上游错误。超过三分钟的探测是 unknown；有 failed、unknown、unconfigured 就整体降级，三个用户入口均 failed 才是故障。服务端探测不等于用户网络可用性，页面依赖 hub 本身。

管理员多读最近 15 分钟探测、UTC 每日分 agent 分位数、当前与近七天发布、当前副本最近一小时请求/5xx、当前副本数据库连接池。请求不是全副本总量；DB 等待次数是进程累计，不是 RDS CPU。CPU、额度字段为 null，待 CloudWatch 接入。

`POST /v1/health` 仅管理员同源请求可写事件的 `note_zh` / `note_en`，长度受限、拒绝地址形态和明显凭据内容；前端作为纯文本显示。说明是公开内容，不可粘贴诊断日志。写入记审计。站点 edition 决定页面语言（sandbox 英文，其余中文）。

## 会话可达性（任务 FQAR）

2026-11-02 看台经 hub 的 peer-relay 进 pod 的路一直 426 好几个小时，公开页的 failure_rate 仍是 0：hub 自己的 ping 只量 hub↔节点，从不走看台→节点。补两件事。

**`relay` 组件（合成探测）**。`ReachCanaryPath`（`/v1/node/peer-relay-canary`，`tokenledger/hub/api/reach_canary.go`）是 peer relay 旁的一个回声：WebSocket 升级后发 `{"type":"ready"}`（与 SSH 中转同一握手），之后把二进制帧原样送回，最多 4 KiB、10 秒。探测由 `RunHealth` 的 leader 每分钟从 hub **经自己的公网地址**打开它（FleetPublicURL → `wss://`），所以覆盖 DNS、TLS、负载均衡与 ingress 的 WebSocket 升级（426 那次的形状）、副本接受、中转握手和帧。它不问任何节点、不需要任何人的机器或 pod、不读身份、只记探测自身的状态和耗时；匿名可达，所以每副本最多同时 4 个、令牌桶每分钟 30（突发 10），超出 429。它**不**证明节点回拨或 pod 自己的代理——那部分由下面的看台上报量。失败三分钟照常开事件、走 `s.notify`。`CCQUOTA_HEALTH_TARGETS` 的 `relay` 键可覆盖目标。

**看台上报（真实数据）**。每台看台所在的机器（家机器）上，`bin/fleet-reach-report.py tick` 由 cleanup 守护每分钟调一次、自己一小时最多发一次（失败 600 秒后重试；`FLEET_REACH_REPORT=0` 关），读本登录的 `logs/view-switch.ndjson`（每次进会话）与 `logs/peerlink.ndjson`（常开连接的 up / down / retry / probe），把最近 48 小时折成按（小时，连接，路线类别）的行，`POST /v1/fleet/reach-stats`（会话、viewer token、节点 token，或连接证书签名 `fleet-reach-stats <ts>`，命名空间 `fleet-reach-stats@claude-fleet`）。整行重发即替换，可重复发送。表 `fleet_reach_stats`：`hour, src, link, route, attempts, ok, enter_hist, want_ms, up_ms, recover_hist, at`，主键 `(hour, src, link, route)`，保留 90 天（`probeHealth` 顺带清理）。

- 不传名字：`link` 是 `sha256(salt, 机器, 登录)` 前 16 位，salt 是本登录 `$FLEET_CONF_DIR/reach-salt`（0600，随机）——hub 反推不出；本机会话 `link` 为空。`src` 是 hub 对调用者身份做的哈希，不存名字。逐行校验，名字形状、越界数值、未来或 90 天前的小时一律单行拒绝。
- 路线类别：`local`（看台本机）· `direct`（tailnet / lan / entry）· `relay`（peer-relay / hub-relay）· `unknown`；远端进入按那一刻 peerlink 账本里该连接最后一条路线归类。
- 直方图上界（ms）：150 · 200 · 300 · 500 · 1000 · 2000 · 5000 · 10000 · 30000 · 60000 · 300000 · 1800000，再加一个开放档（`store.ReachBounds`，客户端同一张表）。

口径（`/v1/status` 的 `reach_24h` / `reach_30d`，每个窗口 `all` / `local` / `direct` / `relay` 各一组）：

| 字段 | 定义 |
|---|---|
| `session_reach` | 10 秒内进到会话的次数 ÷ 尝试次数。select-window / web-go / peer-window / peer-select 为成功（耗时超 10 秒算失败）；gone / far-none / unsupported 失败；peer-wait 若 10 秒内该连接有 `up` 算成功（耗时含等待），否则失败；forward 等不算进入。网页终端会话暂不计入 |
| `link_availability` | 想要的连接处于 up 的时间 ÷ 想要的时间。按 peerlink 账本相邻事件分段：up / ok probe 之后为 up，down / retry / 失败 probe 之后为 down；最后一条事件之后最多再算 900 秒（`FLEET_REACH_STALE_SECS`），没有消息的连接不算「想要」 |
| `enter_p50_ms` / `enter_p95_ms` | 成功进入的耗时（看台记录的决策到 select-window 返回），取分档上界 |
| `recover_p50_ms` / `recover_p95_ms` | down→up：有 `gap_s` 用它，否则用 down 起点到 up 的时间，取分档上界 |

任一数字背后的样本不足 20（尝试次数、成功进入数、恢复次数、有想要时长的连接小时数）发布为 `null`，页面显示「—」。公开 DTO 不含 `src`、`link`、计数或时长原值。


Store 测试覆盖秒迁移、重复迁移、混合单位、事务上报去重、故障阈值、重复分钟、缺分钟、恢复再故障。API 测试覆盖匿名拒绝、成员/管理数据边界、未知状态、说明权限、地址拒绝、WeChat 61004、重复故障通知、恢复、签码不创建用户登录 scene、重定向拒绝和 edition。浏览器计时测试覆盖 FID 地址切换、过期、首次回答与上报重试。

上线后匿名打开 `/status` / `/v1/status` 确认双语、缓存、无身份字段；登录后读 `/v1/health` 确认所有目标均已配置、每分钟出现新行；签码不暴露二维码。以成员和管理员打开 `/app/health`，390 和 1440 宽检查布局、中英文、样本数与权限。仅显示真实生产读数，不用测试写入污染计时。

公开变更测试覆盖匿名/成员/管理员返回同一公开 DTO、私有扩展认证不变、双语共用快照、并发命中不访问数据库、失败缓存、GET/HEAD/POST、突发与续充限流、公开 HTML 无私有 CSP 地址。

## 从各地访问（vantage）与定时任务送达

`tokenledger/hub/api/health_vantage.go`。服务端探测看不到用户那一侧（国内经阿里云 GA 的路、跨境那一跳、当地 DNS），所以在别处放探测点：`bin/fleet-vantage-probe.py`，每分钟用 curl 测 `site`（`/`）· `ready`（`/readyz`）· `signin`（`/oauth/authorize` 跟到登录页）· `mcp`（`initialize` + `tools/list`，带探测人的只读 agent key）· `claudefleet`（配置了 `CLAUDEFLEET` 时，国内入口的 `/readyz`），记 DNS / 连接 / TLS / 首字节 / 总耗时，`POST /v1/health/vantage` 上报。

- 身份：探测点用一把普通的只读 agent key（`tm_…`，探测专用的人名下），`CCQUOTA_HEALTH_VANTAGES` 把探测点 id 映射到允许它上报的 grant id（只放 id，不放密钥），key 不对 401、替别的探测点报 403。
- 上报走 `core.tokenman.io`（没有 CN geo 记录，走 CloudFront），被测的是 `tokenman.io`（国内走 GA），两条路互不牵连；报不出去的分钟留在本机队列，补报时带原来的时间（最多 2 小时前），所以「探测点那条路断了」记为失败，而不是空白。
- 每分钟写 `fleet_health_vantage`（只存目标名、ok、各段耗时）和 `fleet_health_probes` 的 `vantage-<id>` 一行（有一项失败即 failed）：连续三分钟失败开事件、走 `s.notify`，复用同一条规则。超过 5 分钟没有上报 = 「探测点离线」，不开事件、不算故障。公开页只给成功率与 p50 / p95（成功的请求），样本 < 20 显示「—」，7 天聚合缓存 2 分钟。
- `schedules` 组件：真实定时任务那条路——近 24 小时内运行超过 3 小时还没结束、结束超过 15 分钟结果没交出（`delivery_queued=0`）、`schedule_result` 通知 15 分钟没发出，任一项即 failed。不建探测用的定时任务（那要一台机器和每天的 token）；公开页另给近 24 小时 / 7 天的运行成功率与微信通知送达率。
- 部署：国内点在上海一台 Mac mini（用户 crontab，每分钟一次，不让机器保持唤醒），美国点是加州一台托管 Mac 上的 fleet service（`--every 60`）。key 放在各自机器的 `~/.config/fleet-vantage/env`（0600）。

## 调用方网络（管理员）

谁在调用 Agent 入口：`/mcp`（POST = 一次 JSON-RPC，GET = SSE 流）、`/oauth/token`、`/oauth/authorize`、`/oauth/register`，按**网络类型**按小时计数（`api/caller_net.go`，表 `fleet_caller_net`，留 31 天）。

- **调用方地址**：X-Forwarded-For 里最右边一个公网、且不在 `CCQUOTA_FRONT_DOOR_IPS` 里的地址，否则 socket 对端。今天三条路都在 forwardedTrust 之前把地址交好：加速器（PROXY protocol → traefik 追加客户端）、深圳入口（X-Forwarded-For 最左）、CDN（CloudFront-Viewer-Address）。加速器改成「在边缘卸 TLS、按 HTTP 回源」时，把它的回源地址写进 `CCQUOTA_FRONT_DOOR_IPS`，否则所有调用都会被算成阿里云。
- **分类**：用聊天入口已加载的离线 ip2region 库（`CCQUOTA_FLEET_CHAT_GEO_DB`）的 ISP 字段：腾讯云 · 阿里云 · AWS · 其他云 · 运营商（`isp`）· 不明；地区 `cn`（大陆）/ `intl`（含港澳台）。库里没有的记 `unknown`。
- **入口**：`cdn`（带 CDN 密钥）· `edge`（深圳入口转发的主机）· `direct`（直达集群前端 —— tokenman.io 大陆解析时就是加速器）。
- **存什么**：小时 × 路由 × 入口 × 类型 × 地区的次数、5xx 次数、新 MCP 会话数（不带 Mcp-Session-Id 的 POST，即 initialize）、hub 自己的处理时间（分档 ≤100/300/1000/3000 ms，SSE 流不计时）。**不存地址、人、会话号。**
- **在哪看**：`/v1/health` 管理员段的 `callers_24h` / `callers_7d`（每行均值、最大、p50/p95 分档上限，-1 = 超过 3 s）；公开 `/v1/status` 不带。
