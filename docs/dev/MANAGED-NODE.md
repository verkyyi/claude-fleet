# 托管机器：身份、信任与期望状态

Linux / Aliyun ACK 的单登录安装与容器生命周期见 [MANAGED-LINUX.md](MANAGED-LINUX.md)（#3022）；下面的 launchd / macOS 操作仍用于 Mac。

EPIC #2329 共同约定 1：**机器的期望状态在入口。** 入口为每台托管机器存一份
「应有的样子」；机器上的守护每个周期把实际状态收敛到它，`fleet doctor` 的机器部分
就是两者的差。这份文档是那份「应有的样子」的约定——C2（#2214）建了它，C3–C6 读它。
加一个字段，先改这里。

## 1. 信任在机器上；机器 = 加入时的那台，不是自报的机器名

一台机器在入口的身份是它加入时换到的**节点令牌**（一个 endpoint，`ep_…`），
加入时记下它是哪台机器（`endpoints.enrolled_host`）。**信任只在机器上**（#3300，人定：
「trust shall be set on machines, not login」）：`fleet.node_trust.<机器>`，一台机器上
每个登录 / endpoint 都随它。机器名（hostname）是 agent 自己报的，谁都能报成别的——
所以按的是**加入时**的机器，不是现在报的名字（#2214）。

| `trust_source` | 说明 |
|---|---|
| `machine` | 加入时那台机器的设置 `fleet.node_trust.<机器>` |
| `name_borrowed` | 报的名字是可信机器，但它不是用这个名字加入的 → 不可信、hello 审计一行 |

谁写机器的信任：

- 操作者：`fleet-node-trust.sh set <机器> trusted|untrusted`（`PUT /v1/fleet/settings`），或
  `PUT /v1/fleet/nodes/<ep>/desired` 带 `trust`——写的是这个 endpoint 加入时那台机器；
- 可信加入码（托管路由默认）：兑换时把 `trusted` 写到它加入的机器上；操作者明说过
  `untrusted` 的机器不被它翻掉；
- 入口开号（`loginJoinCode`）：码里记着开在哪台机器，新登录就按那台入册、随那台的信任，
  不管它报什么名字。

加入时记下的机器（`enrolled_host`）：码里写了机器就用码的；否则用加入时报的名字；
没报名字记 `?`（谁也不随）。旧的按 endpoint 的信任（`endpoints.trust`，加入码 / 旧的期望状态写）
入口启动后一次性迁到机器（`fleet.node_trust_machines_migrated`；同一台既有可信又有操作者
标的不可信 ⇒ 不可信），之后不再读。判定只在一处：`hub/api/fleet_trust.go` `nodeTrust`。

## 2. 加入码

```
POST /v1/fleet/nodes/join-codes      （操作者）
  {"label": "mac-a"?, "trusted": true?, "role": "managed"?, "kind": "fixed"?}
→ {"code": "fj_…", "expires_at": …, "command": "…", "trust": "trusted", "role": "managed"}
```

- 缺省：`trusted: true`、`role: managed`、1 小时；`trusted: false` 发不带信任的码。
- 旧路由 `POST /v1/fleet/join-codes` 照旧：不带信任、10 分钟。
- 码只存哈希；兑换（`POST /v1/node/join`）与登记 endpoint 在一个事务里，一次、过期即拒。
- 加入码不进任何 issue、评论、提交、日志（共同约定 8）。
- 托管码的 `command` 是 `curl -fsSL <入口>/install/bin/fleet-node-install.sh | sudo bash -s -- --hub <入口> --join <码>`（§8，入口自己的客户端包里那份，不连 GitHub）；不带角色的旧码仍是 `fleet-node-join.sh` 那一行。

## 3. 期望状态

```
GET /v1/fleet/nodes/<ep>/desired     （操作者）
PUT /v1/fleet/nodes/<ep>/desired     （操作者；只有操作者能写）
GET /v1/node/desired                 （机器自己，节点令牌）
```

GET 的回答：

```json
{
  "endpoint_id": "ep_…",
  "version": 3,
  "release": "4ffae0a5…",
  "components": {"ccquota": "prod-02e8161b", "claude": "2.1.3", "codex": "0.10.0", "runtime": "4ffae0a5"},
  "accounts": ["dave", "globex"],
  "spare_accounts": 2,
  "trust": "trusted",
  "trust_source": "machine",
  "role": "managed",
  "updated_at": "2026-10-08T03:00:00Z",
  "updated_by": "…"
}
```

| 字段 | 含义 | 约束 |
|---|---|---|
| `version` | 入口每写一次 +1；0 = 从没写过 | 入口给，不可写 |
| `release` | 这台跑的发布版（stable 标签所在提交） | 标签或提交，≤ 80 |
| `components` | 各部件钉住的版本：`ccquota` `claude` `codex` `runtime` … | ≤ 32 项，名字小写，版本 `[A-Za-z0-9.+_-]` |
| `accounts` | 这台应有的系统账号 | ≤ 64，系统登录名：`^[a-z0-9_][a-z0-9_.-]{0,31}$`（和守护的 `LOGIN_RE` 同一条——数字开头的 `9lives` 算，`.`、`-` 开头的不算） |
| `spare_accounts` | 这台（或这个集群）备好的空账号数——入口补备用的唯一来源（claude-fleet#3501）；写了 0 就是 0，没写过按 `fleet.spare_max`（默认 1），都不超过 2、也不超过登录上限剩下的空位（claude-fleet#4673） | 0–32（超过 2 按 2） |
| `trust` / `trust_source` / `role` | 所在机器的信任与身份上的角色（§1） | PUT 里可带 `trust`：`trusted` / `untrusted` / `""`（去掉，读不可信）——写到这台 endpoint 加入时的机器上 |
| `cred_relay_url` | 入口的凭据中转（`CCQUOTA_FLEET_CRED_RELAY_URL`，claude-fleet#4010）：只在机器自己的 GET 里、只在入口配了时出现；`fleet node install` 把它留在 `expected.json`，Linux 上每个开出来的账号拿它当 `FLEET_CRED_RELAY_URL`（root 的 `credsep/<login>.conf`） | 入口给，不可写；没配 = 没这个键 |

PUT 的请求体就是上面可写的字段，外加可选的 `if_version`（读到的版本；对不上 `409 version_conflict`，什么都不写）。
未知字段 `400`——凭据不会有地方落脚。每次写审计一行（`node_desired`），改信任另记一行（`node_trust`，`machine:<机器>`）。

## 4. 机器报「收敛到哪了」

心跳（`control.Heartbeat`）带：

```json
"desired": {"version": 3, "release": "4ffae0a5…", "diff": "codex 0.9.0 → 0.10.0"}
```

- `version`：上次收敛完成时读到的期望版本；
- `release`：实际在跑的发布版；
- `diff`：还差什么，一行；空 = 已一致。

不管理任何东西的旧 agent 不带这个字段，入口的名册也就不显示期望 / 实际两栏——一字不差。
名册每个节点多出 `trust_source`、`role`、`desired {want, reached, want_release, release, diff}`；
入口「机器」页的卡片显示「可信 · 来自加入码」和期望 / 实际两栏。

## 5. 一个版本内新旧并存

- 旧节点：按它加入时的机器（`enrolled_host`，老数据回填为当时报的名字）。
- 迁移时 `enrolled_host` 用每个 endpoint 当时报的名字补齐，所以 mac-a / mac-b 现有的登录一个都不掉。
- 下一批删旧规则（`# compat-1v: 下一批删`）：那时每台机器都已凭托管加入码重新加入（C1 / C8）。

## 6. 一个节点程序服务整台机器（C5，#2333）

托管机器只跑**一个** `ccquota agent --machine`：root 运行，由守护（C3）的 `node-agent`
子进程拉起，取代每个账号一份的 `com.ccquota.agent.<login>`。

| 文件 | 内容 | 谁写 |
|---|---|---|
| `/var/db/fleet-node/machine.env` | `CCQUOTA_HUB_URL`、`CCQUOTA_TOKEN`（**机器自己**的节点令牌，§1） | 安装 / 迁移（C1 / C4），root 600 |
| `/var/db/fleet-node/logins/<账号>.env` | 这个账号原来那份 agent 的设置（`CCQUOTA_*`、`FLEET_CONF_DIR`），`CCQUOTA_TOKEN` = **这个账号**的节点令牌 | `account adopt <账号>` 写（#2387）：键取自旧 `com.ccquota.agent.<账号>` plist 的 `CCQUOTA_*` / `FLEET_CONF_DIR` + 这个账号 node.env 的 `CCQUOTA_*`（凭据隔离的从 credsep 存储读，带 `CCQUOTA_FLEET_CRED_STORE`），旧 agent 一起进 attic；`account release` 删它、放回旧 agent。root 600；别人能读写就拒；`logins/` 一变，守护重启节点程序——账本里有正在跑的账号操作时先等它结束（最多 `FLEET_NODE_RELOAD_HOLD` 960 秒，#2918） |
| `/var/db/fleet-node/agent/<账号>/account-ops.json` | 节点程序的账号操作账本：见过的 op_id、正在跑的操作（pid、哪个登录，不含加入码）、入口还没确认的结果 | 节点程序写（root 600、一次 rename，#2918）：重启后照账本补发结果，被截断的操作答成失败（写明登录在不在）；入口按同一 op_id 再问时不重跑。守护读它的 `inflight` 决定要不要先等再重启 |
| `~<管理员>/<登录>-onboard/op` | 开号脚本记下的「这个登录是哪次 op 建的」：`op=` `pid=` `started=`（第 1 步之前），跑完追加 `done=` 和结果行（credsep 最后） | fleet-login-new.sh 写（管理员 600，op_id 来自节点程序给的 `FLEET_LOGIN_OP_ID`，#2928）。不靠账本也认得出同一 op：登录已在、记号是同一 op ⇒ 跑完了按结果答成功、还在跑就等、半路停了就收回（fleet-login-remove，家目录保留）再报失败；开号失败而登录是这次 op 建的也当场收回 |
| `/var/db/fleet-node/agent/<账号>/` | 每个账号的游标、待发队列 | 节点程序自己 |

`machine.env` 在、`logins/` 里至少有一个 `<账号>.env` 之前，守护显示 `node-agent waiting — … missing`，不启动（空的 `logins/` 不算，#2421）；最后一个账号 release 掉，它停下回到 waiting。

**连接**：节点程序用机器令牌连一条线（hello 能力位 `machine`），每个账号在这条线上
各说一次 hello，带自己的令牌（`login_token`）；之后这个账号的每条消息都带 `login`。
入口把每个账号仍当一个 endpoint（名册行、租约、中继、开号都不变），只是线共用。

**错账号一律拒**（BREAK-IT `machine-agent-wrong-login`）：入口只认令牌所属的登录名
（`os_user`；从没上报过的照 hello 记）、同一台机器、不是机器自己的令牌
（`hub/api/node_machine.go` `loginEndpoint`，唯一一处），否则答 `WRONG_LOGIN`、
那个账号不上线、审计记 `machine_login REFUSED`；发给这条线上没有的账号的消息两端都答
`WRONG_LOGIN`，不交给任何账号。

**账号重登记不切断机器的线**（#2501，BREAK-IT `machine-lane-reissued`）：令牌在机器守护手里的账号，
在入口上就只有这一份。这个账号正由机器连接服务时，设备重登记（旧版 `fleet host on` /
`fleet login` 的 node-pass）**不换发**，答 409 `machine_managed`；别处换发了的，旧令牌再认
10 分钟（`ReissueTokenGrace`）。过了宽限还拿旧令牌来的 hello，`WRONG_LOGIN` 写明「这个登录在
… 重登记过」和修法。被拒的账号：节点写 `<state>/agent/<账号>/lane.json`、机器心跳带
`logins_refused`（Machines 卡片红字「令牌失效 · 需要 relogin」），守护 `status` 一行
`lane <账号> 令牌失效`、`status --check` 退 3、doctor `node` 行 WARN。修：
`sudo fleet-node-supervisor.py account adopt <账号> --rejoin`——以这个账号的设备密钥
（`fleet-login.py node-pass`，降权到它）向入口要新通行证，写进凭据库与 `logins/<账号>.env`，
节点程序重读后上线；不要管理员的浏览器会话（设备没登记过就先以这个账号 `fleet login` 一次）。
一个账号的被拒 lane 只是这个账号的事：Linux 托管机器的就绪探针不看它（#3333——曾让负载均衡摘掉
pod、22022 的门对每个登录都死了）；账号已不在（OS 登录、`accounts.json`、`logins/<账号>.env` 都没有）
的 lane 不算；`account forget` 把 `agent/<账号>/` 挪进 `attic/agent-<账号>-<UTC>`（BREAK-IT `linux-stale-lane-door-down`）。

**删号要完全磁盘访问**（#2973，BREAK-IT `login-remove-dscl-denied`）：macOS 不让没有「完全磁盘访问」
的进程删用户记录，root 也不行（`dscl . -delete` 答 `eDSPermissionError`）。入口下发的删号由节点程序跑，
它的进程链归守护的解释器（launchd 起的 `python3`）。守护每 5 分钟以 root 读一次 TCC 库，读不到就记
`state.json` 的 `fda`，`status --check` 退 4、doctor `node` 行 WARN，点名要加的程序。修（一个人点一次，
程序拿不到）：系统设置 › 隐私与安全性 › 完全磁盘访问 加上那个程序，再
`sudo launchctl kickstart -k system/com.claude-fleet.node`。没授权前，卡住的删号由 admin 经 ssh 手跑
`sudo fleet-login-remove.sh <账号> --delete-home --apply`（删号脚本被拒时最后一行就是这条）。

**删号不再等这个授权：走本机 ssh**（#2994）。sshd 的会话在「系统设置 › 通用 › 共享 › 远程登录 › ⓘ ›
允许远程用户完全磁盘访问」开着时自带完全磁盘访问，所以删号脚本读出自己没有时，先把删的那一步交给
`bin/fleet-login-remove-ssh.sh`：root 的钥匙 `/var/db/fleet-node/remove-ssh/id_ed25519`（known_hosts 取本机
主机公钥，不首次信任）授给跑删号的 admin，`authorized_keys` 里一行
`from="127.0.0.1,::1",restrict,command="/bin/bash '<current>/bin/fleet-login-remove-ssh.sh' forced"`——强制命令
只认 `probe` 与 `delete <登录名>`（普通登录名、uid ≥ 501、不是 admin 组、不是自己），删记录、清
`com.apple.access_*` 组。钥匙由 `fleet node install` 的「删号通道」一步、以及每次删号自己设（幂等）。走不通时
（远程登录关着 · 钥匙没被收 · 那个开关没开 = exit 7）各说一句，然后照原路直删；节点程序有完全磁盘访问时只走原路。
要做一次：在机器上打开「远程登录」和它的「允许远程用户完全磁盘访问」，跑删号的 admin 在远程登录的允许名单里。

**管理员 agent 一个固定签名身份，授权跨版本有效**（#3433，BREAK-IT `codesign-identity-switch`）。macOS 的
隐私保护（TCC）按签名身份记授权：不是苹果的程序，记的是它的指定要求（`identifier … and certificate leaf = H"…"`）
加路径。发布版的 ccquota 由 Go 链接器临时签名（ad-hoc），指定要求就是它自己的 cdhash，每次换版都变；管理员
agent 跑的又是 `<sha>/bin/ccquota`，路径也每次变——所以人手给它的「完全磁盘访问」换一次版就不算数，开号删号又
碰到授权框、`eDSPermissionError` 或卡住（#3034 · #3167 · #3405 · #3419）。现在：

- **每台机器一个身份，只生成一次**：`bin/fleet_node_codesign.py`，自签的代码签名证书（CN「claude-fleet node
  <机器名>」，100 年），私钥在本机生成、只进 root 才能读的钥匙串 `/var/db/fleet-node/codesign/`
  （目录 0700；钥匙串密码 `keychain.pass` 0600，和 machine.env 里的节点令牌一样只在本机，从不进仓库、配置、
  issue 或评论；`security` 的密码经 stdin 给，不上 argv）。证书不需要设信任（TCC 比对叶证书的哈希），所以不弹
  任何框。已有身份永不重生成：缺一块是要人看的错误，不是悄悄换身份、让所有授权失效的理由。
- **更新器每次暂存都签，验过才切**：`<sha>/bin/ccquota` 用这个身份重签（identifier `com.claude-fleet.ccquota`），
  签完不满足指定要求就拒掉这次暂存（`failed`，什么都不切）；#3433 之前暂存的 current 下一轮就地补签。
- **守护进程里签名**（BREAK-IT `codesign-daemon-no-identity`）：macOS 26 的 `codesign` 只在搜索列表里的钥匙串中
  找身份，带不带 `--keychain` 都一样，所以签名那一下把身份钥匙串加进用户域搜索列表、签完放回（#3703）。更新器是
  launchd 系统守护进程（root、没有 HOME、没有用户会话），那里 `codesign` 只查**系统域**的列表：root 下第一次得到
  `no identity found`，就把钥匙串加到系统域列表末尾再签一次，签完拿掉——原有的每一项原样留着，本来就在列表里的
  （人手工加的）不动，列表读不出或是空的就不写。第一次就签上的机器（macOS 27、交互式 root shell）不碰系统列表。
  **已经卡住的机器**（`update.log` 反复 `failed — …: codesign: … no identity found`）跑的是旧更新器，自己升不上来，
  要人做一次：`sudo security list-keychains -d system` 记下现有各项，
  `sudo security list-keychains -d system -s <现有各项> /var/db/fleet-node/codesign/identity.keychain-db`，
  等更新器换到带这个修复的版本，再 `sudo security list-keychains -d system -s <现有各项>` 把它拿掉。
- **管理员 agent 跑一个不变的路径**：`/Library/Application Support/claude-fleet/agent/ccquota` 是 current 那份
  签好的 ccquota 的实拷贝，换版、回退时整个改名替换；credsep meta.json 的 `agent_argv[0]` 指向它（#3034 的
  跟随照旧，只是路径换成这个）。路径 + 指定要求都不随版本变，授权就一直有效。
- **授权了就不再绕开**：节点程序每次跑账号脚本前读一下系统 TCC 库（只有带完全磁盘访问的进程链读得到，5 秒
  没答 = 没有）。读得到：脚本作为它自己的子进程跑，访问记在已授权的固定身份上，`sysadminctl -deleteUser` /
  `dscl` 直接成功（完全磁盘访问覆盖 sysadminctl 要的 SystemPolicy 类权限，不会弹框）；读不到：照旧经
  `fleet-tcc-disclaim.py`（只拒不弹，#3167）。授权被收回，下一次就又绕开。`FLEET_ACCOUNT_DISCLAIM=1` 总是绕开。
- **体检**：`fleet doctor --machine` 的 `codesign` 行 PASS 写出身份和要求；没有身份、某份没签上就 WARN（下一轮
  补签），从不 FAIL。不是 macOS、缺 `codesign` / `security` / `openssl`、或 `FLEET_NODE_CODESIGN=0`：什么都不做，
  和以前一样。

**要人做一次（每台机器）**——授权只能人在屏幕前点，程序拿不到：

1. 看身份：`sudo python3 "/Library/Application Support/claude-fleet/current/bin/fleet-node-update.py" codesign`
   （打印 CN、sha1 和指定要求；`codesign: no identity yet` 就等更新器下一轮，或 `… codesign ensure`）。
2. 系统设置 › 隐私与安全性 › 完全磁盘访问 › ＋，⌘⇧G 输入
   `/Library/Application Support/claude-fleet/agent/ccquota`，加上并打开开关。
3. 重启管理员 agent：`sudo launchctl kickstart -k system/com.ccquota.agent.<admin 登录名>`。

之后换多少次版都不用再做。只有删掉 `/var/db/fleet-node/codesign/`（换了身份）才要从第 2 步重来。机器节点程序
（守护起的那个）的进程链归守护的解释器——苹果签名的 `python3`，身份不随我们的版本变，上面「删号要完全磁盘访问」
那段给它的授权同样跨版本有效。

**以账号身份跑**：每个账号是进程里一个租户；它启动的每条命令（`fleet-control.py`、
开号脚本、中继、git、tailscale）降权到这个账号——uid / gid / 附属组、`HOME` / `USER` /
`LOGNAME`、工作目录是它的家（`agent/runas.go` `prepCmd`）；root 的机器程序遇到
没带账号的命令**拒跑**，不以 root 跑。写进账号家目录的文件（中继、迁入的会话包、凭据
标记）交还这个账号；订阅凭据只交给共享凭据代理（以 `as=<账号>` 说明是谁的），没有代理
就不领——root 不往账号目录写凭据。

**Codex 用量也以账号身份读**：每个 Codex 档案的续期与账号额度读取（`codex app-server`）不在 root
进程里跑，而是由节点程序以账号身份起自己的 `ccquota codex machine-op`（`agent/codex_machine.go`；
环境是干净的：账号的 `HOME`，`PATH` 只有发行版的 `tools/bin`、账号的 `~/.local/bin` 与系统目录）。
root 只指定 Codex 的路径——机器配置的 `CCQUOTA_CODEX_BINARY`，否则发行版自带的 `tools/bin/codex`；
两者都没有时由账号身份的那条命令自己找，root 从不在账号家目录或账号的 `PATH` 里找可执行文件。
档案登记 `~/.ccquota/codex-profiles.json` 里的目录必须在账号自己的家里、不能是 fleet 自己的目录
（`~/.config/claude-fleet`、`~/.ccquota`、`~/.claude` 及其下，不分大小写），一个账号最多 16 个档案；
登记坏了只关掉这个账号的 Codex 采集（入口上的采集状态写明原因，修好后下一轮自动恢复），不挡整台机器的节点程序。

**旧版本留在 Codex 目录里的 root 文件**（`agent/codex_handback.go`）：每个档案在第一次 machine-op 之前
整理一次，只看目录顶层，不跟随链接，**从不把普通文件交给账号**：节点程序自己的三份记录
（`.ccquota-auth.lock`、`.ccquota-auth-state.json`、`.ccquota-upstream.json`）按名字删掉、由账号身份的
machine-op 重建；root 的 `auth.json`（只一个链接）读出来，严格是 Codex 订阅登录、且正是这个档案上次看到的
账号，才以账号身份写一份新的替换它，否则原样不动，入口上这个档案标 degraded 并写明「重新登录这个档案」；
Codex CLI 自己建的目录（`sessions`、`archived_sessions`、`tmp`、`log`）与档案目录本身（`~/.codex`、
`~/.codex-accounts/<名字>`）用目录自己的描述符交还。

**对话记录的文件监视**：一个账号一个监视器。macOS / BSD（kqueue 每个文件占一个描述符）上机器模式的账号
不监视，靠扫描间隔采集；Linux（inotify 按目录计）每个账号最多监视 1024 个目录，其余也靠扫描间隔。

**读账号家里的文件**：身份（`~/.claude.json`）、凭据文件、对话记录、Codex 登录与记录、`node.env`、
探测结果和账号目录都只在账号家里读，经 `homeDir`（`agent/homefs.go`、`agent/login_files.go`）：
不跟随链接、只读普通文件、有大小上限，账号自己写的文件还要求属于账号。唯一允许的链接是凭据分离后的
`node.env`——它必须正好指向这个账号自己的凭据库 `/var/db/fleet-cred/<账号>/node.env`，且那个目录不归账号。
root 的钥匙串不是任何账号的，机器模式下不读。

**名册**：机器自己那条线标 `machine_link`（永不放会话），它带着的账号标 `via`；
`machines[].links` 是这台机器开着的连接数。入口「机器」页每台卡片一行「1 条连接 · 账号：…」，
`fleet hub machines` 多一列「连接」。

**旧节点**：没迁的账号照旧自己连（`links` 多算一条）；某个账号已经由整机连接带着时，
它残留的旧 agent 被拒（`REFUSED`），不来回抢。旧入口不认识能力位：把机器 hello 当一个
普通节点、账号 hello 当未知消息——整机节点程序退不回去，迁移前先升级入口。

## 7. 整机一个更新器（C6，#2334）

你移一次 stable，每台托管机器上的**所有部件**换到这一版；新版体检不过就整体退回上一版。

**谁移 stable：只有发布列车**（#3141 · #3142 · #3143，EPIC #3139）。`release-train.yml` 测完同一个 `TRAIN_SHA` 后
出入口镜像（调 `hub-deploy.yml` 的部署任务）、发布（`fleet-release-publish.sh`）、挪 stable（`fleet-stable.sh move --train`），
一趟红了当场取消（「红灯即停」）、下一趟照常发。旧的三条路（合并触发的入口上线、`stable-auto.yml` 的自动挪动、
挪完自动派发的发布）已退休：`hub-deploy.yml` 只剩列车调用和手动 `workflow_dispatch`（`tag` = 回退），`stable-publish.yml`
只剩 dispatch 作修补；它们留在某个提交上的红 run 不再挡后面的挪动（`fleet-stable.sh` 第 3 道门不算发布类 workflow 自己的 run，
`FLEET_STABLE_DERIVED_RE`；`--ignore-check` 可重复）。BREAK-IT `train-red-holds-lane` · `train-superseded-red`。

**发布版里的 ccquota 是该提交的 Go**（#2930）。发布版的 `ccquota-<os>-<arch>` 取自入口镜像自带的那份，所以入口镜像
构建时给每个 ccquota 盖上它编译的 Go 源摘要（`shared/cmd/ccquota-srcdigest` → `-X main.SrcDigest`；`ccquota version` 第二行
`src <摘要>`）。这些 ccquota 从节点自己的模块编（`tokenledger/agent/cmd/ccquota`，不带 hub 代码，#4813），摘要
只算**节点源**：`tokenledger/shared/` 与 `tokenledger/agent/` 下的文件（含各自的 `go.mod` · `go.sum`，去掉测试、
`testdata/`、`.md`；`release.SourceDigest`，git 一侧是 `bin/fleet-src-digest.py`）——只改 hub 的提交不动它。整个
`tokenledger/`（hub 镜像编的全部）是另一个摘要（`release.ImageSourceDigest` / `fleet-src-digest.py --image`），列车靠它
决定要不要重部署入口，入口与第 8 道门都不拿它比 ccquota。入口建发布版时按该提交
算同一摘要：不等就不建（发布 422 `ccquota:`，等入口镜像重新部署），等了就签进清单的 `ccquota_src`；补建沿用原包的 ccquota。
**发布也可以自带 ccquota**（BREAK-IT `release-ccquota-from-train`）：发布请求每带一个 `dist` 部分（文件名 `ccquota-<os>-<arch>`）——列车从该提交的节点源编的那一套——入口就逐个核对二进制里盖的是不是该提交的节点源摘要（不是 ⇒ 422 `ccquota:` 点名那个文件，什么都不留），核对过的这一套**整套替换**镜像的 dist 建发布版（缺的平台不从镜像补），清单照签 `ccquota_src`；`/v1/fleet/release/artifacts` 报 `dist_upload: true` 表示入口收这种上传，`/v1/node/dist/<平台>` 先给入口手上 stable 发布版（金丝雀压着时是放给大家的那一版）里的 ccquota，没有才给镜像的。不带 `dist` ⇒ 镜像的 dist 与上面的 422，照旧（`# compat-1v: 下一批删`）。
**发布列车自己编 ccquota**（BREAK-IT `node-only-change-skips-hub`）：`node dist` 作业在测试旁用 `bin/fleet-node-dist.sh` 从 TRAIN_SHA 的
节点源编四个平台（与 Dockerfile 同样的 `-X main.Version=prod-<sha7>` · `-X main.SrcDigest=<节点源摘要>`），`发布包` / `release`
用 `fleet-release-publish.sh --dist` 随发布上传，入口逐个核对（422 `ccquota:`），签名前 `fleet-release-sign.py check --dist`
按 sha256 比清单里的每个 `ccquota-*`。于是入口报 `dist_upload: true` 时，`hub plan`（`fleet-train-hub.sh --node-dist`）只比**入口
自己的源**（`fleet-src-digest.py --hub`：`hub/` + `shared/` + 旧路径，不含 `agent/`）：只改 `agent/` 的一趟不重部署入口，改了
`hub/` 或 `shared/` 照旧先部署再挪 stable。入口没报（旧镜像）或列车没带：仍是 **节点源改了的提交要先重新部署入口镜像，stable
才挪得过去**（`# compat-1v`）。`fleet-stable.sh move` 第 8 道门先读入口上**目标提交自己的发布版**（`/v1/fleet/release/<sha>`，
发布已落地时）：签进的 `ccquota_src` 必须是目标的节点源，带 `--dist` 时每个 `ccquota-*` 必须正是列车编的那份；还没发布而入口收上传 ⇒ 说明后放行；
否则比入口 `/v1/fleet/release/artifacts` 的 `ccquota_src` 与目标提交的摘要（`ccquota:`；入口不报 `ccquota_src` 时退回 #2927 按 `/version` 查提交的那条）。
入口因此可以停在 stable 的祖先提交上：只要两者之间没动入口自己的源、`deploy/k8s/` 与站点/文档/控制台（`fleet-train-hub.sh --same`），
`fleet-hub-image.sh` 报 `SAMESRC`、体检 `hub-image` 行是 INFO 不是 WARN；入口收上传时 `source:` 报 `TRAIN`，不再拿镜像 dist 比。机器上 `fleet doctor --machine` 的 `ccquota`
行：清单记了源、二进制的 `src` 不是它 → FAIL（整机退回）；旧发布版没记源、构建提交又不是 runtime → WARN。
更新器是 `bin/fleet-node-update.py`，守护（C3）的 `update` 任务（每 5 分钟一次，`FLEET_NODE_UPDATE_EVERY`），
root 运行。**新 stable 推过来就当拍跑**（#3146，EPIC #3139 C7）：入口的稳定指针一动、以及每条连接第一拍，给报了
`CapRelease` 的连接发 `release {sha, seq}`；整机节点程序（§6）对已在 / 已过的 seq 不理，否则写 `<state>/update-now`
（内容 = sha，root 0644，一次 rename），守护每秒看一眼，有就立刻起 `update`（照旧持锁、照旧医生验收、照旧回退），起跑时消掉；
目标仍是更新器自己读的入口 stable，推送只是叫醒，只前进。没托管的登录由它自己的 agent 跑一次
`fleet-install-sync.sh --now`。定时不动：推送丢了，下一次定时照样切到（BREAK-IT `release-push-lost`）。**托管登录的 `~/.claude/fleet` 就是机器运行时那一份**（#2774；#4669，EPIC #4667 C2）：
**一个直指 `<root>/current` 的链接**——每台一份，登录名下不建树、不存版本目录。`current` 一换，每个登录就跟着换了；
`$BIN/..` 是 root 的只读发布目录。**安装目录只读**（#4668）：登录写的每一条记录（日志、心跳、台账）都在它自己的 `$FLEET_CONF_DIR/logs`，`fleet-install-apply.sh` 的 conf 一步把安装目录里剩下的 `logs/` 搬过去；守护模板的 `StandardErrorPath` 也指向 `~/.config/claude-fleet/`；Python 的字节码（`PYTHONPYCACHEPREFIX`）是缓存，放缓存目录（macOS `~/Library/Caches/claude-fleet/pycache`，其他 `${XDG_CACHE_HOME:-~/.cache}/claude-fleet/pycache`，#4692），不进会被快照、搬迁的设置目录——旧版写进 `$FLEET_CONF_DIR/pycache` 的由 conf 一步删掉，拷整个家目录的几处（move-to-pod、家模板、登录归档）也都排除它。`portability-selftest.sh` PART 4 对 `bin/` 里任何写进安装目录的路径即红，selftest 的影子根也是只读的。
mod 不再按登录拷贝：`fleet_mod_dir` 给 `--plugin-dir` 的是 `<root>/<sha>/mod/fleet` 的**真实路径**（`pwd -P`），
Claude Code 解析插件文件真实路径时都落在目录内（不报「Path escapes plugin directory」，#2964），会话一直用起步时那一版的 mod，
它的 argv 点名这一版，`process_releases` 保这一版不被清（BREAK-IT `managed-login-mod-escapes`）。
把登录接上去的是更新器的 `point <sha>`，**降权到该登录**（它的 HOME / TMPDIR / `FLEET_CONF_DIR`）运行：普通目录先挪进
`fleet.versions/`（不删）→ 一次 rename 把
`~/.claude/fleet` 指向 `<root>/current` → 跑新版的 `fleet-install-apply.sh --tree-from <root>/<旧> --tree-to <root>/<新>`
（两目录比较模式：发布目录里没有 git，改了什么逐文件比两棵树得出；守护重载、hook 合并、技能安装照旧）。
**机器换版时所有登录同时换**：`current` 一动就都换了，切换那一拍（请守护重启之前）每个托管登录各跑一次 apply；
体检 FAIL 整机退回时随 `current` 一起退回、各跑一次 apply；提交后、以及每拍处于发布版时，不是指向 `current` 的登录（被手动指回一份
独立旧副本、开号时那份自己的拷贝）重新指回（BREAK-IT `managed-login-own-copy`；只有打开了 EPIC 挡（`FLEET_EPIC_HOLD_CAP_SECS`）时，有活的批次在跑才先等）。root 用 `account dev <登录> on` 同意过开发模式的登录（`accounts.json` 的 `dev`，#2779）例外：它的链接指着自己的代码目录（`fleet host dev on`），更新器不动、`install` 行 INFO，`account dev <登录> off` 后照常指回。跟不上的记进 `update.json` 的 `follow`，`install` 行写明最后一次结果，同一版
`FLEET_NODE_UPDATE_RETRY` 后再试（`FLEET_NODE_UPDATE_FOLLOW=0` 关）。登录自己的 `fleet-install-sync.sh` 在托管登录上答
`off · managed · 跟随 <root>/current (<sha>)`（这次是对的：更新器负责），不再自己去取——以前（#2688 / #2714）它按提交
从 GitHub 取对象、每个登录各存一份。`account adopt` 接管那一刻**当场同步**做一次 `fleet-node-update.py follow <login>`
（`FLEET_NODE_ADOPT_FOLLOW=0` 关）；`account release` 先把链接换回一份**独立副本**（拷贝，一个
`fleet-release: <sha> seq=<n>` 提交的 checkout，放手后它的 install-sync 走入口那条路自己活），再放回它自己的服务。
`fleet.versions/<…>`（install-sync 时代的检出、挪开的副本）在登录指向 `current` 后一律退役，
`FLEET_INSTALL_VERSIONS_KEEP_SECS`（7 天，给还在跑旧文件的会话）后删，删空了连 `fleet.versions` 一起删；
#2774 的每登录链接树和旧名 `link-tree` 已删（#4790）。
旧的 fleet-shell.sh 钉在某个版本目录的客户端壳镜像（`~/.cache/claude-fleet/shell/{bin,conf}` → `fleet.versions/<key>/…`）
每拍改走登录链接（`~/.claude/fleet/…`），随安装一起动。
`fleet doctor --installs`（#2692）一张表列本机的运行时、每个登录安装、每份客户端壳，各自是否等于 stable。
非托管机器照旧走 install-sync，一字不差。

个人 pod 也能走这条路（`render.py --runtime-owner sidecar`，默认关）：更新器是 pod 里另一个容器 `pod-update`
（uid 497、不是登录也不是 root），跑镜像里的 `bin/fleet-pod-update.py`，同一条信任规则、同样只前进；登录只读挂运行时。
见 docs/dev/MANAGED-LINUX.md «The runtime moved in place: the updater sidecar»。

### `release.json`（仓库根，随发布包一起签名）

```json
{
  "schema": 1,
  "components": {
    "ccquota":    {"artifact": "ccquota-{os}-{arch}"},
    "claude":     {"version": "2.1.357", "artifact": "claude-{version}-{os}-{arch}"},
    "codex":      {"version": "0.177.4", "artifact": "codex-{version}-{os}-{arch}"},
    "tmux":       {"version": "3.7c",    "artifact": "tmux-{version}-{os}-{arch}", "lock": "conf/vendor-tmux.lock"},
    "supervisor": {"script": "bin/fleet-node-supervisor.py"}
  }
}
```

| 部件 | 版本从哪来 | 装到哪 |
|---|---|---|
| 脚本（运行时） | 发布版提交本身（签名清单的 `sha`） | `<root>/<sha>/`（`<root>` = `/Library/Application Support/claude-fleet`） |
| `ccquota` | 发布包里的 `ccquota-<os>-<arch>`（入口 dist 构建，sha256 在签名清单里） | `<root>/<sha>/bin/ccquota`——节点程序（C5）从 `current` 跑它 |
| Claude Code / Codex / tmux | `version` 钉住；可执行文件本身是发布包的 artifact（`{version}` `{os}` `{arch}` 展开，`{arch}` 是 `arm64` / `amd64`） | root 缓存 `<root>/tools/<名>/<sha256>/<名>`，发布目录里 `tools/bin/<名>` 链过去。部件可带 `helpers`（文件名 → artifact 模板，同样展开、同样算钉住制品）：工具在**启动路径旁**找的辅助程序（codex 的 `codex-code-mode-host`，#3017）装进同一个缓存目录、`tools/bin/<辅助名>` 链过去；旧更新器装的发布版缺它，下一轮补上（`ensure_helpers`） |
| 开号缓存 | 同 `claude.version` | `<root>/cache/claude/<ver>/claude` + `current`（`fleet-bootstrap-cache.sh claude` 从这里装新账号） |
| 账号 | — | 每个托管账号的 `~/.local/bin/{claude,codex}`、`~/.local/share/claude-fleet-vendor/bin/tmux` 链到 `<root>/current/tools/bin/<名>`，工具的辅助程序链在同一目录（工具是发布版的时，那里手放的副本换成链接）；由降权到该账号的进程建，每轮重建（Claude Code 自己更新换掉了链接就换回来），**从不覆盖账号自己的普通文件**——Codex 自带更新器留下的除外（链进 `~/.codex/packages/standalone/` 或 `~/.local/share/codex/versions/` 的链接，或只有一行 `exec <那里>/…/codex "$@"` 的小脚本：`codex_self_update`），换回发布版的链接并记日志，doctor 的 `account` 行写明是哪种；启动器另把该更新器按家目录关掉（`$CODEX_HOME/app-server-daemon/settings.json` 的 `updater.autoUpdateEnabled=false`，只补不改：`fleet-codex-posture.py no-self-update`、`fleet-agent-defaults.py apply`） |
| 管理员的节点 agent | 同 `ccquota` | 不被接管的登录（管理员，#2842）的 `com.ccquota.agent.<login>` 经 credsep 启动器跑 credsep `meta.json` 的 `agent_argv`：更新器每轮把它的 `agent_argv[0]` 指向 `<root>/current/bin/ccquota`（root 的文件，不写登录家目录），发布版一变（切换、回退、首次指回）就 `launchctl kickstart -k system/com.ccquota.agent.<login>`（Linux `systemctl restart`），同一版只一次（`update.json` 的 `admin_agents`）——它是开号的那个管理员节点，跑旧二进制就说不出 `login_join`（#3034）。机器体检 `admin-agent` 行：跑自己的旧二进制或没在当前版重启 → WARN，不作回退依据；`fleet-node-upgrade.sh` 跳过跑发布版 ccquota 的 agent |
| 共享凭据代理 | 发布版提交的 `bin/fleet-cred-proxy.py` / `fleet-credsep-launch.py` | root 代码副本 `<root>/credsep/`：更新器每次切换、回退、验证前和每一轮跑 `<current>/bin/fleet-credsep.py machine refresh`，字节变了代理就重启——launchd 管的（旧 `com.claude-fleet.cred-proxy-shared` 还在）由 refresh bootout / bootstrap，守护管的子进程由守护按 `reload`（`credsep/` 一变）重启，refresh 不另写 plist（#2435）。旧 plist 由守护的清扫在子进程能起时 bootout 进 attic，此后 credsep 的 install / join / leave / purge 要重启代理时只在 `credsep/` 写一个 `.restart` 戳、不再写 plist（#2981） |
| 守护自身 | 发布版提交 | 它就在 `current` 里：切换后最后一步写 `<state>/update-restart.json`，守护停掉子进程退出，launchd 用新版拉起 |

- 可选的 `"client_reload": "hot" | "restart"`（#2737，缺省 `hot`）：版本切换后正在跑的客户端壳怎么换新。`hot` = install-sync
  切换成功后 `fleet-client-update.sh follow` 原地重载（同一对 tmux 服务器、窗口、正在看的会话不动）；`restart` = 这一版载入不了
  正在跑的客户端（tmux.conf 要更新的 tmux、协议变了），不热换，底栏「新版已就绪 · 下次打开生效」，没人连着的客户端在下一次
  `fleet` 时关掉重开。只在需要的那一版写，下一版去掉。
- `os` / `arch` 只是 artifact 名字的展开；校验和永远是**入口签名清单**里的那个，`release.json` 不写校验和。
- 升一个部件 = 改这里的版本 + 把同名 artifact 放进入口的 `CCQUOTA_FLEET_RELEASE_ARTIFACTS`，再移 stable。
  发布包里缺 artifact → 这一版**不换**（`failed`，1 小时后重试），不会只换一半。
  两道拦截（#2631）：`fleet-stable.sh move` 先问入口 `GET /v1/fleet/release/artifacts`，目标 `release.json`
  钉的制品（`fleet-node-update.py pinned-artifacts`，按入口说的平台展开，默认 `darwin-arm64`）缺一个就拒挪
  （`artifacts:`，点名缺哪个；`--force` 记一行）；入口自己也不打包缺钉住制品的发布版（构建报错、不落盘），
  制品放进去后下一次请求就建出完整的一版。
- **ccquota 是入口自己编的那份**（`ccquota-<os>-<arch>` 来自入口镜像的 dist 目录，版本 = 入口 `/version` 的
  `prod-<sha>`），不是从 stable 那个提交编的。所以 `fleet-stable.sh move` 第 8 道门（#2927）：目标在
  `tokenledger/` 下（测试、*.md 除外）有入口那个 sha 没有的提交就拒挪（`ccquota:`，列出缺的提交）——先部署入口，
  再移 stable；`--force` 记一行。否则机器会跑上树的一半、节点程序的旧一半（stable 003e89bb 带着 prod-343c92b：
  #2922 的 hold 上了机、账本没上，开号被重启截断后重跑，撞「登录已存在」）。
- **Claude Code 不用人传**（#2631）：升 `components.claude.version` 即可。入口建包时缺 `claude-<ver>-<os>-<arch>`
  就自己取 Anthropic 发到 npm 的 `@anthropic-ai/claude-code-<os>-<arch>@<ver>`（与 downloads.claude.ai 同一份字节；
  入口所在集群连不上那边的 Google 存储），按 registry 的 `dist.integrity`（sha512）校验，取出 `package/claude`
  放进制品目录，再和别的制品一起签进清单。registry 依次试 `CCQUOTA_FLEET_RELEASE_NPM`（默认 npm → npmmirror）。
  门里这种名字算「入口自取」（`/v1/fleet/release/artifacts?want=` 的 `fetchable`）。Codex / tmux 仍要人放。
  已经建好、却缺钉住制品的发布包（入口当时取不到 / 旧入口建的）不是死的：下一次有机器取它的清单，入口发现
  `release.json` 钉的缺了、而且现在补得上，就补取并重建、重签（每版至多 10 分钟试一次；重建失败照旧发老的），
  所以不必为它再移一次 stable。清单因此不再标 immutable。
- **Claude Code 的钉版每天自己升**（操作者 2026-11-10 拍板，取代 #5607 / #5619 那样的手动升版）：
  `.github/workflows/claude-pin.yml` 每天 01:37 UTC（北京 09:37）跑 `bin/fleet-release-claude-pin.py plan`——
  目标是高于当前钉版、不高于 npm `latest` 的最高 X.Y.Z，且同一主版本（跨主版本要操作者点头：dispatch 输入
  `allow_major` 或仓库变量 `FLEET_CLAUDE_PIN_ALLOW_MAJOR=1`）、发布满 24 小时、三个平台包在 npmjs 与 npmmirror
  都在、入口 `/v1/fleet/release/artifacts?want=` 说三个都有或取得到（入口连不上只记一句，交给列车第 7 道门）。
  有目标就开 / 更新**唯一一个** PR（分支 `claude-pin`，标题「release: pin Claude Code <ver> on managed machines」，
  改这里的 `release.json` 与上面的示例，正文带两版之间的 CHANGELOG），等门（`fleet-pr-verdict.sh --wait`）绿了用
  `fleet-pr-merge.sh` 合并，之后照常由发布列车挪 stable。绝不降版；重跑幂等（PR 已在目标版本就不再推）；钉版已到
  （手动升过）就关掉 PR。门红、合并被拒、够老却不完整 ⇒ PR 留着，入口告警发一条 `pin-stuck`
  （`POST /v1/fleet/release/notice`）。选版规则的自测：`fleet-release-claude-pin-selftest.py`。
- `fleet-stable.sh move` 拒绝一个带 `bin/fleet-node-update.py` 却没有合法 `release.json` 的目标（`release:`，`--force` 记一行）；
  校验只有一处：`fleet-node-update.py check-release`。

### 一轮怎么走

`<state>/update.json` 记阶段，被杀后下一轮照记录做完（BREAK-IT `node-update-half`）：

1. **目标**：`expected.json` 的 `release`（§3 期望状态），否则入口 `/version` 的 `stable`。
2. **不为批次推迟**（#2934）：切换只换 `current/` 和守护，在跑的会话不受影响（各自留在起步时的版本上），所以默认有 EPIC 批次在跑也照常切换——旧驱动记录的跨版本历史仍由 `fleet-epic-floor.sh` 读取（EPIC 命令已退役），`status` 写 `hold    off`。`FLEET_EPIC_HOLD_CAP_SECS=<秒>` 是可选开关：设了之后任何托管账号有「有活」的 EPIC 批次在跑（#2247 的 `fleet_epic_holding`）→ `deferred`，最长这么久——整机一个钟，从第一次 deferred 起算，换批次、换 stable 都不重开，到达目标版本才清（#2843）；超封顶照常切换，更新器以各登录身份在每个在挡批次的 EPIC 上留一条记录型说明。托管登录的 install-sync 不再自己挡第二次。每拍记下第一次看到目标版本的时间（`update.json` 的 `target_seen`），`fleet doctor --installs` 据此写「落后 stable 多久」，超过 30 分钟 WARN。签名：`status` 打出钉住的 key 指纹与当前发布版的签名 key 指纹；取包验签失败是 doctor 的 `key` FAIL（附入口现在的 key：同一把 = 读到两次构建的半对，ccquota 已自动重读一次；不同 = 入口换了钥匙，需重钉）。
3. **取包**：`ccquota release fetch --artifacts`（C7，只问入口、验钉住的公钥 `<state>/release.pub`）→ 装 ccquota 和各工具 → 写 `.release/staged.json`。没有这个标记的目录 = 没装完，删掉重取。取包可续传（#2701）：只取 `release.json` 为本机平台钉住的制品（`--pinned`），每个落 `<root>/.fetch/<sha256>.part`、断了用 Range 接着取，只有 30 秒没有一个字节才算断、没有整包 deadline；取之前把工具缓存和当前 / 上一版的制品按 sha256 硬链进去，同字节的不再下；有进展的失败不退避，下一轮接着取。进度写 `<state>/fetch.progress`（`status` 打最后一行，`fleet node install` 边取边打印）。不认这些参数的旧 ccquota 照旧整包取。
4. **切换**：记下当前（旧版）的机器体检 FAIL 作基线 → `.prev` = 旧版、`current` = 新版（各一次 rename）→ 开号缓存、账号链接、共享凭据代理的代码副本（`machine refresh`）、每个托管登录的两目录 apply（`~/.claude/fleet` 本就指向 `current`，#4669；没指过去的先 `point`）→ 请守护重启。跑着的会话不存、不重开（#4670）：它们下一次 hook 就读 `~/.claude/fleet`，即新版；意外消失的由 `fleet-restore.sh --auto` 兜底。apply 只在必要时进登录：新版 `conf/home-inputs.list` 列出的文件（apply 读来写家目录的 settings · hooks · agents · skills · commands · plugins · 守护模板 · tmux conf 及处理它们的脚本）按内容算一个哈希，和该登录上次补过的（`update.json` 的 `applied`）一样就不进去；变了才以该登录身份 `point` 一次，`update.log` 一行带秒数。只改其余 `bin/` 的一版一行按登录的都没有；没有清单的旧版照旧逐个进（BREAK-IT `switch-no-session-save`）。
5. **验证**（下一轮，新代码，`FLEET_NODE_UPDATE_SETTLE` 30 秒后）：机器体检（`fleet doctor --machine`）比基线多出 FAIL
   （判之前先 `machine refresh` 一次：由不认识 credsep 的旧更新器换上来的版本，副本还是旧的）
   → `current` 切回 `.prev`，缓存、链接、代理副本、每个托管登录的 `~/.claude/fleet` 一起回，这一版记 `skip`（回退的原因只是一条已成过去时的签名失败就当拍重试，否则 `FLEET_NODE_UPDATE_SKIP_RETRY` 6 小时后再试、同一版每回退一次翻倍、最多一周；`0` = stable 再动之前不重试——#2906）。机器体检的 `key` 行只认比最近一次验过章的取包更新的签名失败；入口的 torn read（入口给的钥匙 = 钉住的）只 WARN，不作回退依据，再请守护重启；否则 `committed`。回退同样只切一次，登录按同一个哈希规则跟回。
6. 退下来的版本留 7 天（`FLEET_NODE_UPDATE_KEEP_SECS`），`current` / `.prev` 永不删，还有某个登录的旧链接树（#2774，`# compat-1v`）还站着的也不删；没有发布版再引用的工具缓存一起清。

### 机器体检

`fleet doctor --machine`（= `fleet-node-update.py doctor`）一行一个部件：`runtime` `ccquota` `claude` `codex` `tmux`
（各自 `--version` 必须含 `release.json` 的版本，否则 FAIL）、`daemon`（守护在跑且跑的是 `current` 那一版，否则 FAIL）、
每个子进程、`cache`、`credsep`（机器有共享凭据代理时：副本 ≠ 发布版 FAIL；代理的 `version` ≠ 副本、等 `FLEET_NODE_CREDSEP_WAIT` 15 秒后仍是 FAIL；读不到 WARN）、每个托管账号的链接（WARN）与它的 `~/.claude/fleet`（`install`：`~/.claude/fleet` → `<root>/current` 才 PASS；独立副本——哪怕同一 sha——、旧链接树、落后、读不出 WARN — #2688 / #4669），最后一行 `version … — 各部件 = 发布版声明`。
退出码 = FAIL 数。普通 `fleet doctor` 多一行 `update`（最后一轮的结果；失败 / 回退 / 跳过时 WARN）。

### 新旧并存

- 没有 `update.json` 的机器：体检没有 `update` 行，`--machine` 只说「不是托管机器」。
- 旧守护没有 `update` 任务、不认 `update-restart.json`：新守护第一次由 C1 / C8 装上后才开始自己更新。
- 开号缓存的 git 镜像一半（`claude-fleet.git`）退役（#2775）：新登录第一次装走 `fleet-login-install.sh`——托管机器上 `~/.claude/fleet` 直接链到 `<root>/current`（#4669，不取任何东西），`fleet-login-new.sh` 第 8 步改为 `account adopt`（不再给托管机器上的新登录渲染逐登录的 LaunchDaemon）；没有运行时才找入口的签名 stable，都没有（开发者机器）才 `git clone`。`refresh --from` 照收不用（一版），旧镜像留在盘上没人读；Claude Code 那一半照旧。
- 托管账号自己的 `~/.claude/fleet`（守护替它跑的每个账号任务都是 `__HOME__/.claude/fleet/bin/…`）**是**更新器搬的（#2774；#4669 起是一个直指 `<root>/current` 的链接，随机器一起换、一起退）。第一次换到带 #4669 的版本时，切换由旧更新器做（它还按登录建树），新代码在下一拍把每个登录指向 `current`；在那之前 `install` 行 WARN「an older per-login tree, not a link to <root>/current」。登录自己的 install-sync 在托管登录上答 `off · managed · 跟随 <root>/current`；`<root>/current` 还没有时答 `off · managed — … names none yet`。当场跟上：`sudo python3 <root>/current/bin/fleet-node-update.py follow <login>`。旧会话手上的绝对路径（`fleet.versions/<old>/…`）在 7 天保留期内仍在；`~/.claude/fleet` 的 `realpath` 是 `<root>/<sha>/`（只读、共用），写东西的脚本一律写 `$FLEET_CONF_DIR`，从不经 `$BIN/..`（#4668）。

## 8. 一条命令装成托管机器（C1，#2330）

```
sudo fleet node install --join <码> [--hub <入口>]
curl -fsSL <入口>/install/bin/fleet-node-install.sh | sudo bash -s -- --hub <入口> --join <码>   # 干净的 Mac
```

入口「机器」页点「添加机器」给出第二行，复制到新机器运行——这就是加一台机器要人做的全部（浏览器里点一次 + 这一条）。
`bin/fleet-node-install.sh` 按顺序收敛下面每一步：**先查后做**，已满足就「跳过」，缺的才做；
一步失败就停在那一步，打印原因和重跑命令（加入码不打印），这一步替换过的东西放回、不留半成品。
同一条命令再跑一遍 = 把缺的补上、坏的修好；退出码 0 = 已收敛。

| 步 | 做什么 | 已满足 = |
|---|---|---|
| 检查 | root、macOS、`/usr/bin/python3`（Xcode 命令行工具）、curl | — |
| 加入 | 加入码换**机器自己**的节点令牌（§1；`os_user` 报 `root`）→ `<state>/machine.env`（root 600：`CCQUOTA_HUB_URL`、`CCQUOTA_TOKEN`，其余行保留） | 令牌入口仍认（`/v1/node/self` 200）——不再花码 |
| 发布公钥 | `GET /v1/fleet/release/key` → `<state>/release.pub`，钉一次（`--release-key <文件>` 钉指定的） | 已钉住 |
| 期望状态 | `GET /v1/node/desired` → `<state>/expected.json`（§3 的首份）；`accounts` 为空就不写（写了会让守护暂停每个账号） | 与入口一字不差 |
| ccquota | 入口 `/v1/node/dist/darwin-<arch>`，SHA-256 核对 → `<state>/bin/ccquota`，只用来取第一个发布版 | `current/bin/ccquota` 或它已在 |
| 运行时 | 更新器（§7）跑一轮：`<root>/<sha>` + `current` + 各钉住的工具；目标 = `--target`、`expected.json` 的 `release`、入口 stable；用 curl 管道跑时更新器取自签名发布版本身 | `current` 是装齐的发布版（`staged.json`） |
| 角色用户 | `_fleetcred`（`fleet-credsep.py role`，与凭据隔离同一份代码） | 账号已在 |
| ssh CA | `GET /v1/fleet/ssh-ca.pub` → `/etc/ssh/fleet_user_ca.pub` + `sshd_config.d/100-fleet-user-ca.conf`，与 admin agent 写的一字不差；`sshd -t` 不过或 `sshd -T` 不认就放回原样 | 两个文件已是这样；入口不签证书则跳过 |
| 守护 | `<state>/logins`（700），`fleet-node-supervisor.py install`（从 `current` 跑，§C3） | `install --check`：服务定义一致且 launchd 已载入 |

装完之后机器由守护管：更新器跟发布版走，节点程序等 `logins/<账号>.env`（`account adopt <账号>` 逐个账号写，#2387），
账号用 `sudo <root>/current/bin/fleet-node-supervisor.py account adopt <账号>` 交给守护。
托管机器上 `fleet host on` / `fleet node join` 先提示改用这条命令（一个版本内照旧可用）。
沙箱自测 `bin/fleet-node-install-selftest.sh`；BREAK-IT `node-install-half`。

**一台机器只属于一个入口，机器上的登录全部跟着走。** 托管机器上，登录自己加入一个和整机**不同**的入口一律拒绝：
`fleet-node-join.sh` 的 `machine_hub_guard`（`fleet node join`、`fleet host on` 在扫码前先问它，`curl … | bash`、
开号脚本都过它），退 3、一个请求都不发，指路「整机换：`sudo fleet node install --join <码> --hub <url>`，再
`account adopt <登录>`」。整机的入口地址读 `<state>/hub-url`（0644，只有地址——`machine.env` 是 root 0600，登录读不了）：
安装器「加入」一步写它，守护每轮 `tend_hub_url` 让它跟 `machine.env` 一致（坐席的守护读不了 `machine.env`，由核心的
`hub_url_loop` 保持）；两样都读不到就只提示、不拒。`account release <登录>` 照旧是回退的正路，它的结果行只说「这个登录
仍属这台的入口，换入口要整机换」。演练开关 `FLEET_JOIN_OTHER_HUB=1`（放行时在 stderr 明说）。
来由：2026-12-04 内部 hub 迁移，一台 Mac 的两个登录被拆出去单独接到另一个入口，定时任务、常驻服务、外网入口一起坏
（docs/dev/INTERNAL-HUB-M5.md）。BREAK-IT `login-hub-split`；`fleet-node-selftest.sh` JH。

## 9. 真机演练（C8，#2336）

整机演练脚本随 #4904 去掉。回退这一步仍可手工演：人把 stable 移到 master 上一个只加
`conf/drill-fail` 的提交——带这个标记的发布版 doctor 多一行 FAIL（`fleet-node-update.py` `DRILL_FAIL`）——
等更新器 `rolled-back` 回到上一版；看完 stable **往前**移到删掉标记的下一提交（install-sync 从不往回移）。

演练记录与五个指标的读数：#2336（mac-a，2026-10-08）。
演练里的「升级」用一个只改这份文档的提交；「回退」用一个只加 `conf/drill-fail` 的提交，再用一个删掉它的提交往前走。
演练前先在被演练的机器上 `count` 一次；中途新开的登录不在 `--logins` 里就不会被迁。

## 10. 后台服务登记表（EPIC #2524 C1，#2525）

以某个登录身份在托管机器上常驻的程序（短信通知这类），不再手写 LaunchDaemon / LaunchAgent，而是登记给整机守护：

    fleet service add sms-watch --cred BARK_KEY -- ~/bin/sms-watch.py   # 登记（或替换）
    fleet service cred set BARK_KEY                                     # 值从标准输入读，永不进参数
    fleet service ls / logs sms-watch [-f] / stop / start / restart / rm sms-watch

- **一个条目一个 JSON**：`/var/db/fleet-node/logins/<登录>/services/<名>.json`（root 0600）——
  `{name, login, kind: "service", exec, schedule, retries, env, env_keys, creds, paths, state}`（共同约定 2；
  `schedule` / `retries` 是 `kind: task` 的，见 §11）。条目里只有凭据的**名字**；值在
  `/var/db/fleet-node/logins/<登录>/creds/<名>`（root 0600），守护起进程时注入成同名环境变量。
- **写表是 root 的**：`fleet-service.sh` 经 `sudo -n` 跑 root 运行时里的 `fleet-node-supervisor.py service …`；
  没有免密 sudo 时打印一条给管理员跑的命令（exit 3）。`ls` / `logs` 不用 root。
- **守护代跑**：每个 `state: enabled` 的条目是守护的一个子进程，降权成那个登录（initgroups/setgid/setuid，
  它的 HOME / USER / TMPDIR，和账号半边同一条路），退出即按子进程退避重起（1 秒起翻倍，封顶 60 秒）。
  stdout + stderr 由降权后的进程自己续写 `/var/log/fleet-node/logins/<登录>/<名>.log`（目录归该登录，1 MB 轮转一次）。
  改条目（stop / start / restart 都是改写它）= 重起；删条目 = 停。条目不是 root 所有、或登录名与目录不符，
  守护只报 `INVALID`，不跑。
- **看得到**：`fleet-node-supervisor.py status` 每项一行；`status --json` 顶层 `services[]`
  （状态、pid、重启次数、上次退出码、日志末行 ≤ 200 字节；`state.json` 0644 里的同一份不带日志末行）。
- 一个登录的 `services/` 不是节点程序的租户：节点程序只在 `logins/*.env` 变时重起。
- BREAK-IT 行 `service-killed`；`fleet-node-supervisor-selftest.py` I。
- **跟人走**（C4，#2528）：`fleet service move <名> --to <登录>`（root：`fleet-node-supervisor.py service move
  --login <旧> --name <名> --to <新>`）整项搬到另一个登录——守护先停掉旧的（两份永不同时跑），条目的 `paths[]`
  （`--path`：工作目录、技能目录）从旧家目录搬到新家目录的同一位置并改归属（家目录外的路径是共用的，原地不动、
  输出里说明），日志和凭据跟到新登录下（旧登录没有别的条目再用的凭据一并删掉），exec / env 里指向旧家目录的
  字符串改指新家目录，按原状态（enabled / stopped）登记到新登录，最后才删旧条目。所有检查（新登录已有同名条目、
  目标路径已存在、同名凭据值不同）先于第一处改动；中途失败把已搬的原样放回。
- **空闲 · 按需**（#3647）：一个服务以退出码 75（`SVC_IDLE_RC`）退出 = 「这会儿没事」，不是挂了：守护记
  `idle`、不重起、不算失败，条目改写（`service start`）才再起。`service ensure --login L --name N [--wait K]`
  只认 `SVC_ON_DEMAND` 里的名字（`webchat`）：按登录的家目录登记、停着 / 空闲就起、等它的 socket 答 `/healthz`
  （节点的 `service_control` `ensure`，网页对话打开时用，docs/WEB-CHAT.md）。
- **退役前必须搬完**：`fleet-login-remove.sh <登录>` 在第 1 步之前（dry run 也一样）、`account release <登录>`
  在动手之前查该登录的登记表，还有条目就拒绝、**退 6**，逐项打印 `service move` 命令；`account release --force`
  照样释放（条目仍由守护以该登录身份跑）。BREAK-IT 行 `service-login-moved`；`fleet-node-supervisor-selftest.py` J。
- **删号先让守护放手**（#2924）：`fleet-login-remove.sh` 第 1c 步（服务下线、杀进程之前）跑
  `account forget <登录>`——条目从 `accounts.json` 删掉、`logins/<登录>.env` 删掉、等守护停掉它的任务和子进程，
  attic 里的旧服务**不装回**（只取消保留，7 天后清掉）；不然守护会把杀掉的任务再拉起，删号三轮后退 1。
  `account release` 遇到机器上已没有的登录也只做这一件，不装回任何 plist。BREAK-IT 行 `login-remove-managed`、
  `account-release-gone-login`。
- **命令行、体检、入口都看得到**（C2，#2526）：机器链路（`ccquota agent --machine`）每拍读守护的 `state.json`，
  心跳带 `services[]`（`name, kind, login, state, started_at, last_run, next_run, last_log_line`，日志末行只读该登录
  自己的、非链接的文件，≤ 200 字节）；入口把它挂在 `/v1/nodes` 的机器行上（`services` / `services_at`），**按
  (机器, 登录) 裁给本人**；`state` 为 `down · failed · invalid · no_login` 的记 `service_failed` 告警（主题
  `<机器>/<登录>/<名>`；连着失败满 10 分钟才起，恢复或删掉后连着好满 10 分钟才清——一会儿坏一会儿好的不再一次重起一起一落，CVC4），`/v1/fleet/summary` 带 `alerts`。登录自己的心跳带的 `services` 入口不收。
  客户端的刷新循环把它存成 `global/hub_services`，读它的只有一个 `bin/fleet-services.py`：
  `fleet ls --services [--json]`（机器 · 登录 · 名称 · 类型 · 状态 · 上次 · 下次 · 最近日志，失败的标红）、
  体检 `services` 行（失败 FAIL，全在跑 PASS，无登记 INFO）、告警栏一条 ✖ `service · failed`（`FLEET_ALERTS_SERVICES=0` 关）。
  入口没提到的本机，直接读本机守护的 `state.json`（只列自己的登录）。BREAK-IT 行 `service-failed-unseen`；
  `fleet-services-selftest.sh`。

## 11. 定时 agent 任务（EPIC #2524 C5，#2529）

「每天几点、以谁的身份、开一个会话跑哪条提示」是同一张登记表的第二种条目（`kind: "task"`），不再各写一个 run.sh：

    fleet task add daily-report --at 07:00 --tz Asia/Shanghai --prompt '/daily-report' \
        --window 'daily-{date}' --done-file '~/daily-report/out/{date}.md' [--retries 2] [--bark BARK_KEY]
    fleet task ls                       # 状态 · 计划 · 上次 · 下次
    fleet task run daily-report --now   # 现在跑一次（不占计划）
    fleet task logs daily-report [-f] / stop / start / rm daily-report

- **条目**：`/var/db/fleet-node/logins/<登录>/services/<名>.json`（root 0600），没有 `exec`，多了
  `prompt` · `schedule`（`{at: "HH:MM", tz}` 或 `{cron: "分 时 日 月 周", tz}`；无 tz = 本机时区）·
  `retries`（默认 2 次重试）· `retry_delay`（300 秒）· `window`（会话名，`{date}` = 这一档的日子；默认 `<名>-{date}`）·
  `done_when.file`（可选）· `timeout`（3600 秒）· `idle`（600 秒）· `fleet`（默认该登录唯一的 fleet）· `notify.bark`（可选，凭据名）。
- **到点**：守护每轮算出最近一档（`at` / `cron` 按时区）；比条目登记得晚、比上一档新、且没晚过 6 小时
  （`FLEET_NODE_TASK_CATCHUP`，重启后补跑）就开跑。一次尝试 = 降权成该登录跑 `bin/fleet-task-run.sh`：
  该登录的 `~/.claude/fleet/bin/dash-raw-session.sh --no-repo --origin hub --print --name <窗口> --prompt <提示> <fleet>`；
  同名窗口已开（守护重启丢了这次）就认领它，不开第二个。有 `done_when.file` 时等会话结束且文件在：
  会话不在干活超过 `idle`、或窗口没了而文件不在 = 失败（13）；超过 `timeout` = 失败（12）；会话没开出来 = 失败（11）。
- **失败**：隔 `retry_delay` 重试（窗口名加 `-<次数>`），重试用完 → `failed`、写
  `logins/<登录>/alerts/<名>.json`（入口告警读它，C2）、条目带 `--bark` 时再推一条 Bark（密钥从凭据库注入，经 stdin 交给 curl）；
  下一次成功删掉告警。每次尝试记在 `logins/<登录>/runs/<名>.json`（留最近 60 次），输出在 `/var/log/fleet-node/logins/<登录>/<名>.log`。
- **看得到**：`status` 每个任务一行 `task <登录>/<名> <状态> · <计划> · last … · next …`；`status --json` 的 `services[]`
  对任务带 `status`（scheduled · running · retrying · ok · failed · stopped）、`last_run` · `next_run` · `last_result` ·
  `last_error` · `attempt` · `alert`。`state.json` 的 `agent_tasks` 是守护自己的记账。非 root 的 `ls` 读 `state.json` 里守护写好的那份。
- BREAK-IT 行 `task-fail-silent`；`fleet-node-supervisor-selftest.py` K。

## 12. 起停、现在跑一次、改计划 —— 从任何一台（EPIC #2524 C3，#2527）

客户端、入口页和机器上的命令行做的是同一件事；客户端那条不用 root、不用登上那台机器：

    fleet task run daily-report --now                         # 现在跑一次
    fleet task schedule daily-report --at 07:30 [--tz Asia/Shanghai]   # 改计划（或 --cron '0 7 * * 1-5'）
    fleet task stop|start|restart daily-report
    fleet service stop|start|restart sms-watch                # 同名在两台/两个登录上时加 --machine / --login

- **一条路**：`bin/fleet` 把这几个动词交给 `fleet-session-cli.py`：它从 `fleet-services.py` 的那张表找出条目在哪台
  机器、哪个登录，经 `fleet-hub-write.sh`（证书签名或 viewer 令牌两条门都行）发入口写操作
  `service_control {machine, login, name, action: start|stop|restart|run_now|set_schedule, at?, cron?, tz?}`；
  入口页「我的机器」里点一行，抽屉底部的按钮（停 · 起 · 重启 · 现在跑一次 · 改计划）发的是同一个。没有入口、
  请求根本没发出去时，在那台机器上自己跑就退回本机的 `fleet-<service|task>.sh`（sudo）。
- **入口裁权**：作用域 `service:control`（个人默认就有）；调用者看不到 (机器, 登录) → **403**；那台机器链路最近一拍
  的登记表里没有这一项 → 404；对常驻服务 `run_now` / `set_schedule` → 400。走的是那个登录自己的通道（不是哪个
  fleet），记一条操作日志、审计一行（`service:<机器>/<登录>/<名> <动作>`）。
- **节点执行**：机器的 `ccquota agent --machine` 不把它交给登录的 `fleet-control.py`（登记表是 root 的），而是自己以
  root 跑 root 运行时里、和 ccquota 同目录的 `fleet-node-supervisor.py`（root 所有、组和其他人不可写，否则拒绝），
  argv 固定为 `service <stop|start|restart|run|schedule> --login <这条通道自己的登录> --name <名>`——入口说的登录
  和通道不一致就 `WRONG_LOGIN`。答复即终态（succeeded / failed + 守护的原因），不用再对账。不是机器链路的普通
  agent 答 `UNAVAILABLE`。
- **改计划**：`service schedule` 只动 `schedule`（不给 tz 就留原来的），并记 `rescheduled`：改之前已经过去的那一档
  不补跑；下一档按新计划。`fleet task restart` 是 `start` 的同义（重新启用）。
- BREAK-IT 行 `task-rerun-root-only`；Go `TestServiceControl`（入口）、`TestServiceControlWrite`（节点）；
  `fleet-node-supervisor-selftest.py` K（`schedule`）；`fleet-session-cli-selftest.sh` K；`web/test/services.test.mjs`。

## 13. 登录级服务：把手写的启动项收编进登记表（EPIC #2524 C6，#2530）

以某个登录身份跑的后台程序一律登记给整机守护（§10–§12），不再手写 plist。已经手写的，按这一节收编。

**先找出来**：整机守护的清扫（每小时一次，`sudo fleet-node-supervisor.py sweep` 立即）把这类 plist 点名——
`/Library/LaunchDaemons` 里 `UserName` 是某个人的登录（不是 root、不是 `_` 开头的系统账号），以及各登录
`~/Library/LaunchAgents` 里程序在该登录家目录、又不在 `~/Library` 下的（应用自带的 agent 不算）。
它们记在 `state.json` 的 `sweep.handwritten`，`status` 每个一行 `handwritten <label> runs as <登录> …`，
体检 `services` 行对本登录的 WARN「N 个手写启动项」。只报不动：撤哪个、什么时候撤是人的事。
BREAK-IT 行 `service-handwritten`。只点名接管过的登录（`logins/<登录>.env`，#2702，见 §14）。

**收编顺序**（「先让新的跑通一次，再撤旧的」，漏一天比多一份更糟）：

1. 程序和它的状态放进目标登录的家目录（旧登录要退役的，先搬过来）；
2. 凭据进凭据库：`fleet service cred set <名>`（值从标准输入读），条目只写名字；
3. 登记：常驻的 `fleet service add`，定时的 `fleet task add`，工作目录和技能目录用 `--path` 记上
   （`fleet service move` 迁账号时靠它搬）；
4. 新的跑通一次：常驻的看 `fleet service ls` 在跑、日志有输出；定时的 `fleet task run <名> --now`，看它出了产物；
5. 撤旧的：`sudo launchctl bootout system/<label>`（LaunchAgent 是 `gui/<uid>/<label>`），plist 挪进
   `/var/db/fleet-node/attic/<时间>-handwritten/`，不删；清扫下一轮不再点名，体检转绿；
6. 旧的启动脚本留一版作手动补跑的后路（发起人拍板 4），下一批删。

**mac-d 的两项（2026-10-09）**：

    # 短信通知：dave → carol，常驻；Bark 推送密钥进凭据库
    fleet service cred set BARK_KEY                    # 值从标准输入读
    fleet service add sms-watch --cred BARK_KEY --path <它的状态目录> -- ~/bin/sms-watch
    # 每日推送：run.sh 的「07:00 后开会话、做完看 runs/<日>.done.json、试两次」由定时任务接手
    fleet task add daily-report --at 07:00 --tz Asia/Shanghai --retries 2 \
        --prompt '/daily-brief {date}' --window 'daily-{date}' \
        --done-file '~/daily-report/runs/{date}.done.json' \
        --path ~/daily-report --path ~/.claude/skills/daily-brief
    fleet task run daily-report --now                  # 跑通一次再撤旧的
    sudo launchctl bootout system/com.dave.sms-watch
    sudo launchctl bootout system/com.carol.daily-report

验收：`ls /Library/LaunchDaemons | grep -c -E 'sms-watch|daily-report'` 为 0；`fleet ls --services` 两行都在跑；
次日 07:00 的 `daily-<日期>` 会话由守护开出；手机收到一条测试短信推送。`~/daily-report/run.sh --now`
仍可手动补跑一版。

## 14. 托管机器不是谁的常驻客户端（#2702 · #2720 · #2904）

人在自己的设备上跑 `fleet`（客户端壳）；托管机器只跑会话和后台服务。所以在托管机器上
（有 `/var/db/fleet-node/machine.env`）：

- **SSH 登录不自动开客户端**；但人**显式**敲 `fleet`（或 `fleet <机器>`）时，进入「节点上的客户端」（#2720）：
  先一行「客户端在 <机器> 上运行；平时请在自己设备上用 fleet」，然后照常起客户端——给手边只有手机 Termius、
  别人的电脑、只能 SSH 的场合用。它和设备上的客户端是**同一份代码**：从机器运行时 `current/bin` 跑（不往
  `~/.cache/claude-fleet/shell` 复制镜像、不装壳的 LaunchAgent、不自己检查更新、不写 iTerm2 配置），版本随机器
  运行时走；缓存是 `$TMPDIR/fleet-node-client-<uid>` 临时目录。进程只在这次 SSH 期间存在：`fleet quit`、分离
  （prefix d）、断开 SSH（SIGHUP）都把它全部退掉，连临时缓存一起删；SSH 无声断掉时 keeper 发现
  `FLEET_NODE_HOSTED_IDLE`（30 秒）没有终端挂着就自己退。身份是这个登录的证书 / `fleet login`；`where` 报告
  `via=node-hosted`、能力只有「给链接」，`show` / `open` 在底行打印路径 / 链接。会话列表与设备上一致：本机会话
  是本机行，别机行走入口缓存；没有入口地址就说「先 fleet login」，没有 #1712「读本机」的特例。
  `fleet claude|codex`（`--here` 除外）答一行、退出码 3（单会话视图跟着设备上的客户端走）。会话里的测试身份
  （`FLEET_CLIENT_IDENTITY=test`）和 `FLEET_NODE_CLIENT=1`（#2702 之前留下的常驻客户端）照旧走设备客户端的路；
  还留着 `~/.cache/claude-fleet/shell`（或旧常驻壳的 `-L fleet-shell` 还在跑）时再提示怎么清掉。
  它的 tmux 服务器是自己的 `-L fleet-node-client[-stage]`（`FLEET_NODE_HOSTED_SESSION`，#2904），从不复用旧常驻壳的
  `fleet-shell`——同名复用时看到的是旧壳的旧画面。托管机器已是受信任节点：`fleet login` / `fleet login status`
  末尾的「登录即登记」（`fleet node ensure`）在这里什么也不做，不再向入口要节点通行证（入口对它答 409）。
  首连某台机器时 ssh 的主机密钥确认（`continue connecting (yes/no)?`）出现在右侧，敲 `yes` 继续——#2757 的贴图
  过滤器曾把它吞掉，首连永远停在「正在连接」（#2904，设备上的客户端同样受影响）。
- **SSH 登录是一个普通 shell**：`shell/fleet-login.zsh` 在这里不出横幅、不开客户端；`fleet-login-new.sh` 开号时
  `~/.zshrc` 只写 `~/.local/bin` 的 PATH 行（没有首登块、没有 cw.zsh），fleet 由它当场以新登录的身份拉起（8b）。
- **一次性清理**：`sudo fleet-node-shell-retire.sh --login <登录> [--dry-run]`——先 `fleet quit`（把入口租约还回去），
  再停掉还从 `~/.cache/claude-fleet/shell` 跑的进程（TERM，3 秒后 KILL），删掉这个目录，把 `~/.zshrc` 里的首登块和
  source `fleet-login.zsh` / `cw.zsh` 的行拿掉（旧文件留作 `~/.zshrc.pre-shell-retire`）；每步先看、没事可做就 `skip`，
  文件操作都以那个登录的身份做。会话、`~/.claude/fleet`、它的服务都不碰。
- **清扫自己清**（#2981）：托管机器（有 `expected.json`）上，整机守护的清扫对「家目录里还有壳 / `~/.zshrc` 还有钩子」
  的托管登录直接跑上面那条命令（加 `--if-idle`：客户端还在跑就什么都不动、退出 3，下一轮再来）；清不掉的才记进
  `sweep.clientshell`，`status` 每个一行 `clientshell <登录> …`（带命令和这一轮的结果）；`fleet doctor --machine`
  一行 `shell`：都没有 PASS，有就 WARN（不算 FAIL，不触发整机回退）。root 当场看每个家目录，别的登录读上一轮清扫的记录。
  节点上的客户端（#2720）只在 `$TMPDIR` 里、只在一次 SSH 期间存在，不在点名之列。
- **只看托管清单**：清扫的手写启动项、`clientshell` 和 doctor 的 `shell` 行只看整机守护接管过的登录
  （`/var/db/fleet-node/logins/<登录>.env` 里登记的）。管理员（例：dave）、不用 fleet 的本地用户一律不扫、不点名、
  不判断——机器上有其他管理员或非托管账号是正常状态。`shell` 行写明「托管登录 N 个，其余账号不在清单内不扫」。
- **fleet 自己的启动项例外**（#2981）：托管机器上，清扫把「期望集合」之外的 fleet 启动项（`com.claude-fleet.*` /
  `com.ccquota.*`）先 bootout 再挪进 attic（7 天，`attic restore <id>` 放回）——整机守护不跑的机器级单元、
  托管登录残留的、已不存在的登录的，以及子进程的旧 LaunchDaemon（守护能自己起它时：
  `cred-proxy-shared`）。期望集合 = 守护自己、`expected.json` 的 `labels`、root 的 `/var/db/fleet-node/keep-labels`
  （一行一个，本机想留的）、每个现存登录自己的凭据代理 `com.claude-fleet.credsep.<登录>`（`machine join` 是它的路），
  以及**管理员登录**的每个单元（管理员永不被接管，#2842；它的 `com.ccquota.agent.<管理员>` 就是这台机器的 admin node，
  入口靠它开新人的登录——#2997：清扫曾把它收进 attic，两台机器都没了 admin node，新人一个号也开不出来）。
  **只点名不动**的：没被接管的非管理员登录的（`account adopt` 是它的路）、卸不下来的、子进程还起不来的旧 daemon；
  `FLEET_NODE_SWEEP_HOLD` 点名的程序在跑时这一轮一个都不动（`held:`）。`status` 每个留下的一行 `extra <label> left in place — <为什么>`，
  末行 `removed N · extra M (left in place)`。

## 15. 破坏能力 = 登录的能力，不是提示词（#2842）

一个会话能毁掉什么，由它跑在哪个登录下决定，不由它的提示词决定。

- **接管的登录是租户**：守护 `account adopt` 的登录没有 admin、没有 sudo——物理上建不了账号、删不了账号、
  改不了 root 的守护进程。worker 就跑在这样的登录下，所以「worker 不许建临时账号」不需要写成一句提示词，
  也不该写：一句提示词拦不住一个不听话（或被注入）的会话，却会让有能力的会话也不敢动手（#2139 的演练被连推 5 轮给人）。
- **管理员的能力是管理员的**：dave 这类有 sudo 的登录可以做，任何以它身份跑的会话也可以做——包括编排经
  `mac-a-admin` / `mac-b-admin` 的管理员 SSH。限制的对象是普通租户，不是角色。
- **要 root 的脚本只看能力**：`fleet-login-smoke.sh` 的预检只问 `sudo -n`，
  不通就拒并说「需要管理员登录（有 sudo）」，从不问「调用的是不是 worker」。新写的同类脚本照此办。
- **能力面是检查出来的**：`account adopt` 先查这个登录——admin 组、`sudo -l -U` 的规则、sudoers 里的名字——
  有一条就退 5、什么也不挪（管理员登录不交给守护）；守护每 `FLEET_NODE_TENANT_EVERY`（300 s）以 root 重读每个接管的
  登录写进 `state.json`；`fleet doctor` 的 **`tenants`** 行（`fleet-node-supervisor.py tenants --check`：组当场读，
  sudo 读守护的那份）任何一条成立就 **FAIL**，写明是谁、哪条。BREAK-IT `tenant-admin-adopted`；登录自己往外看的一半是
  `fleet-tenant-scan.sh` 的 `sudo` 项（`tenant-sudo`）。
- **派活跟着能力走**：worker 被「需要管理员登录」拒了的活，编排经管理员 SSH 自己跑（规则 20），管家不把它当「只能人做」（规则 21）。
- **不做的**：不改 sudoers，不给任何接管的登录任何 sudo。一个管理员登录已经被接管了（`tenants` FAIL 指着它）：
  `sudo fleet-node-supervisor.py account release <登录>` 把它的服务放回去，它照旧以自己的 LaunchAgents 跑。

## 16. 入口端口：只认入口登记的钥匙（EPIC #3067 C3，#3070）

每人一个地址（`<名字>.cf.example.com`），指向他的家机器上**第二个 sshd**——fleet 里唯一一个有意监听公网的服务。
机器原有的远程登录（22 端口、tailnet 上的）一字不动、不上公网。

- **开关**：`FLEET_ENTRY=1`（端口 `FLEET_ENTRY_PORT`，默认 22022），写在 `<state>/machine.env`——launchd 不给守护环境变量，
  所以 `FLEET_ENTRY=1 sudo fleet node install` 的「入口」一步把它写进去（`FLEET_ENTRY=0` 去掉），再跑一遍 `entry ensure`。
  没开 ⇒ 不建任何东西、不监听，`status` 逐字节如前。
- **按机器的端口**（T743）：`FLEET_ENTRY_MACHINE_PORT=<n>`（同样写进 machine.env，`fleet node install` 带上即写，`=0` 去掉）
  让入口 sshd 再听一个**这台机器自己的**端口——路由器把按机器的公网端口转到它（比如一台 22122、另一台 22123，与公网同号），
  而 22022 是跟着家走的方便入口。这样一个地址永远对应一台机器（有的家用网关不许两个公网端口映射到同一设备的同一内部端口）。
  没设 ⇒ 只有一行 `Port`，与以前一字不差。
- **进程**：守护的子进程 `sshd -D -e -f <state>/entry/sshd_config`，自己的主机钥匙（`<state>/entry/ssh_host_ed25519_key`，
  和系统 sshd 的不同），配置一变发 SIGHUP（sshd 原 pid 重读，已有连接不断）。配置先过 `sshd -t`，再看 `sshd -T` 里
  密码 / 键盘交互 / root 都是 no、`PerSourcePenalties` 在（OpenSSH 9.8+）——不过就留原样；没有每来源惩罚的老 sshd 根本不起，
  体检说缺什么。日志在守护的子进程日志 `<log>/entry.log`（`LogLevel VERBOSE`：每次进门的登录、来源、钥匙指纹）。
- **钥匙文件**：每个登录一份 `<state>/entry/keys/<login>`（root 0644，目录 root 0755），每行一把普通钥匙
  `<type> <b64> fleet:<fp>`（不加 `restrict` / `command=`，手机与电脑同权）。入口 sshd 只读它
  （`AuthorizedKeysFile …/keys/%u`），不读 `~/.ssh/authorized_keys`、不信用户 CA、不跑 `AuthorizedKeysCommand`。
  只由这里写：入口推 `entry_keys {version}`（`CapEntryKeys`，整机链路），整机节点程序跑
  `fleet-node-supervisor.py entry pull --version N`——用机器 token `GET /v1/node/entry-keys`，形状
  `{version, logins:{<login>:{person, keys:[{fp,type,b64,name}]}}}`；version 只进不退。最后一份好名单存在
  `<state>/entry/list.json`（root 0600），守护每 `FLEET_ENTRY_EVERY`（60 秒）比对一次，有人改过就放回。
  入口不在时最后一份一直有效。
- **谁能进**：`AllowUsers` = 名单里**守护接管了、没有管理员能力**（与 §15 同一个判断）的登录；管理员登录、root
  名单点名也不写。一个人都没有 ⇒ 删配置、入口 sshd 停。macOS「仅这些用户可远程登录」开着时，把这些登录加进
  `com.apple.access_ssh`（只加、记在 `state.json` 的 `access_ssh`，离开入口时只撤自己加的）。
- **撤钥匙**：重写后被撤的钥匙下一次就被拒；它正连着的入口连接被断开——Linux 按 `ExposeAuthInfo` 的
  `$SSH_USER_AUTH`，macOS（看不到别的进程的环境）按入口日志里该指纹的来源端口对上连接（`lsof`）。tmux 会话不受影响。
- **体检**：`fleet doctor` 的 `entry` 行（`entry status --check`）：入口 vN · 本机 vM · 拉到 …；落后一小时、配置被拒、
  名单有人却没在监听 ⇒ WARN。`fleet-node-supervisor.py status` 多一行 `entry`。
- **进门去哪**（#3071，C5）：`ForceCommand /bin/bash <runtime>/bin/fleet-entry.sh`（运行时带它之后才写；之前是普通登录），
  只分发、以那人的登录运行：无命令有终端 ⇒ `fleet-remote-view.sh attach --thin --resume`（视图 id = 钥匙名 + 指纹 6 位，
  同一把钥匙回到上次的会话——那一份记在 `$FLEET_CONF_DIR/entry/<view>.cur`；没有就是编排会话；设备名按
  `ExposeAuthInfo` 的指纹从 `state.json` 的 `names` 查，名单里钥匙带 `name`）；有命令 ⇒ `exec "$SHELL" -c`，与 22 端口一样
  （`Subsystem sftp` 是本机真的 sftp-server，ForceCommand 下 internal-sftp 跑不了）；无命令无终端 ⇒ 登录 shell。
  不设 `DisableForwarding`，但转发只到本机（#3075，C9）：`AllowTcpForwarding local` + `PermitOpen localhost:* 127.0.0.1:* [::1]:*`
  （`fleet open` 的 `-L`、瘦客户端照常），`-R`、unix socket、agent、X11、隧道都关。
- **电脑也走它**（#3075，C9）：`fleet login` 登记的设备钥匙（`~/.ssh/fleet-cert` 那把）在入口开着时同时登记成这个人的
  一把普通钥匙（钥匙页上「<设备名> · fleet」；开入口前登记的设备在下一次续期时补上；人在钥匙页撤掉的，续期不补、
  重新扫码才回来），设备被吊销时一起撤。节点路线 `entry=<host>:<port>`（`CCQUOTA_FLEET_NODE_ROUTES`，公网端口在路由器上）
  就是 `fleet connect` 的 `entry` 路线（没写 `entry=` 的机器，用 C6 的 reachable(machine)——入口真敲开过的地址 + 端口，
  `entry`、`entry-2` …；没敲开过就没有）：排在 Tailscale 和旧的 `public`（系统 sshd）前、中转前，ssh 只出示设备钥匙
  （`IdentitiesOnly`，不出示证书）；主机钥匙是入口自己的那把，随心跳的 host keys 下发（`fleet route <机器> entry` 钉住）。
- **审计**（共同约定 11）：每次进门登录处一行 `$FLEET_CONF_DIR/logs/entry.ndjson`（去了哪：view · exec · sftp · shell）；
  守护每拍读入口 sshd 的 `entry.log`（接受 · 钥匙被拒 · 没这个登录 · 不在入口上），一行一条写 `<log>/entry.ndjson`
  （时间 · 人 · 登录 · 指纹 · 机器 · 来源 IP · 结果，不含钥匙正文），并排进 `<state>/entry/audit-pending.ndjson`
  送 `POST /v1/node/entry-audit`（每条自己的 id，重发无害；入口不在就攒着，最多 5000 条）。
- **Linux 托管节点**同一份规则：容器的环境里给 `FLEET_ENTRY=1`，守护照样起它（`fleet-node-linux.py` 已建 `/run/sshd`）。
- BREAK-IT：`entry-password` · `entry-other-login` · `entry-revoked-key` · `entry-self-added-key` · `entry-admin-login` ·
  `entry-keys-tampered` · `entry-hub-down` · `entry-no-command-lands` · `entry-forward-out`（`bin/fleet-break-it-entry-selftest.sh`，真 sshd、
  沙箱端口、沙箱状态目录）。

### 外面能不能连上它（EPIC #3067 C6，#3072）

- **每 5 分钟报一次**：整机节点程序（`ccquota agent --machine`）在心跳之外、自己的 goroutine 里跑
  `fleet-node-supervisor.py entry reach`——一次报不上、路由器不回答，都不耽误一拍心跳。它读入口有没有在听、入口端口的
  主机公钥、本机的全局 IPv6（不报隧道 / 网桥上的、临时的、废弃的）和私网 IPv4（只用来写「转发到哪个内网地址」——默认路由那块网卡的排第一，有线 en0 与 Wi-Fi en1 都在时写的是 en0 的），
  `FLEET_ENTRY_PORTMAP=auto`（默认，machine.env 或环境）时先用 NAT-PMP、不行再用 UPnP 请路由器把入口端口转出去
  （租期 2 小时，每次报时续上；UPnP 只取应答路由器自己私网地址上的描述）；`off` 不碰路由器。没人以这台为家（没在听）就不请路由器。
- **路由器给入口的公网端口**：机器有运维写的 `CCQUOTA_FLEET_NODE_ROUTES` `entry=host:port`（环境、machine.env，或接管登录的
  `<state>/logins/<login>.env`——节点程序读的那份）时，报告带上 `entry_host` / `entry_port`，入口在**那个端口**上敲来源地址和
  这个 host 解析出的公网地址（mac-c `entry=ssh.minihaowan.com:22122`，mac-d `:22123`，路由器转到各自的 :22022）；体检写
  「在路由器上把公网 TCP <那个端口> 转发到 <有线网卡地址>:22022」。`public=` 是系统 sshd 的，这里不读；没有 `entry=` 就是 22022。
- **入口从外面敲门**：机器 token `POST /v1/node/entry-reach`。公网 IPv4 不由机器说——是入口看到这次报告从哪来
  （入口前面的 ingress 写进 `X-Forwarded-For` 的那个）；路由器给了映射就用映射的外侧端口。入口对每个地址拨 TCP、
  读到 `SSH-` 横幅、完成密钥交换看到的主机钥匙**就是**入口端口那把才算可达（不登录、不试钥匙，入口 sshd 不记失败）；
  只拨公网单播地址（私网、回环、链路本地、100.64/10、文档段一律不拨——报告不能让入口去扫它自己的网络）；同一台一分钟内只敲一次。
  结果记 `fleet_entry_reach`（地址 · 族 · 端口 · 可达 · 上次成功 · 原因 `timeout` / `refused` / `hostkey` / `not_ssh` / `unreachable`）。
- **`reachable(machine)`**（hub 的 `EntryReachable`）：可达且 15 分钟内查过的地址，IPv4 在前——C7 的地址记录、C9 的选路只读它；
  地址只解析、没人应门或应门的是别的机器，一律不在里面。
- **疑似运营商级 NAT**：路由器外侧地址在 100.64/10 或私网、或与入口看到的出口地址不一致、或经 ingress 看到的来源就在 100.64/10
  ⇒ 回答里 `no_public: cgnat`，体检直说「这台没有公网地址」。
- **体检**：`public` 行（`entry reach --check`，读 `<state>/entry/reach.json`，0644，只有地址与原因）：
  PASS「外面连得上：<地址:端口>（IPv4 / IPv6）」；WARN「外面连不上：<地址> 超时 / 被拒 / 钥匙不符 · 在路由器上把 TCP 22022
  转发到 <内网地址>:22022」，运营商级 NAT 说「这台没有公网地址」，路由器没肯自动开写原因，超过 20 分钟没新结果写「结果过期」。
  入口没开、或没人以这台为家 ⇒ 无此行。现在就查：`sudo fleet-node-supervisor.py entry reach`。
- BREAK-IT：`entry-public-unreachable`（入口那半由 Go 测试对演练里真的入口 sshd 拨号）。

### 你的地址指向你的家（EPIC #3067 C7，#3073）

- **只有入口写记录**：`tokenledger/hub/dns`（provider 接口 List · Upsert · Delete、DNSPod 实现、测试用假实现）。
  记录建在 DNSPod 上已有的 example.com 里（`<名字>.cf`，A / AAAA，TTL 600），不委托、不另开 zone。
  DNSPod 用旧版 token API（`https://dnsapi.cn/`：`Record.List` / `Record.Create` + `Record.Remark` / `Record.Modify` /
  `Record.Remove`）；建时在备注里打 `fleet`，List 只认带它、且在 `cf` 下的——别的记录一条不碰；打不上备注的新记录当场删掉。
- **一个循环**：入口上 `RunEntryDNS`（`hub/leader` 选主 `entry-dns`，只一个副本写）每分钟：每个在用的地址名
  （改名后的旧名留 7 天）的目标 = 它的人的家机器的 `reachable(machine)`（上一节）；与记录现状比对，只写差异
  （每拍至多 40 次写），每写一条记一行入口审计（kind `dns`，「A carol.cf 旧 → 新」）。家从外面连不上（或 15 分钟没新结果）
  ⇒ 一条不改，记录留着最后的地址，钥匙页写「从外面连不上」；手动换家 ⇒ 下一拍改指新家；有人在控制台手改 ⇒ 下一拍改回，
  审计写「有人手改」。DNSPod 报错只记日志（不带凭据），不删记录，下一拍再试。
- **有家就有名**（#3337，人拍板）：人有了家而还没起地址名时，入口替他领下建议名（GitHub 登录名，`entrySuggestedName`；
  被别人占着就换下一个候选，都不行就不领、钥匙页照旧问）——自动设家、手动换家时和家一起领（同一次推送），以前就有家没名的人
  由上面的循环下一拍补上；审计 `name_set`、操作者 `hub`。人之后照样在钥匙页改。运维仍不能替人起任意名（`PUT name` 403）。
- **没领的名字不指向任何地方**（#3337）：example.com 自己有通配 `*.example.com` → 入口（TTL 3600），没人领的
  `<名字>.cf` 原先落进它、手机连到入口报 EOF。循环再维护一条自己的 `*.cf`：只有一条 TXT（`EntryDNSUnclaimed`，说这个名字没人领），
  没有 A / AAAA——`cf` 下没领的名字查地址得 NODATA；被手删下一拍补回。领了的名字自己的记录照常胜过它。TTL 都是 600（DNSPod 免费版下限）。
- **端口不进 DNS**（改约定 3）：两台家机器在同一个路由器后面时地址相同、端口不同（路由器转发到入口的外侧端口，即机器节点路线里的
  `entry=<host>:<port>`——mac-c 22122、mac-d 22123，没有就是 22022；C6 敲门用的就是它，`public=` 是系统 sshd 的，不读）。钥匙页给 Termius 的「端口」= 家机器的这个端口（`entryPublicPort`：可达的那一行，IPv4 在前），不是常数 22022；
  换家确认时端口变了就写「端口改成 N」。IPv6 在别的端口上应门（不经路由器转发）就不写 AAAA——一个名字只给 Termius 一个端口。
- **凭据**：入口环境 `CCQUOTA_DNS_DP_ID` / `CCQUOTA_DNS_DP_KEY`（`deploy/k8s/overlays/prod/deployment-env.yaml` 从 `new-deploy/acme-dnspod`
  的 `DP_Id` / `DP_Key` 只读引用，`optional: true`）+ `CCQUOTA_DNS_DOMAIN=example.com`、`CCQUOTA_DNS_SUBDOMAIN=cf`。
  缺一样 ⇒ 循环不起、0 次调用。⚠️ 这把 token 与 ACME DNS-01 共用、管整个 DNSPod 账号（不只这一个域名）：轮换它要同时顾到 ACME。
- **吊销名单**（#3560，EPIC #3500 C18）：守护里一个线程跟着入口的 `GET /v1/node/revocations?since=<v>&wait=25`
  （机器令牌；入口有变化立刻回），把名单存成 `<state>/entry/revocations.json`，把其中连接证书的序号
  （`ssh:<serial>`）按名单带的 `ssh_ca` 写成 OpenSSH KRL `<state>/entry/revoked.krl`（`ssh-keygen -k`，一次改名）。
  KRL 在了，入口 sshd 的配置才多一行 `RevokedKeys`——sshd 每次认证都读它，换名单不用重启；读不到的 RevokedKeys
  会拒掉所有钥匙，所以 KRL 不在就不写这行。入口停着时照用最后一份；名单关着（入口 404）或入口端口关着什么都不写。
  手动：`fleet-node-supervisor.py entry revocations pull | follow | apply <file> | status`。C4 的门装同一份 KRL。
  BREAK-IT：`cred-revoked-still-works`。
- 查：`dig +short @223.5.5.5 <名字>.cf.example.com`（没领的名字：空；`dig TXT` 见那句话）；入口审计里 kind `dns` 的行。BREAK-IT：`entry-dns-follows` · `entry-name-unclaimed`。

## 17. 测试机：只跑合并后的列车，机器忙时让路（EPIC #3139 C5，#3144）

每台托管 Mac 最多挂一台 GitHub Actions 测试机，给发布之后的 macOS 跟随（`mac-follow.yml`，#3869；之前是列车 `release-train.yml`）用，
PR 永远不上自家机器。没有 `/var/db/fleet-node/ci.env` = 什么都不做：没有子进程、`state.json`
没有 `ci_runner`、`status` 没有那一行，字节不变。

- **开**：在 root 名下写 `/var/db/fleet-node/ci.env`（root:wheel 0600），首选 GitHub App
  （只装在这个仓库、只有仓库权限 Administration: read and write）：

  ```sh
  sudo install -m 600 -o root -g wheel /dev/stdin /var/db/fleet-node/ci.env <<'X'
  FLEET_CI_REPO=verkyyi/claude-fleet
  FLEET_CI_APP_ID=<App ID>
  FLEET_CI_APP_INSTALLATION_ID=<安装 ID>
  FLEET_CI_APP_KEY_FILE=/var/db/fleet-node/ci-app.pem
  X
  ```

  私钥文件同样 root:wheel 0600。兜底：`FLEET_CI_TOKEN=<只能管这个仓库测试机的细粒度令牌>` 代替三行 App。
  守护（`fleet-node-supervisor.py`）看到它就起 `ci-runner` 子进程（`bin/fleet-ci-runner.py loop`），
  ci.env 一改就重起；删掉它，子进程停、测试机撤下。
- **凭据只在 root 进程内存里**：每趟铸之前用私钥签 JWT（`openssl dgst -sha256 -sign`，RS256，
  exp ≤ 10 分钟）→ 换 1 小时的安装令牌 → `generate-jitconfig`。私钥、JWT、安装令牌、细粒度令牌
  都不进 argv、文件、日志、`fleet-ci` 的环境或任何会话。
- **测试账号 `fleet-ci`**（`FLEET_CI_LOGIN`）：首次由 `sysadminctl -addUser … -shell /usr/bin/false`
  建，非管理员、家目录 0700、隐藏；自己的 uid = 自己的 tmux socket 目录，碰不到任何 fleet 的 socket。
  它在 `tenants` 行里照查（#2842）：一旦能 sudo / 进了 admin 组，测试机拒绝再起（`error`）。
- **测试机本身**：`conf/ci-runner.lock` 钉版本 + 每个平台的 SHA-256（不进 release.json：已装的更新器
  不认识新组件会拒整个发布，制品门也会挡住每次挪 stable）；从 GitHub 下、核对哈希后才解包到
  `<root>/tools/actions-runner/<sha>/`（root 0755）。每趟一份新的拷贝在 `~fleet-ci/runner`，跑完删掉，
  `fleet-ci` 名下剩的进程全杀。
- **一趟**：JIT 配置（标签 `self-hosted` · `macOS` · `ARM64` · `fleet-ci`）只能接一个任务；
  `run.sh` 降权到 `fleet-ci`、`nice 10`、环境从零搭（没有 FLEET_* / CCQUOTA_* / gh 令牌，JIT 配置走
  `ACTIONS_RUNNER_INPUT_JITCONFIG` 不进 argv）。
- **只接列车**：`ACTIONS_RUNNER_HOOK_JOB_STARTED` = root 名下的 `bin/fleet-ci-job-gate.sh`，在任务任何一步
  之前核对 仓库 · 事件（push / workflow_dispatch / schedule / workflow_run）· `refs/heads/master` · 没有 `GITHUB_HEAD_REF` ·
  workflow 在 `FLEET_CI_WORKFLOWS`（默认 `release-train.yml mac-follow.yml`，#3869）里，缺一项就拒。仓库设置仍保持
  「外部贡献者的 workflow 需批准」。
- **让路**：铸下一趟前看 内存压力（≥ warn）· 空闲内存够不够「底线（10% RAM，至少 2 GB）+ 一个会话 1.5 GB
  + 一趟 4 GB」· 每核负载 > 0.75 · 重活槽全满或有人排队——任一项就 `paused:<为什么>`，不铸；等活的空闲
  测试机在机器变紧时撤下、注销；跑着的那趟跑完（上限 `FLEET_CI_MAX_SECS` 3 小时）。
  阈值都可在 ci.env 里改（见 `fleet-ci-runner.py --help`）。
- **看**：`sudo fleet-node-supervisor.py status` 的 `ci-runner` 行；`fleet doctor` 的 `ci-runner` 行
  （idle / busy / paused PASS，error / 循环没在跑 WARN）；入口 `GET /v1/fleet/ci-runners`（管理员）列每台
  机器的状态、是否在线、空闲几台（C6 据此决定上自家机器还是回 GitHub 的机器）。
- **列车怎么挑**（C6，#3145）：每趟车的 `board` 用 `bin/fleet-train-macos.sh pick` 问入口
  `GET /v1/fleet/ci-runners`（仓库密钥 `FLEET_HUB_VIEWER_TOKEN` = 入口的 viewer 令牌；不用 GitHub 管理员令牌）：
  在线且 idle / busy 的有 n 台 ⇒ macOS 段排 `[self-hosted, macOS, fleet-ci]`，min(n, 2) 片、每片 25 分钟上限，
  分片按 `bin/selftest-durations-fleet-ci.txt`（自家机器自己的耗时）；一台没有、入口不通、没设密钥 ⇒
  `macos-latest` 2 片，照样跑（#3869 起这一段在 `mac-follow.yml`，不挡发布）。`macos-wait`（`… watch`）把每片的机器名和排队时间写进这趟的摘要；
  排给自家机器 20 分钟没开的，写「自家测试机没接」、这趟红并取消。设密钥：
  `gh secret set FLEET_HUB_VIEWER_TOKEN --repo verkyyi/claude-fleet`（粘贴，不进命令行）。
  BREAK-IT：`train-own-runners-gone` · `train-own-runner-silent`。
- BREAK-IT：`ci-runner-hogs` · `ci-runner-pr-code`（`bin/fleet-break-it-ci-selftest.sh`，沙箱里的假 GitHub、
  假测试机包、假测试账号）。

## 18. 托管登录没有默认开的插件（#3360 → #4904）

反馈插件曾是托管登录上唯一默认开的插件（EPIC #3354 C6）；它随 #4904 去掉，install-apply 的
`plugins` 一步（`fleet-plugins.py ensure`）把还装着的卸掉（`RETIRED`）。规矩回到一条：新功能在任何登录上都
默认关，要的人自己 `claude plugin install`。`fleet-infra`（管机器和入口的人用的运维技能，#3586）同样只由
要用的管理员自己装，入口的团队配置也不许在 `enabledPlugins` 里下发它（入口与本机两侧都拒）。
测试：`fleet-plugins-selftest.sh` J（卸掉退役的）、K。

## 19. 托管 Mac 关掉 Spotlight（#3402）

托管机器是给会话干活的，不是谁的桌面：Spotlight 索引每个 worktree、git 目录和会话日志，
白吃 CPU。2026-10-11 mac-c 的 `fseventsd` 115%、负载 30；mac-d 的卷早已
`Indexing disabled`，可 console 登录的 `spotlightknowledged`（CoreSpotlight 知识代理，
不归 `mdutil` 管）照样 99% 跑了 7 小时。所以「关」是两半：

| 哪一半 | 怎么关 |
|---|---|
| 卷索引 | `mdutil -a -i off`；第一次关时再 `mdutil -a -E` 扔掉旧索引 |
| 知识代理 | 每个 uid ≥ 500 的 `gui/<uid>` 与 `user/<uid>` 域里 `launchctl disable` + `bootout` `com.apple.spotlightknowledged`、`.importer`、`.updater` |

- **谁来做**：`bin/fleet-spotlight.sh off`（root）。整机守护的 `spotlight` 任务在守护启动时和每小时跑一次
  `off --tick`——新机器的守护一起来就关了（`fleet node install` 的「守护」一步），macOS 升级把索引打开了，一小时内关回去。
  没事可做时一声不吭。
- **体检**：`fleet doctor` 的 `spotlight` 行（`fleet-spotlight.sh status --check`，任何登录都能读）：卷在索引、
  知识代理在跑、或 `mds*` / `mdworker*` / `spotlightknowledged` / `corespotlightd` / `fseventsd` ≥50% 持续 10 分钟 ⇒ WARN，
  并给出 `sudo ~/.claude/fleet/bin/fleet-spotlight.sh off`。不是托管机器（没有 `/var/db/fleet-node/machine.env`）⇒ 没有这一行，
  `off` 也拒绝——人自己的 Mac 归人自己。
- **要留着**：`sudo touch /var/db/fleet-node/spotlight.keep`，守护不再动它，体检读 PASS「kept on」。
- BREAK-IT `spotlight-on`；`fleet-spotlight-selftest.sh`。

## 20. root 只剩一个最小核心（EPIC #3500 C13，#3555）

节点守护连入口、巡检、更新，今天整个跑在 root 下：它任何一处被骗，整台机器就没了。
这一步（迁移步 B）把「要 root 才能做的事」收进**一个**程序，`bin/fleet-node-core.py`
（Mac `com.claude-fleet.node-core`，Linux 主机 `fleet-node-core.service`，同一个程序），
守护的特权动作逐个改成请它做，先和 root 守护并存；C14（#3556）再把守护降成
`_fleetnode`。

- **只听本机节点守护**：不开网络端口、不读入口发来的任何东西；本地 socket
  `/var/run/fleet-node-core.sock`（0660，组是节点守护的），每个连接先由内核报对端 uid
  （macOS `LOCAL_PEERCRED`，Linux `SO_PEERCRED`）——不是节点守护（`FLEET_NODE_CORE_PEER`；
  默认 `_fleetnode` / `fleetnode`，C14 之前没有这个账号时是 root）就在读请求前断开、记一行。
- **写死的动作表**（请求一行 `{op, args}`，多一个键也拒，协议在 `bin/fleet_node_core.py`）：

  | op | args | 做什么 |
  |---|---|---|
  | `run-as` | login, job | 以该登录身份起它的一个任务：账号任务表（运行时的 launchd 模板）里的名字，或 `svc:<name>`（登记表）——从不收 argv；同一连接先回 `{"ok", "pid"}`，结束时回 `{"exit": rc}`；每个 (login, job) 一份——核心名下还在跑的常驻作业（服务、KeepAlive 单元）再起时跟随：回 `{"ok", "pid", "following": true}` 再回它的退出码，周期任务仍回 `{"error": "running"}`（BREAK-IT `service-running-reads-as-crashloop`）；核心起的服务记在 `<state>/core/jobs.json`（pid + 进程起始时刻），核心重启后按这份记录认回同一份、不起第二份（BREAK-IT `core-restart-doubles-service`） |
  | `stop-as` | login, job | 停核心自己起的那个任务（进程组 TERM，5 秒后 KILL） |
  | `exec-as` | login, argv | 以该登录身份跑一次，回 rc 与输出；argv[0] 必须是 `<current>/bin/` 下 root 的文件（runas.go prepCmd 的规矩搬进核心）。请求行随带调用方的 stdin / stdout / stderr（SCM_RIGHTS，恰好 3 个，#3669）时就在它们上跑：先回 `{ok, pid}`、结束回 `{exit}`，连接一断即停整个进程组 |
  | `kill` | pid | 只限受管登录的进程或核心自己的任务 |
  | `memguard` | level | `fleet-memguard.sh --once`（once · report） |
  | `power` | profile | `spotlight-off`（Mac：`fleet-spotlight.sh off --tick`）· `wallpaper-off`（Mac：`fleet-wallpaper.sh off --tick`，#4362） |
  | `switch` | sha | `<state>/staging/<sha>/`（降权更新器放的，#3670）或 `<root>/<sha>/`：staging 先**整份复制**成 root 自己的 `<root>/.incoming-<sha>`（新 inode、权限重置），按它 `staged.json` 的表从已验的工件填 `<root>/tools/`，再用核心自己的公钥 `<state>/release.pub` 复核签名（纯 Python Ed25519，`bin/fleet_ed25519.py`，不靠它要换掉的 ccquota）和每个文件的大小、摘要，清单外只认更新器自己的产物；`bin/ccquota` 用机器的固定身份签（`fleet_node_codesign.py`），移进 `<root>/<sha>/`，信任锚按发布教的更新（链里锚直接担保的根 → 新锚、旧的留 `.prev`；吊销的 id 只增——锚只由核心写，#3835），再 `.prev` = 旧、`current` = 新 |
  | `rollback` | — | `current` ⇄ `.prev`，目标同样复核 |
  | `egress` | — | 试用账号出网（WACK C3）：核心自己用机器令牌问入口 `GET /v1/node/trial-egress`，按名单把 pf anchor `fleet-trial` 整段重建（`bin/fleet_trial_egress.py`，§26）；名单不走 socket |
  | `update` | step | 降权更新器的 root 一半（#3670）：`<current>/bin/fleet-node-update.py root <step>` 以 root 跑——`outside`（启动缓存、管理员 agent 的 ccquota 与重启、各登录的工具链接）· `credsep`（代码副本刷新 + 池同步）· `prune`（清旧版本）；只收名字，不收 argv |

  登录必须在 `accounts.json` 里受管、不是 uid 0。表外一律回 `{"refused": op}`、什么都不执行，
  `/var/log/fleet-node-core.log` 记一行（时间 · 对端 uid · op · 参数摘要 · 为什么）；一分钟
  超过 `FLEET_NODE_CORE_ALERT_N`（10）次只写一份 `<state>/core/alert.json`，守护的
  `status` 的 `core` 行带出。账号接管 / 放回不在表里：只有人用 sudo 做。
- **谁请它**：核心答应时，守护的账号任务（`run-as`）和 memguard / spotlight（表里
  `"core"` 一项）由守护起一个只会「请」的子进程 `fleet-node-core.py call … --follow`——
  它的退出码就是任务的，给它 TERM 就先请核心 `stop-as`；更新器的切换、回滚和以登录身份
  跑的那几步（`as_login`）也请核心。仍在老路上的：定时 agent 任务、诊断与清理、凭据代理的
  root 部分、ccquota agent 的开窗——随 C14 逐个搬。
- **装与卸**：`sudo FLEET_NODE_CORE=1 fleet node install`（第「核心」步，在「守护」之前）装上，
  `FLEET_NODE_CORE=0` 卸掉；`fleet-node-core.py status [--check]` 看它。**没有核心的机器走
  今天的路，字节不变**（共同约定 11）：`FLEET_NODE_CORE=0` 也一样。
- **重签在核心里**（#3670，原来的已知缺口）：降权的更新器只放工件原样的 `bin/ccquota`，核心
  验过它就是清单里的 ccquota 工件再用机器的固定身份签；复核（回滚、已签的旧版本）时只认
  「满足这个身份的要求」——身份的钥匙在 root 的钥匙串里，seat 签不了，所以「随便一个 codesign
  过得去的程序」不再算数。没有身份（建不出来）⇒ 如前，原样（ad-hoc）切过去，体检 `codesign` 行说为什么。
- 新加一个特权动作 = 先加 BREAK-IT 行看它红，再进表。BREAK-IT：`root-core-off-list` ·
  `root-core-wrong-peer` · `root-core-unsigned-switch`（`bin/fleet-break-it-core-selftest.sh`）；
  `bin/fleet-node-core-selftest.py`，`fleet-node-supervisor-selftest.py` 的 `T_RootCore`
  （有核心）与其余各组（无核心）。

## 21. 个人账号不跑整机服务（EPIC #3500 C14，#3556）

共同约定 11：接入口指令的、握凭据的、握 root 的是三个不同的账号，**个人账号不跑 fleet
整机或管理服务**。`fleet doctor` 的 `seats` 行（`fleet-node-supervisor.py seats [--json] [--check]`）
就是这句话的检查，只读人人可读的东西——进程表和系统的单元文件，从不看家目录：

- **整机服务**：`/Library/LaunchDaemons`（Linux `/etc/systemd/system`）里 `UserName` / `User=`
  是某个人的 `com.claude-fleet.*` 单元；或以某个人身份跑的节点守护
  （`fleet-node-supervisor.py run`）、root 核心（`fleet-node-core.py serve`）、机器的节点程序
  （`ccquota agent --machine`）、共享凭据代理（`fleet-credsep-launch.py shared`）、整机
  memguard（`fleet-memguard.sh --daemon`）。有一个 ⇒ FAIL，写明是谁、哪个（单元文件 · pid）。
- **管理服务**：管理员登录名下的 `com.ccquota.agent.*`（单元文件，含 credsep 启动器的
  `agent <login>`）或在跑的 `ccquota agent`。它要搬进自己的角色账号 `_fleetadmin`（C15 #3557）：
  那个账号建好之前只 WARN（退出 3），之后同样 FAIL。
- 「个人账号」= uid ≥ 500（Linux 1000）、不是 root、不是 `_…` 系统账号、不是 fleet 的角色账号
  （`_fleetnode` · `_fleetcred` · `_fleetadmin` 及其 Linux 名）。
- 不是托管机器（没有 `com.claude-fleet.node`）⇒ 没有这一行。

BREAK-IT：`personal-account-runs-machine-service`（`bin/fleet-break-it-seats-selftest.sh`）。
节点守护本身降成 `_fleetnode` 见 §22（#3668）；整机巡检只跑一份是 #3671。

## 22. 节点守护以 `_fleetnode` 跑（EPIC #3500 C14，#3668 · 迁移步 C）

守护降成一个没有 sudo 的服务账号：它被骗，拿到的只有核心表里的启停和结束进程。

- **一步**：`sudo FLEET_NODE_CORE=1 FLEET_NODE_SEAT=1 fleet node install`（「守护」那一步，核心
  必须在答）跑 `fleet-node-supervisor.py install --seat`：写 `<state>/seat-handover.json` →
  建账号（Mac `_fleetnode`：UID/GID 450-499、shell `/usr/bin/false`、home `/var/empty`、
  `-roleAccount`，不进任何管理员组；Linux `fleetnode`，`useradd --system`）→ 布置它能写的
  地方 → LaunchDaemon 改 `UserName _fleetnode`（Linux `User=fleetnode`、`KillMode=process`）、
  bootout 旧的、bootstrap 新的。核心**每个连接重读对端**：账号一建好它就只认 `_fleetnode`，
  root 守护同一刻被拒——所以建账号和守护切过去是同一步，核心不重启、它的任务簿还在。
- **交接不重启**：被换下的 root 守护看到 handover，退出时**不停**子进程（它们各自一个会话，
  launchd 的 bootout 只收主进程组），pid 留在 state.json；新守护按命令行接管（`adopted
  child …`）。以后要停一个接管来的 root 子进程，守护不碰 pid：账号任务请核心 `stop-as`
  （登录自己的进程请 `kill`），机器任务请 `machine stop`——核心按**自己表里那个任务的命令行**
  找 root 进程，从不收一个 pid。Linux 上 systemd 换单元仍会收掉子进程（迁移判据在托管 Mac 上）。
- **它能写的**（root 布置，`seat_layout`，可重跑）：`<state>/node/`（`state.json`、更新器的
  `update.json` · `update-restart.json` · `fetch.progress` 在这里，`<state>/` 下同名的是指向它们的链接，
  读的人不用改）、`<state>/staging/`（更新器放发布版的地方，#3670）、`<state>/locks/`、`<log>/node/`
  （守护自己的日志，`supervisor.log` 也在这），各登录登记表的 `run/ runs/ alerts/`
  （root:_fleetnode 0770，父目录 root 的、它挪不走）。**能多读的**：登记表条目
  （`services/*.json` 0640）与 `logins/` 里的名字（0750）——`.env`、`creds/`、`machine.env`、
  节点程序的账本仍是 root 0600 / 0700。`fleet service …`、`account adopt|release|forget`
  写完都再跑一遍 `seat_share`。root 往这些目录里写（手跑的 `tick`、核心的 sweep）一律
  `O_NOFOLLOW` / `O_EXCL`，不跟它种的链接。
- **要 root 的事，逐个的去处**（共同约定 11：每个新动作先有 BREAK-IT 行）：

  | 今天 root 直接做的 | 降权后 |
  |---|---|
  | 账号任务、登记表服务、定时 agent 任务 | `run-as`（agent 任务的一次尝试是 `task:<名>@<日>#<次>[~HHMM]`，核心从登记表重建；缺凭据由核心回错） |
  | 机器的子进程与任务：节点程序（#3669 前）、共享凭据代理启动器、测试机、diskguard、orphans（跨用户结束失控进程）、shared-dirs、入口 sshd 与吊销跟随 | `machine {job, action}`：按核心**自己**算的表（`machine_table`：表的 children / tasks + 入口开着时的 sshd 与 `entry-revocations` + `ci.env` 在时的测试机）里的名字，start（以 root、一份）· stop · held（重载被谁挡着，只读）· hup（只限表里写着 SIGHUP 重载的） |
  | sweep / attic（挪 plist、`launchctl bootout`） | `sweep {}` |
  | 入口：host key、`<state>/entry/keys/*`、`sshd -t`、`com.apple.access_ssh`、审计 | `entry {}`（一次 converge + audit） |
  | FDA 探针、tenants 的 sudo 读、各登录 lane 的拒绝 | `report {kind}`：`table` · `fda`（核心这条链有没有完全磁盘访问——删号的是它）· `tenants` · `lanes`，只读、不收参数 |
  | memguard、Spotlight | 已在表里（`memguard` · `power`） |
  | 试用登录的降优先级 / 暂停 / 恢复（WACK C4，`fleet-trial-guard.py`） | `trial {login, action}`：renice · pause · resume，进程由核心按那个托管登录的 uid 自己读，不收 pid（BREAK-IT `root-core-trial-op`） |
  | 更新器（#3670） | 以 `_fleetnode` 自己跑（任务表里 `"seat": true`）：取发布、验签进 `<state>/staging/<sha>/`（工具不进根缓存，`staged.json` 记下每个工具链接要哪个工件），切换 / 回滚请核心 `switch` / `rollback`；root 的一半——启动缓存、管理员 agent 的 ccquota 副本与 kickstart、各登录的工具链接、credsep 代码副本、清理旧版本——请 `update {step}`；各登录指向 current 与 apply、会话快照、读登录家里的安装状态经 `exec-as`（`point` · `sessions` · `install-state`）；没有核心就一轮都不跑 |
  | account adopt / release / forget | 不在表里，维持：只有人用 sudo 做 |

  守护自己只排班、记账、读人人可读的东西；`report table` 每分钟取一次（核心不在时用上一份）。
- **没有 `_fleetnode` / 没有核心 ⇒ 今天的路，字节不变**：守护是否「坐席」只看它自己的 uid
  是不是那个账号；不是就一行都不走新路。坐着却等不到核心，要 root 的事一律不做、写日志等它。

BREAK-IT：`fleetnode-compromised`（`bin/fleet-break-it-core-selftest.sh`）；
`bin/fleet-node-core-selftest.py` 的 K（新动作）· L（对端按连接重读）· M（坐席守护、交接、布局）。
更新器降权（#3670）：BREAK-IT `root-core-seat-stage` · `root-core-update-step` · `seat-repin`（#3835：
seat 拉取时 `--pubkey` 指向自己 `<state>/staging/.pin/` 里锚的副本，re-pin / 吊销表由核心在 `switch` 写）；同一文件的 N（seat 跑一轮：
staging → 核心复制、填工具缓存、签名、切换 → `update` 各步 → 下一轮提交）。入口地址是 root 从
`machine.env` 抄出的 `<state>/hub-url`（0644，只有地址）——seat 读不了 machine.env。

### 节点程序也以 `_fleetnode` 跑（#3669 · C14·b）

- **开关**：`sudo FLEET_NODE_SEAT_AGENT=1 fleet node install`（已坐席的机器）跑
  `install --seat --agent`：root 写 `<state>/seat-agent`（root 0644——坐席自己写不了它，也就没法
  自己把令牌文件要过去），把 `machine.env`、`logins/*.env`（0600）与节点程序的账本 `agent/`
  （0700，整棵）交给 `_fleetnode`。之后 root 再写它们（`fleet node install` 的 machine.env、
  adopt 的 `<login>.env`）都随手交过去。`FLEET_NODE_SEAT_AGENT=0`（`--no-agent`）原路退回：
  文件归 root、节点程序回到核心的 machine 任务。
- **坐席守护自己起它**：表里 `node-agent` 标了 `"seat_agent": true`，开关在时守护以自己的身份起
  `ccquota agent --machine … --core /var/run/fleet-node-core.sock`；接管时见到 root 那份
  （核心的任务、或旧守护留下的）先经核心 `machine stop` 停掉再起自己的，不会两份同在。核心在开关开着时对
  它只许 stop / held，从不以 root 起它（关着＝#3668 的路，核心的任务）。`update-now` 改写在 `<state>/node/` 下。
- **登录身份的命令一律经核心**：`--core` 下 `prepCmd` 不再 setuid，把命令改写成
  `ccquota core-exec --sock … --login <L> -- <argv>`——同一个二进制，带着自己的
  stdin / stdout / stderr 请 `exec-as`，退出码即那条命令的（被信号杀为 128+N，核心拒绝为 126
  并在 stderr 写一句为什么）。所以 fleet-control 的 rpc、relay deliver、sleepwatch 的逐行输出、
  超时与退出码都照旧；调用方加在 `cmd.Env` 上的变量不过去（坐席不能给登录递环境），解释器
  （`/bin/bash <脚本>`、`python3 -I <脚本>`）由核心按后缀补。argv[0] 不在 `<current>/bin/`
  下的（`git remote get-url`、`/bin/sh -c`）被核心拒绝——仓库识别在坐席下读不到；本机 tailnet
  名不是哪个登录的事，以坐席自己跑。
- **不归它的**：开号 / 删号（Linux 的 `AccountOpener`）是 C15 #3557 `_fleetadmin` 的；入口钥匙
  拉取是守护的 `entry` 一轮（经核心）——`--core` 下这两样关掉、各记一行。
- **还缺的（#3669 之外）**：节点程序在进程内直接读写各登录家里的东西——转录扫描
  （`~/.claude/projects`）、`~/.claude.json`、凭据、`~/.ccquota`、Codex 的 auth、relay 发件箱、
  凭据租约写入——`_fleetnode` 读不到也写不了；这一片是 #3691，开关在它合上之前不在任何机器上打开。
- **没有 `seat-agent` / 没有 `--core` ⇒ 今天的路，字节不变**（Go `TestPrepCmdNoCoreUnchanged`）。

BREAK-IT：`node-program-seat`；`bin/fleet-node-core-selftest.py` 的 O；Go
`agent/runas_core_unix_test.go`。

## 23. 管理员 agent 只能开号删号，而且只认入口签的单（EPIC #3500 C15，#3557 · 迁移步 E）

共同约定 11：开号删号由一个专门的角色账号做（`_fleetadmin` / `fleetadmin`），它的 sudoers
只有两行——`/var/db/fleet-node/admin/fleet-login-new.sh` 和 `fleet-login-remove.sh`（回收是删号的
`--recycle`，不加第三行）——而这两个脚本**只执行入口签过的单**。这一节是「单」那一半（C15·a）；
账号、sudoers、核心放副本、agent 的座位模式和交接是 C15·b（#3696）。

- **单**：入口用账号操作专用钥匙（`CCQUOTA_FLEET_ACCOUNT_KEY`，自己的 Secret，不是发布钥匙）签
  `{op, login, machine, nonce, exp}`——nonce 就是那单的 op_id，exp 十分钟；编码 `v1.<payload>.<sig>`
  （base64url），签的是 `fleet-account-ticket-v1\0` + payload 原样字节。Go 是
  `control.SignAccountTicket` / `VerifyAccountTicket`，机器上是 `bin/fleet_admin_ticket.py`
  （纯 Python 的 `fleet_ed25519.py`）；两边对同一张单逐字节一致（Go 测试钉着 Python 做的那张）。
- **入口改派**：hello 里有 `CapAdminSeat` 的 agent 优先拿这台机器的开号删号，管理员登录的旧 agent
  做完手上那单就再也收不到新单；发给它的每一单都带 `AccountOp.Ticket`，重问（re-ask）换一张同 nonce 的新单。
  公钥在 `GET /v1/fleet/account-key`（公开，同发布公钥的一行格式），由 root 安装步钉在门旁边。
- **门**：两个名字是同一份 `bin/fleet-admin-gate.sh` 的 root 副本，名字定操作；只认 agent 拼的那几种
  参数（`accountArgv`），旁边的 `admin.conf`（`bin=` 发布的 bin/、`pub=`、`used=`、`machine=`，逐行读、
  从不 source）说东西在哪；验单通过、nonce 在已用簿里 O_EXCL 记下，才 exec 发布里的同名脚本。以 root
  跑时钥匙、已用簿、门自己和 admin.conf、发布脚本都必须是 root 独有，否则拒。
- **没有钥匙 / 没有 `CapAdminSeat` 的 agent ⇒ 今天的路，字节不变**（Go `TestAccountTicketOffAddsNothing`：
  不签、不派给座位、`/v1/fleet/account-key` 404）。

BREAK-IT：`fleetadmin-forged-op`（`bin/fleet-break-it-admin-selftest.sh`）；Go
`shared/control/account_ticket_test.go`、`hub/api/fleet_account_ticket_test.go`。

### 23.1 座位的机器半边和 agent 的座位模式（C15·b，#3696）

- **角色账号 + sudoers**：`FLEET_ADMIN_SEAT=1 sudo fleet node install` 的「管理员座位」步
  （`bin/fleet_admin_seat.py ensure`，`--check` 幂等）建 `_fleetadmin` / `fleetadmin`（同 `_fleetnode` 的配方），
  `/var/db/fleet-node/admin/`（root 0755）里放门的两个名字、`admin.conf`（`bin=<root>/current/bin`、`hub=`）、
  `account.pub`（从入口 `/v1/fleet/account-key` 钉一次；入口换了钥匙安装步拒绝，`FLEET_ADMIN_KEY_REPIN=1` 才换），
  最后写 `/etc/sudoers.d/fleet-admin`：只一条规则、两个路径，新文本先过 `visudo -c -f` 才换上（root 0440）。
  `FLEET_ADMIN_SEAT=0` 拿掉 sudoers 文件和 admin/（账号留着）；没设过的机器这一步一行都不打，字节不变。
  `fleet_admin_seat.py status --check` 对任何偏差报 DRIFT。
- **核心放门**：核心的 `switch` / `rollback`（没核心时 root 更新器自己的切换）每次从**刚验过签的发布版**把
  `bin/fleet-admin-gate.sh` 以 root 0755 一次 rename 放成两个名字、重写 `admin.conf`（保留 `hub=`）、`used/` 是链接就重建；
  没有 admin/ 什么都不放；发布版没有门（回滚到更早）就留着现有副本（它们没有验单程序就拒）。
- **门给脚本的环境**：sudo 本就清掉调用者的环境；门用 `env -i` 只给 `PATH` `LANG` `HOME`、
  `FLEET_LOGIN_OP_ID`（单的 nonce）、`FLEET_LOGIN_HUB`（`admin.conf` 的 `hub=`）、`FLEET_LOGIN_ADMIN_DIR`（门目录），
  开号 / 回收再加 `FLEET_LOGIN_JOIN_CODE`——只从 stdin 收**一行** `FLEET_LOGIN_JOIN_CODE=fj_…`，多一行、别的内容都拒。
- **回滚由门自己做**（二选一里选了这个：入口不必为一单签两张）：开号的脚本失败（不是 0、不是 3「已存在」），
  登录在、`admin/<login>-onboard/op` 写的是本单的 nonce ⇒ 门跑发布版的 `fleet-login-remove.sh <login> --keep-home --apply`，
  打一行 `rolled back: …` / `rollback FAILED …`，退出码仍是开号的。座位的 agent 不再自己回滚；一单被切断在半路
  （agent 重启、标记没 done）它答失败并写明「没有删号单，请删掉」，不越权。
- **agent 的座位模式**：`CCQUOTA_FLEET_ADMIN=1 CCQUOTA_FLEET_ADMIN_SEAT=1`（门目录 `CCQUOTA_FLEET_ADMIN_GATE_DIR`，默认
  `/var/db/fleet-node/admin`）⇒ hello 加 `CapAdminSeat`；没 ticket 的单 `BAD_ARGS` 拒、什么都不跑；
  `accountArgv` 前面加 `sudo -n <门目录>/<脚本名> --ticket <t>`，join code 走 stdin；`CapCredsep` / `CapRecycle`
  读 `admin.conf` 的 `bin=` 下的发布版脚本；`settleOwnCreate` / `ownsCreate` 读 `<门目录>/<login>-onboard/op`。
- **`seats` 行**：管理员 agent 还在个人账号名下，只在 `_fleetadmin` 自己的 agent 起来（`com.claude-fleet.admin-agent`
  的 UserName，或以它跑的 `ccquota agent`）之后 FAIL；只建了账号仍是 WARN。

- **脚本在门下以 root 跑**（#3723）：`fleet-login-new.sh` / `-remove.sh` / `-reset.sh` 见 `FLEET_LOGIN_ADMIN_DIR`
  且 EUID 0 才走 root 模式——每步不再 sudo（只留 `sudo -u <login>` 这一降权），不读任何管理员登录的 `$HOME`：
  `<门目录>/<login>-onboard/`（root 0755；`op` 0644 给座位 agent 和门的回滚读；password.txt、临时钥匙、welcome.txt
  0600 root）、回收的 op 簿 `<门目录>/<login>-reset/`、`--share-pool` 的池源 `<门目录>/accounts`、机器缓存的
  Claude Code 取运行时的 `tools/bin/claude`、信里的开号人是入口；没有管理员登录可 ssh，所以无完全磁盘访问时
  不走本机 ssh 路、直接删。回收在 root 模式下清门目录和每个 home 里的 `<login>-onboard`，检查
  （`fleet-login-reset-check.py`）也读 `<node>/admin/<login>-onboard`。EUID 0 没有这个变量照旧拒；有变量
  不是 root 就忽略——管理员登录直接跑字节不变。

旧 agent 交接进 attic：§23.3（#3725）。真机切换演练（一台托管 Mac，时间由操作者定）还没做。

BREAK-IT：`fleetadmin-gate-tampered`、`fleetadmin-forged-op`（`bin/fleet-break-it-admin-selftest.sh`）；
`bin/fleet-admin-seat-selftest.sh`；`bin/fleet-node-core-selftest.py` G_Switch；Go `agent/node_accounts_seat_test.go`。

### 23.2 座位自己的令牌和单元（C15·b-3，#3724）

- **令牌**：`fleet node install` 的「座位agent」步（「管理员座位」之后；座位设过、`FLEET_ADMIN_SEAT` 不是 0 才有这一行）
  先问 `fleet_admin_seat.py agent --hub <入口> --check`：没存令牌、或入口不再认存着的那个（`GET /v1/node/self` 答 401/403）⇒
  用**机器**的凭据（machine.key 签名，否则 machine.env 的令牌）`POST /v1/node/admin-token {"login": "_fleetadmin"}`。
  入口只认机器自己的节点程序（root 的端点或连接说 `CapMachine`），只发给 `_fleetadmin` / `fleetadmin` 且它在
  `CCQUOTA_FLEET_ADMIN_USERS` 里，端点钉在提问者的机器名（请求体里的机器名不认）；已有同机同名的活端点就轮换它的令牌
  （旧令牌宽限 `ReissueTokenGrace`），每次 `fleet_audit` 一行 `admin_token`。令牌经 stdin 交给
  `fleet_admin_seat.py agent --token-stdin`，落成 `<state>/admin/agent.token`（root:角色组 0640）。
- **单元**：`com.claude-fleet.admin-agent`（`/Library/LaunchDaemons`，`UserName`/`GroupName` 角色账号）/
  `fleet-admin-agent.service`（`User=`），跑 `<root>/agent/ccquota agent --home <state>/admin-agent --state <state>/admin-agent/state`
  （#3433 的固定签名副本），环境 `CCQUOTA_FLEET=1 CCQUOTA_FLEET_ADMIN=1 CCQUOTA_FLEET_ADMIN_SEAT=1`、
  `CCQUOTA_FLEET_ADMIN_GATE_DIR`、`CCQUOTA_HUB_URL`、`CCQUOTA_TOKEN_FILE`（只写路径，令牌从不进单元）、`CCQUOTA_NODE_KEY`；
  StateDir `<state>/admin-agent/` 是角色账号的（0700）。单元或令牌一变就重新加载。`ccquota agent` 的 `CCQUOTA_TOKEN_FILE`
  拒链接、拒组可写或别人可读写的文件。`FLEET_ADMIN_SEAT=0` 先卸单元再拿掉 sudoers 与 admin/（StateDir 留着）。
- **更新器**：`follow_admin_agents` 见到这个单元就每个发布版重启它一次（launchd `kickstart -k` / `systemctl restart`），
  记在 `admin_agents` 的单元名下——路径不随发布版变，不用改单元。
- `seats` 行早已按这个 Label / `UserName` 判「座位已起」；起来之后，个人登录下的管理员 agent 是 FAIL。

BREAK-IT：`fleetadmin-token-misissued`（`bin/fleet-break-it-admin-selftest.sh` + Go `TestNodeAdminToken`）；
`bin/fleet-admin-seat-selftest.sh` G；`bin/fleet-node-update-selftest.py` Q_AdminAgent；Go `TestTokenFromFile`。

### 23.3 旧管理员 agent 交接进 attic（C15·b-4，#3725）

- **何时**：入口见到座位 agent（hello 带 `CapAdminSeat`）就只给它发开号删号单（C15·a）。机器这边以入口为准——
  用座位的令牌问 `GET /v1/node/self`，答 `connected: true` 才算座位 agent 已连上（`fleet_admin_seat.py seat_connected`）。
- **做完手上的单**：旧 agent（管理员登录的 `com.ccquota.agent.<admin>` / `ccquota-agent-<admin>.service`，
  只认管理员登录的，租户的 agent 归 `account adopt`）的簿子 `<StateDir>/account-ops.json`——StateDir 取 credsep
  `meta.json` 的 `agent_argv` 的 `--state`，否则单元自己的参数，否则 `<home>/.ccquota`——`inflight` 与 `outbox`
  都空（没有簿子 = 没跑过单）才动它；有单、或簿子读不了，原样留着。
- **交接**：root bootout（Linux `systemctl disable --now`）、单元文件进 `/var/db/fleet-node/attic/`（同
  `account adopt` 的 attic，`keep`、不过期；`attic list` 标「old admin agent of <login>」），再读一次簿子——
  停的那一刻来了单就放回去重启。交接过的登录记在 `<state>/admin-handover.json`（root 0644）：更新器的
  `follow_admin_agents` 和体检的 `admin-agent` 行不再跟它，credsep 的 `agent_reload` 见单元不在就不重启。
  `fleet-node-supervisor.py attic restore <id>` 放回单元并去掉这一条（再 `launchctl bootstrap` 起它）。
- **谁做**：`fleet-node-supervisor.py admin-handover [--dry-run]`（0 没有要交的 · 3 在等 · 1 有一个卸不下来 / 放回了）。
  守护的清扫每次都带上（入座的守护经核心的 `sweep`），有旧 agent 在等时清扫 5 分钟一次
  （`FLEET_NODE_HANDOVER_EVERY`）；`fleet node install` 的「旧管理员agent」步在「座位agent」之后跑一次，没到时候就「跳过」。
- **之后**：`seats` 行对旧 agent 本来就是 FAIL（座位已起），FAIL 的那一句写明它在等交接；交接完这一行不再有它。

BREAK-IT：`admin-handover-cut-op`（`bin/fleet-break-it-admin-selftest.sh`）；`bin/fleet-admin-handover-selftest.py`；
`bin/fleet-node-update-selftest.py` Q_AdminAgent。

### 23.4 管理员登录的旧定时任务、单独一份的凭据代理（#4363，EPIC #4354 C10）

管理员登录不归 `account adopt`（#2842），它早期装的 `/Library/LaunchDaemons/com.claude-fleet.<admin>.<unit>.plist`
一直留在整机守护旁边。守护的清扫（入座的经核心的 `sweep`，有没有 expected.json 都做）收掉其中没事可做的两种，
各进 attic（7 天，`attic restore <id>` 放回），卸载前后各记一行（守护的 supervisor.log / 核心的 core.log）：

- **这一版不再发的单元**：运行时 `launchd/` 里没有 `com.claude-fleet.<unit>.plist.tmpl` 的（`dispatch`——
  `fleet-dispatch.sh` 早已不在）。运行时 `launchd/` 是空的 / 不在，什么都不当「不再发」。
- **`install-sync`**：只在该管理员的 `~/.claude/fleet` 站在本机运行时根上（直指 `<root>/current` 的链接，#4669；或 `.fleet-linked` 指向这个根的旧版本树）时——
  那时它随整机的更新器走（#3248）；自己的拷贝（git 检出）留着它，`sweep` 写明「own copy」。

其余管理员单元照旧是它自己的；它的旧节点 agent `com.ccquota.agent.<admin>` 只走 §23.3 的座位交接（没座位就一直在——
它是开号的那个）。另：托管登录里还在**自己的**凭据代理上的（`fleet-credsep.py machine managed --json` 说 `own`），
清扫跑一次 `fleet-credsep.py machine join --logins <login>`（不断档，共享代理不接就原样回自己的代理），并进整机那份；
（#4674 起没有任何登录常驻自己的代理：账号表里没有 `cred-proxy` 这一行了，共享代理的租户只在代理要通行证时跑 `cred-relay`。）`FLEET_NODE_CREDSEP_JOIN=0` 不动。
新开的登录本来就是共享代理的租户（#3155）。`bin/fleet-admin-old-jobs-selftest.py`。

## 24. 机器级的活只跑一份（EPIC #3500 C1，#3546）

一台托管机器上每个登录原来各自探一遍同一台机器：内存压力、总内存、每核负载，每次 capacity 读、每次开新会话的准入都探。

- **一张表**：`conf/node-tasks.tsv` 给每个后台循环登记一行——每个 launchd 模板、节点守护表里每个任务——标 `machine`（整机一份，答案不随登录变）、`login`（要这个登录自己：它的 tmux、它的 gh 凭据、它的会话、它在入口的身份）、`session` 或 `worker`（下面）。`fleet-machine-tasks.py table --check` 对没登记的循环、登记了却不存在的行报红（BREAK-IT `per-login-machine-loops`）；表里标 `machine` 的模板，守护不按登录跑（`table_machine_units`）。新加一个循环就是新加一行，它属于哪类是一个决定。
- **只为会话服务的单元**（#3671）：表里第三类 `session`——spinner，只服务这个登录的活会话。守护只在该登录的采集器发布的会话数（`fleet_machine_sessions_publish`，`/Users/Shared/claude-fleet/sessions/<login>`，文件须是该登录自己的）> 0 时跑它；变 0 持续 `FLEET_NODE_SESSION_HOLD`（120 秒）就停，状态 `idle — no session`（`status` 不算失败）；读不到或过期（300 秒）照旧跑。`FLEET_NODE_SESSION_UNITS=0` 全跑。没开会话的登录常驻只剩 cred-proxy（在共享代理上则没有）和 peerlink。
- **没事的登录走慢拍**（BREAK-IT `idle-login-never-wakes`）：整机空闲那条只在整台机器都闲时生效；一台忙机器上没有会话的登录（备用号、服务号）另有一条按登录的。守护每 5 秒读该登录自己发布的会话行和活动标记（`login_quiet`：一次读、一次 lstat，不 fork）：行在 300 秒内、0 个会话（含在开的）、明写 `held-v1 0`（没有停放或停在恢复页的会话——`fleet_machine_sessions_publish` 扫描时才写这一行），`.idle-<login>` 静止满 `FLEET_NODE_LOGIN_IDLE_HOLD`（600 秒）且期间每次读数都如此，则它不到 `FLEET_NODE_LOGIN_IDLE_EVERY`（300 秒）的周期单元（collect · diskguard · reconcile · cleanup · base-sync · ledger-watch）改按 300 秒跑，collect 不超过 0.8 × `FLEET_MACHINE_SESSIONS_STALE`（240 秒）以保持行新鲜；install-sync、worktree-autoclean（本来就更慢）、按需的 cred-relay、常驻的 peerlink 不变。diskguard 仍在跑（`fleet-restore.sh --auto`、家窗口、证书续期最多晚 5 分钟），孤儿看门狗是整机任务，不受影响。开会话的第一步（`fleet_inflight_mark`）、每次会话启动（`fleet-session-wrap.sh`）和会话的每次状态变化都碰活动标记：下一次读数所有节拍复原。读不到、老版本发布的行、有停放会话的登录从不放慢。`status` 的 `idle logins` 行列出它们；`FLEET_NODE_LOGIN_IDLE=0` 关。
- **空闲时少醒**（#4359，EPIC #4354 共同约定 1 · 4）：守护按 C1 的空闲规则（`fleet-idle-cost.py published_idle`——只读各登录发布的会话数与工作状态、`.idle-<login>` 标记和测试调度的 `busy`，不 fork）判断整机空闲；连续空闲 `FLEET_NODE_IDLE_HOLD`（120 秒）后，节拍不到 `FLEET_NODE_IDLE_CAP`（300 秒）的任务改按 `min(max(every × 3, 60), 300)` 跑（表项 `idle_every` 优先：machine-reading 45 秒，仍在读者的 60 秒期限内；`"idle": false` 不变；memguard 只在内核说内存平稳时退避，进程内读），有人干活、读不到或过期即刻回到原节拍；`status` 的 `idle` 行说明当前是哪种，`FLEET_NODE_IDLE_BACKOFF=0` 关。测试调度（`fleet-ci-runner.py`）有作业或作业结束、启动、被唤醒（`<state>/ci-runner.wake`）后 `FLEET_CI_HOT_SECS`（600 秒）内每 `FLEET_CI_EVERY`（20 秒）一拍，其余每 `FLEET_CI_IDLE_EVERY`（120 秒）——已注册等作业的 runner 由 GitHub 直接派活，慢拍只推迟下一次 mint，最多 2 分钟；拍间不 fork（runner 退出即醒），`ci-runner.json` 的 `beat` 记当前节拍。peerlink 的看守在没有请求、看台和重建时每 `FLEET_PEERLINK_IDLE_TICK`（300 秒）才全量检查一次、问一次入口，`sock` / `exec` / `fwd` / `pane` 经 `peerlink/.wake` 当场叫醒它；连接本身照旧常开（#3482）。
- **只为工作会话问 GitHub 的定时任务**（#4231）：第四类 `worker`——用这个登录的 gh 只为它的工作会话窗口问 GitHub 的定时任务。守护对它们用 `session` 同一道门，但数的是醒着 + 睡着的会话（采集器发布的行第三个字段 `<醒着> <时间> <睡着>`；没有第三个字段就只看第一个）。现在表里没有这一类的单元。
- **重启不翻倍**（#3671）：状态里记的是包装 `/bin/sh -c ACCOUNT_SH` 那一行，它一 exec 就再也对不上，以前守护每重启一次（看门狗退出、kill -9）就在每个登录旁边多起一份 KeepAlive 单元，旧的成了 PPID 1 的孤儿。现在按进程本身认领（同一 uid · 在该登录 home 下 · 名字里有脚本名 · 末一个参数一致，`account_proc_is`）；每分钟把这样认出来、却不是守护手里那份的 PPID 1 副本停掉（`sweep_strays`；入座的守护停不了别的登录的进程，就请根核心 `stop-as`，#4231）。根核心每次切换都会重启（#3959），重启后它忘了自己起的常驻任务：核心的 `run-as` 起常驻单元前先停掉同一 (登录, 单元) 没人记账的 PPID 1 副本，`stop-as` 账上没有时也停这些副本（`stray_copies`）——以前每次切换每个登录就多一份 spinner。上一个守护留下、还在跑的任务记成 `orphan`，在它跑完或超过时限（同一个 `task_limit`）之前不再起第二份。
- **一份读数**：守护的 `machine-reading` 任务每 15 秒用 `fleet-lib.sh` 自己的探测算一次，写 `<state>/cluster/machine.json`（0644，一次 rename；入座的守护以 `_fleetnode` 写，目录 root 的、只有它的组能写）。用户 pod 不跑它：那是集群的一份。
- **开关**：被守护托管的登录，install-apply 往它的 fleet.conf 写 `FLEET_MACHINE_TASKS=off`（放回时收回这一行）。这样的登录探内存 / 负载时先看自己 `$FLEET_CONF_DIR/cluster/machine.json`（用户 pod 里是入口推来的那份，#3734），再看机器那份（root 的状态目录，和 accounts.json 同一个信任），60 秒内（`FLEET_MACHINE_READING_SECS`）；过期、空值、没有，就照旧自己探。没开关的机器一个字节不变。
- 实测（云上那台 Linux 托管机器，#3515 之后）：这类重复的整机探测每登录不到 0.5 秒 CPU / 分钟；每登录的大头是要用他自己身份的循环（hub-sessions 循环、tmux 服务器、节点 agent 的 rpc、collect / cleanup），归 #3544。云上那一半（#3734）：集群的一个 fleet-ops（`render.py --ops`）每 15 秒按每个用户 pod 自己 `fleet` 容器的用量 / limit 算一份读数（它自己的 cgroup，不是宿主的），经它的 `cluster_ops` 链路送入口，入口推进那个 pod 登录的 `$FLEET_CONF_DIR/cluster/machine.json`（docs/dev/MANAGED-LINUX.md «fleet-ops»）。Linux 上 `load_per_core` 现在总是空（#3733，原有的探测问题）。

## 25. 托管登录的连接证书由运维维护，从不叫人登录（#4594）

被 `account adopt` 接管的登录（accounts.json 里 `managed: true`，`fleet_node_manages` / `bin/fleet_managed.py`）是 fleet 自己的，它的连接证书（`~/.ssh/fleet-cert-cert.pub`，12 小时）也是。连接证书平时只在「用到时」续（#3701），可托管节点上常常没有东西用这个登录的证书：它过期，7 天后设备登记也失效，就只剩扫码一条路——2026-10-13 一台托管 Mac 上正是这样，还把「请你跑 `fleet login`」升级给了运营者。

- **运维兜底续期**：这个登录的 diskguard 一拍（节点守护以它的身份跑的账号任务）每 `FLEET_MANAGED_CERT_EVERY`（900 秒）跑一次 `fleet-login.py keep`：证书没了 / 低于续期余量，或上次续期超过 `FLEET_KEEP_DEVICE_SECS`（2 天），就用设备钥匙续（login.log `why=keep`，`cert-renew.last`）。入口的设备窗口因此永远到不了 7 天。别的登录上 `keep` 什么也不做——它是 #3701「用到时才续」唯一的例外。`FLEET_MANAGED_CERT_KEEP=0` 关掉。
- **续不了是运维的事**：设备钥匙也续不了（exit 3：设备过了窗口 / 不认识）时，每段连续失败只报一条 `breakage` 告警，写明由运维重新登记；节点令牌重新登记设备的入口路见 #4595。
- **措辞**：托管登录上 `fleet login` 的输出、体检 cert 行都不叫人跑 `fleet login` / 扫码，只说「运维会自动续期」/「已报运维处理」。
- 演练：BREAK-IT `managed-cert-lapses-idle`（`bin/fleet-managed-cert-selftest.sh`）。

## 26. 试用账号出网：默认不限，备好收紧的开关（WACK C3）

试用的人占着的登录默认和别的登录一样能连任何地方。入口设置 `fleet.trial.egress`（`off` · `log` · `block`，默认 `off`；某台机器 `machine.env` 里的 `FLEET_TRIAL_EGRESS` 在那台上优先）打开后：

- **谁算试用**：入口的 `trialIdentity`——走试用路进来、还没转正的人（role trial），或 `fleet.member_limits.<p>` 带 `until` 的成员（转正清掉这个键）。入口按每台机器上「家」是这种人的登录列出名单（`GET /v1/node/trial-egress`，机器令牌；管理员永不在内）。
- **机器上**：守护每 `FLEET_TRIAL_EGRESS_EVERY`（60 秒）一拍 `tend_egress`（入座后经核心 `egress {}`，pf 是 root 的），`bin/fleet_trial_egress.py converge` 把 anchor `fleet-trial` 整段重建：主规则集没挂这个 anchor 就以 `/etc/pf.conf` 加一行 `anchor "fleet-trial"` 重载；pf 以引用开启（`pfctl -E` 的 token 记在 `<state>/trial-egress.json`，off 时 `-X` 交还）。只认受管登录的 uid（`user <uid>`），回环 `lo0` 不管。
- **block**：发信端口 25 / 465 / 587 一律拒；白名单（随版本发的 `conf/trial-egress.allow`，每拍在机器上解析成地址，加上入口自己的主机）与 DNS 53 放行；其余 TCP / UDP 出网 `block return` 并 `log`。**log**：同样的规则改成 `pass log`，只记不拦。
- **记录**：pflog 读取器（`fleet_trial_egress.py log`，`tcpdump -n -e -l -tttt -i pflog0`）把命中本 anchor 的行按规则号（`pfctl -vv -s rules` 的 `@N` → uid）写成 `<log>/egress-deny.log` 一行：`时间 deny|would-deny 登录 uid=… 协议 目标:端口`。
- **撤净**：off、名单为空、或名单超过 `FLEET_TRIAL_EGRESS_STALE_SECS`（900 秒）没更新（默认就是放开）⇒ `pfctl -a fleet-trial -F all`、交还引用、停读取器；号被回收（入口清了它的家）下一拍就不在规则里。演练：BREAK-IT `trial-egress-stuck`；`bin/fleet-trial-egress-selftest.sh`。
- **验收**（要 root）：`sudo -n pfctl -a fleet-trial -s rules`（off 时为空）；临时 `FLEET_TRIAL_EGRESS=block` 时试用号 `curl -m5 https://example.com` 失败、`curl -m5 https://github.com` 成功、`egress-deny.log` 末行是那次被拒的连接，演练后改回 off。

## 27. 入口搬家：设一个地方，机器自己跟过去（任务 PNWW）

一台机器的入口地址原本散在很多文件里：托管机器 root 的 `machine.env`、`logins/<login>.env`、`*.key.ok`（`"<keyid> <入口>"`）、`hub-url`、管理员席位的 `admin/admin.conf` `hub=` 和它的单元（`com.claude-fleet.admin-agent` 的 `CCQUOTA_HUB_URL`）、凭据存储里的 `node.env`；每个登录的 `fleet.conf`（`FLEET_HUB_URL` / `CCQUOTA_HUB_URL`）、`node.env`、`node.pub.env`、`hub.json` 的 `url`、`node.key.ok`。2026-10-26 入口换了一次地址（中枢核心迁到 AWS），每台 Mac 都得 root 逐个手改。现在：

- **运营者只做一件事**：新地址上线（同一个入口、同一个库：`CCQUOTA_FLEET_PUBLIC_URL` 照常是入口自己的部署项），旧名字先继续转发，然后 `fleet hub set fleet.node_url https://<新地址>`（`PUT /v1/fleet/settings`，只收 https origin，`""` 撤回）。设了之后每条 hello 的 welcome 都带 `hub_url`；没设 ⇒ 什么都不报，和以前逐字节一样。`CCQUOTA_FLEET_PUBLIC_URL` 本身**不会**被报出去：有机器故意连别的名字时，换个部署不该把它们挪走。
- **机器只跟核实过的地址**：报的地址是 https origin、不是正在连的那个，`bin/fleet-hub-move.py verify` 用这台自己的凭据（两个 Authorization 走 stdin）问新旧两边的 `/v1/node/self`，**同一个 endpoint_id** 才算数；401、别的 endpoint、重定向、连不上 ⇒ 不跟，一个文件不写（BREAK-IT `hub-moved-unverified`）。容器里的个人 pod（`FLEET_HUB_INTERNAL_URL`）、一次性运行、以 `_fleetnode` 入座的节点程序不跟。
- **唯一的写入者** `bin/fleet-hub-move.py rewrite`，按归属写：`--scope login`（这个登录自己的 `$FLEET_CONF_DIR`）· `--scope machine`（root：`<state>` 和凭据存储；`admin.conf` 改了就由 `fleet_admin_seat.py agent --hub` 用同一个模板重写席位单元并重启它；`machine.env` 最后写）。只改「值等于旧地址」的那一行 / 那个键，别的入口、`CCQUOTA_HUB_URL="$FLEET_HUB_URL"` 这种派生行、令牌行一字不动；整份换（同目录 rename），保留 owner 与权限，旧字节留成 `<文件>.hub-prev`；从不顺着链接写。
- **谁来跑**：普通 agent（每个登录自己的、管理员登录的）跑 `follow --scope login`，成功后结束（launchd KeepAlive / systemd Restart=always / credsep 启动器把它在新的 `node.env` 上拉起来）；托管机器的整机节点程序先 `verify`，再按 prepCmd 以每个登录的身份跑 `rewrite --scope login`，最后以 root 跑 `rewrite --scope machine`——守护看到 `machine.env` 变了就重启它，连到新地址。`*.key.ok` 一并改写，签名头在新地址照样被认；下次连上 `nodesig.Ensure` 也会重写它。
- **跟不过去的情形（要人手一次）**：没有托管守护、凭据又隔离了的登录（`node.env` 是凭据存储的链接）——登录这半报 `LEFT`、agent 不退出、继续连旧地址（旧名字还在转发时照常工作），在那台机器上 `sudo ~/.claude/fleet/bin/fleet-hub-move.py rewrite --scope machine --from <旧> --to <新>` 一次后重启它的 agent；入口地址写在 `--hub` 参数或别的单元里的 agent（跟过一次仍连旧地址，`hub-move.json` 让它不再反复退出，日志说改哪里）；没有服务管理器、被 nohup 拉起的 agent 退出后不会自己回来。集群里的 pod / 门的 `FLEET_HUB_URL`、`render.py --hub` 是入口自己的部署项，随部署改。
- **验收**：`fleet hub set fleet.node_url https://<新>` 后看 agent 日志里 `hub moved: <旧> → <新>`、`/v1/nodes` 里每台重新在线；`grep -r <旧> /var/db/fleet-node ~/.config/claude-fleet` 只剩 `.hub-prev`。`bin/fleet-hub-move-selftest.sh`，`tokenledger/agent` 的 `go test -run 'HubMove|MovedHub|UnverifiedMove|FollowNothing'`，`tokenledger/hub` 的 `go test ./api -run TestNodeURL`。

## 28. 系统 sshd 只让入口的证书进托管登录（计划，任务 MPCX；未实施）

**今天**：管理员 agent 把入口的 SSH 用户 CA 写进系统 sshd（`tokenledger/agent/node_sshca.go`：`/etc/ssh/fleet_user_ca.pub` + 一行 `TrustedUserCAKeys` 的 drop-in），没有设 `AuthorizedPrincipalsFile`。sshd 的默认规则是「证书的主体名里有目标用户名就放行」，所以入口签的证书能登这台机器上的**任何**账号——包括 root、`_fleetnode` / `_fleetadmin` 这些角色账号和运营者自己没托管的账号。入口签证书时只写这个人的登录名（`shared/sshca`），这条规则平时不起作用；它决定的是「入口本身出问题时能走多远」。入口端口（§16）的 sshd 已经是 `AuthorizedPrincipalsFile none`，不在此列。

**要设的**：同一个 drop-in 再加一行 `AuthorizedPrincipalsFile /etc/ssh/fleet_principals/%u`；每个托管登录一份 `/etc/ssh/fleet_principals/<login>`（root:root 0644，内容就是登录名一行）。没有这份文件的账号，证书一律不认；普通的 `authorized_keys` 登录不受影响。

**怎么铺开**（三拍，每拍各自能撤）：

1. **先写文件、不改 sshd**：节点守护（`bin/fleet-node-supervisor.py`）每一轮按它的托管登录名单（`logins/<login>.env`）写齐 / 删掉 `fleet_principals/` 下的文件——新的 root 核心动作，只写这一个目录、文件名必须是名单里的登录；开号那一步同一个动作里先写好这份文件，不等下一轮。`fleet doctor` 加一行报「名单里的登录 / 有文件的登录」，对不上就 WARN。
2. **按机器打开**：入口设置（如 `fleet.node_sshd_principals`，按机器）为 on 的机器，写 drop-in 的那一处加上这一行，照今天的做法先 `sshd -t`、再核 `sshd -T` 真的生效、失败就还原；先开测试机（§17），再开一台真机观察一周。
3. **默认打开**：全部机器 on 之后，`fleet doctor` 缺这一行就 FAIL；撤回 = 去掉这一行、`sshd -t`、reload（macOS 下一次连接就生效）。

**会坏的**：

- 用入口证书进 **root、角色账号、运营者自己没托管的账号**：不再能进（这正是目的）。运营者要靠证书进自己的账号，就得把它列进名单（一份显式的「运营者登录」文件），否则改用自己的钥匙。
- **开号到写文件之间**：如果文件只在每轮里写，新登录第一次连会被拒，所以开号动作必须同时写。
- **机器本来就设了** `AuthorizedPrincipalsFile` / `AuthorizedPrincipalsCommand`：sshd 认第一条，我们这行不生效——`sshd -T` 核对会发现，按今天 `TrustedUserCAKeys` 冲突的办法报出来、不覆盖。
- **个人 pod 里的 sshd**（`docs/dev/MANAGED-LINUX.md`）是镜像里配的，不走这条路，要在镜像里单独加。
