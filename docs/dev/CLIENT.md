# The client — keys for switching sessions

`fleet` on your own computer is the **client** (`bin/fleet-thin.py`):
one foreground Python loop and one connection to your home machine. The home
machine draws the panel, top bar and session. The old two-pane client was
removed in #3008; `--old` and `FLEET_CLIENT=shell` explain the retirement and
open the same current client. Configuration migration comments out old switches.
This page is the contract for moving between sessions from the keyboard
(issue #1903, EPIC #1906 C10) — from anywhere, without first putting the
keyboard on the list.

## One key + the panel (issue #3185, EPIC #3178 C7; issue #3328; T685)

fleet takes **one key** (操作者 2026-10-20, T685): **⌘P** on a Mac (iTerm2), and
on a phone or any terminal with no ⌘ the same panel as **F12** (one tap once it is
on Termius's extra-key row — T705, 操作者 2026-10-20 「Termius还应保留F12」) or
**⌃] p** (⌃], then p; always bound). In iTerm2 F12 stays the session's: the
`fleet` profile sends it as code 933, which the 看台 hands on as F12
(`fleet_keys.ITERM_PASS`) — on a Mac fleet still takes ⌘P alone. It
opens the panel: every session, and every action — the panel's own rows, picked
with ↑↓ ↵ or reached by typing a few of their words:

| Row | Does | Type |
|---|---|---|
| + 新会话 | the 「新会话」 box (T652, EPIC T651 C1): 仓库 ‹›, Agent ‹›, 开 — already chosen, so ↵ opens it; nothing is typed there, the first message is said in the session (and renames its row and record). A third cell 模型 ‹默认 · DeepSeek · DeepSeek Pro› shows only when the hub offers this person a model (task J7BN: `fleet-quick-dispatch.py grid`'s `models`, off `GET /v1/node/models` — a cn cluster listed and the person on `fleet.region_cn.people`; a client computer asks the same through client place's `action=models`, `fleet-client-place.sh --models`). 默认 = `do new` (go_new) byte for byte; a model is not go_new's: 开 runs `fleet-quick-dispatch.py send --blank --model <m>` → `fleet-task-record.sh dispatch --model` (the record first, as Claude) → the spawner asks the hub with `ccquota place --model` (never this machine's fallback), and the 看台 goes to the worker the hub names (`REMOTE <m> <worker_id>`). The `task` / `spawn` tools take the same optional `model` | words that hit no session |
| $ 命令行 | this machine's login shell in `$HOME`, no session and no hub (EPIC T651 C3); the panel again comes back | `回家` · `home` · `shell` |
| ⇄ 语言 / Language | the interface language | `语言` · `lang` |
| ✦ 消息 | the panel's FIRST row (T701): every message in the one book `$FLEET_CONF_DIR/logs/notices.ndjson` (7 days) — a top-line notice (T675), a session asking / stuck / done (`fleet_notify.py`), an alert appearing / healing (`fleet-alerts.sh`), a result nobody took (`fleet-orphan-reports.py`'s own book) — and the other machines' (the hub caches `notices_<fleet>` / `orphanrep_<fleet>`, union by id, the latest read mark of any machine); `bin/fleet_notice.py page`, grouped, ↵ the whole text, g its session, r mark read, f hand a result nobody took to the orchestrator; ` N` while some are unseen; the 看台's message row under its top line (`status-format[1]`, `fleet-topbar.py inbox`, a click opens the page) is there only while one is live; `fleet notices` prints the same on a device | `消息` · `message` · `notice` |
| ⏏ 退出 fleet | ends the connection, the sessions run on — after a y / n | `退出` · `quit` |

A session's Tab page offers enter, PR, rename, agent switch, open in web and
stop (resumable), with unavailable actions hidden or explained. The separate
shell entry remains. There is no zoom / fold row: a 看台 window has one pane.
The current panel's steps and row actions are in
[日常使用](../public/zh/member/usage.md#一个键总面板).

**The keys that went back to iTerm2 (T685; after issue #3328):** ⌘↓ ⌘↑ ⌘[ ⌘] ⌘N
⌘T ⌘K ⌘Q ⌘\ are no row of the `fleet` profile any more, so iTerm2 has its own
again — ⌘K clears, ⌘T opens a tab, ⌘N a window, ⌘Q quits iTerm2. ⌃\ goes to the
session (`send-keys`) and ⌃空格 to the terminal (F12 came back for the phone, T705). Their private codes stay
retired, never reused: a profile written before the update still sends one until
the next start rewrites it, and the 看台 catches it as a user key bound to
nothing — it does nothing (`fleet_keys.RETIRED`). After the update each login is
told once: 「fleet 只用 ⌘P（手机 F12 或 ⌃] p），其余都在面板里」 (`keys-notice-T685`).

Want an old key back, or a different one? One line in `fleet.conf`
(`~/.config/claude-fleet/fleet.conf`; `bin/fleet_keys.py` reads it) — a key you
name there is yours:

```
[client]                         # this computer's keys
FLEET_KEY_PANEL=cmd+p            # the panel's chord: cmd+' … · off = none
FLEET_KEYS_EXTRA="next=cmd+down prev=cmd+up back=cmd+[ fwd=cmd+] new=cmd+n quit=cmd+q home=cmd+\\"
[common]                         # the machine's keys for a phone
FLEET_KEY_PHONE="f12"            # beside ⌃] p (always): off = ⌃] p alone · ctrl+space f12
FLEET_KEYS_PHONE_EXTRA="ctrl+]n=next ctrl+]b=prev ctrl+]c=new ctrl+]q=quit"
```

An extra is `action=chord` (`chord=action` works too); actions are the switch
table's (next prev back fwd new dispatch quit home) and `shell`, the session's shell.
A chord is `+`-joined `cmd` · `ctrl` · `alt` · `shift` and one key (a character,
`down` `up` `left` `right`, `space`, `tab`, `return`, `esc`, `f1`…`f20`);
`ctrl+]x` is ⌃] then x. A ⌘ chord becomes a row of iTerm2's `fleet` profile
(written by the client at every start); any other chord is bound on the machine
as it is. The client hands its `FLEET_KEYS_EXTRA` to the machine at each attach
(the remote command's environment — an older machine ignores it), and the
machine keeps the union (`@fleet_view_keys_extra`), so a phone attaching with no
extras takes nothing from the Mac's. ⌃] ⌃] always sends one ⌃] on.

- Not iTerm2 (Ghostty, Terminal.app): a ⌘ chord never reaches the fleet — use
  F12 or ⌃] p.

Terminal 是 iTerm2 中的 tmux 面板，Web 是网页。两者均按 PIN、按最近更新时间排的普通任务（不另设待处理分组，进入 needs 即一次更新）、
折叠的「更多会话」排列；行内不显示会话 ID（只在 Tab 详情里）；不是人开的会话按 board 行的 `source`（agent / schedule / api，hub `boardSource` 一处判定：定时运行 > 节点 `@session_source` > 任务记录 via `api` / `编排` / 有父）各成折叠组，缺省即人的；旧父子关系和 EPIC 成员平铺，不显示树或成员计数。
每行只有一个固定状态位，优先级为 `!` 需要回答/批准、`◷` 待启动、`↻` 运行、
`⟳` Loop；普通静止行留空。详情保留原生观测和错误原因，失联行淡化，不能把空白
解释为已经停止。普通会话、「更多会话」和「已归档」各自按最近一轮对话活动时间倒序排列（含子会话的最近活动），新回复会将会话移到组内前方；PIN 保留置顶顺序。状态或心跳刷新本身不改变排序。旧节点尚未提供活动时间时，回退到原有的创建／结束时间。

Hub 看板的 `pending_start`、`running` 与可选 `loop` 是事实字段，显式 false
优先于旧状态推断。仅建立记录不算待启动；Loop 来自有效的重复计划，单次唤醒不算。
本地旧节点回退只把 working，或带有 bg/tool 原生等待事实的 looping，视为运行；
没有新字段时不凭 looping 名称猜 Loop。任务结果不盖过原生会话的新一轮运行。

「停下（可恢复）」直接调用现有 `worker_stop`，不再经过回收确认；保留文件和历史。
明确标为待启动且从未开过会话的任务，在操作页提供「取消启动」；Web 提供同名按钮，
`fleet close <任务短码>` 也可撤销该启动请求。操作前重新检查任务，若会话已经打开，
提示刷新后停止该会话，不自动改为强停。取消不依赖目标节点在线；
尚未覆盖全部未来唤醒，也不等于确认运行中的进程退出。
派发被拒时，记录显示「启动失败」和具体原因。未派发或启动失败、且 Hub 确认从未
取得执行绑定的记录，在 Terminal 的 Tab 操作页和 Web 任务页提供「重试启动」与
「删除请求」。重试沿用原任务编号、仓库、Agent 和内容；机器仍不可用时保留新原因，
不会自动反复启动。删除撤销请求，保留历史；已启动的会话须使用停止／继续操作。
空白会话显示「新会话」或 New session，第一句话后按原规则改名。

请求受理不表示远端已退出，失败须显示原因。Web 任务页只提供对话，旧任务
`?view=term` 打开同一任务的对话并提示；独立 Shell `/app/s/shell?view=term` 保留。

## 手动归档会话

Web 在会话列表每一行右侧点「归档」；打开「已归档」可查看并点「取消归档」。
Terminal 在会话面板选中一行，Tab →「归档」；展开「已归档」，Tab →「取消归档」恢复显示。
命令行也可用 `fleet archive <会话短码或名称>`、`fleet ls --archived` 和
`fleet unarchive <会话短码或名称>`；名称匹配多条时会拒绝，需改用精确短码。

归档会先停止会话，再从本人的主列表隐藏，Web 与 Terminal 从 Hub 同步；运行中会先询问确认。
它不改变自动回收策略，也不删除工作目录、对话历史或任务。
恢复、继续任务或再次发话成功后，会自动取消归档；只进入会话或查看历史不会。
Hub 收到归档之后的新对话活动或原生会话段，也会自动取消归档。warm、cold park、清理和心跳不算对话活动；归档自己的停止（以及任务停止、迁移）打断的那一轮也不算（会话窗口带 `@wrap_quiet` 时 Stop 不写 `@turn_activity_at`），否则停止落在归档之后，会话又被自动取消归档，要归档两次。
旧归档没有历史归档时间，升级时以当时为基线，只认此后的真实活动。
默认列表隐藏已归档会话，但搜索始终包含它们，命中行标注「已归档 / Archived」，无需先展开归档；
搜索先按匹配程度排序，同分按最后活跃倒序。
`fleet ls --all` 仍只包含未归档会话。归档记录不受普通历史列表的七天窗口限制。
打开归档会话仍可查看原对话；「取消归档」只恢复列表显示，不会启动或接回已停止的助手。

## 进不去的行与连接详情（task FQAR）

列表的行来自入口（hub），进入别的机器的会话却走本机到那台的常开连接
（`bin/fleet-peerlink.py`，状态在 `$FLEET_CONF_DIR/peerlink/state.json`）。两者不一致时，
Terminal 面板照实说：入口说那行还在跑，但本机到它那台（机器 · 登录）的连接是断开 /
正在连 / 正在核对登录，这一行就**变淡、去掉运行符号**（`!` 要你回答的照旧——回答走入口，
不走这条连接），选中时底行写「不可进入 · 正在重连 N 秒」，N 从连接断开时算起。本机本登录
的行从不受影响；连接管理者没在跑（`state.json` 超过 30 秒没更新）时不下这个判断。
↵ 照样能按：窗口等连接回来再落到那个会话。

入口本身不答时：最后一轮请求失败（`global/hub_why` 在）后 15 秒
（`FLEET_HUB_SESSIONS_STALE_FAIL`）别的机器的行就标「失联」；入口只是安静（长轮询挂着、
没人看时一分钟一轮）仍按 60 秒（`FLEET_HUB_SESSIONS_STALE`）。两处判断同一条规则：
`bin/fleet-status-lib.sh` 的 `fleet_status_hub_lost` 与 `bin/fleet_view.py` 的 `hub_lost_after`。

**连接详情**：选中一行按 Tab，操作页末尾的「连接」一块，一行一件事（窄窗格也读得下）：
机器 · 登录、位置（入口记的协调机 / 维护中，有才写）、路线（tailnet / 局域网 / 入口端口…）、
状态（已连上 · 自几点，或断开 · 多久）、往返毫秒、失败与检查超时次数、上次错误（有原因
分类时带上）与时间、本机进入这个会话和进入那台的耗时 p50 / p95 / 次数
（`$FLEET_CONF_DIR/logs/view-switch.ndjson`）、入口在线与否和多久前答过、入口看那台在线 /
失联与心跳。本机的行只写「本机会话，不经连接」。读法在 `bin/fleet_view_link.py`。

## 历史会话：查看、接回与撤销隐藏

网页的「更多会话」从会话 FID 取历史入口，不依赖另一份已结束列表的条数，也不按
循环使用的 scratch 名称猜会话。打开对话是只读；不会启动助手，已删除工作树也
不妨碍读取保留的原生记录。状态区分 `readable`（可读）、`resumable`（可尝试接回）、
`offline_unknown`（目前无法核实）、`missing_confirmed`（人工核验全部副本缺失）和
`never_started`（没有记录到原生段）。Hub 缓存仅供本人读取；管理员的 view-as 不能读对话。

「详情 → 接回」按同一 FID 恢复原生 SID。Codex 的迁移收据须同时匹配 FID、SID
和原生记录中的落点，恢复时携带原 CODEX_HOME。缺少原目录且没有可核验的精确版本，
明确拒绝自动恢复；不会偷偷开新对话。可读与可接回是两个不同条件。

一次性清理由操作者使用 `bin/fleet-history-hide.py <manifest.json>`，默认仅 dry-run；
`--apply` 才隐藏，`--undo --apply` 撤销。凭据只从 `FLEET_HUB_URL`、
`FLEET_HISTORY_ADMIN_TOKEN` 环境变量读取。清单是一个 owner+FID 对象，必须包含
`owner,id,seq,machine,login,checked_at`、`online:true,complete:true`，按段顺序列出全部
`natives`，并声明 `native_evidence:"absent_verified"`、`backups:"absent_verified"`、
`inputs:"empty_verified"`；`evidence` 指向操作者核验过所有落点、迁移/收尾备份和输入队列的
证据。核验须在五分钟内完成；离线、不完整、版本变化、活跃窗口或未完成任务均拒绝。
这份清单是人工核验声明，不是工具自动扫描出的证明。Hub 会另行查缓存和待办：解密该 owner 的 view 缓存，用其中的原生
`Session` 与 owner 范围内记录的原生 SID 精确归属 FID，旧 key 缓存也这样读取；不按
scratch 名称或更新时间猜归属。无关且可归属的缓存不阻挡，相关缓存、解密失败、缺失或
歧义映射均拒绝隐藏。dry-run 的结果不复用到 apply：事务内重新检查，缓存写入与隐藏
共用 owner 锁；之后到达的相关或无法归属的缓存使隐藏行重新显示。缓存不会因隐藏而清除。
隐藏与撤销都留审计，仅改变 Web 与 Terminal 共用看板的可见性，不删除任务、原生段、
对话、账号或端点。后续 FID 事件会使旧隐藏自动失效。

## 侧栏下线清单 — every sidebar job's new home (issue #3186, EPIC #3178 C8)

**Historical acceptance record, 2026-10-11.** The table and device drills below
describe the client at that time. Their status groups, parent/child rows, EPIC
counts and reap menu have since been replaced by the current rules above;
these historical screenshots are not acceptance evidence for the current UI.

The old client was removed in #3008 after every row below was ✅. One row per row of the EPIC page's 「侧栏的每一件去哪」
(17 rows covering the sidebar's 24 jobs — the 11 menu items share row 7), no more,
no fewer; a job found later gets a row here and a member issue. Evidence lives
under `$FLEET_CONF_DIR/fleets/fleet/epic/3178/evidence/3186/` (the evidence store
of the time, retired with #4898; never committed) — `panel` · `menus` · `rows` are the mac-c 看台's own
`fleet-quickopen.py view-panel | view-menu | view-rows` output. 「点头」 = 发起人
@dave 2026-10-11 确认方案（「需要你定的事」全部按建议）.

状态：✅ 有证据（17/17，2026-10-11 全绿）

| # | 当时侧栏做的 | 当时在面板里怎么做 | 历史证据 | 当时状态 |
|---|---|---|---|---|
| 1 | 一直看得见谁在干活、谁卡住 | ⌘P：分组 置顶 · 等你 · 在干活 · 等合并/等发版 · 刚落地 · 其他 · ▸已结束（#4225 按「该做什么」细分），组标题带个数；顶上一行只说**这个**会话（#3194 改了页上的「顶上一行写 N 个在等你」，同样点头） | `panel` · 真机（发起人 2026-10-11 真机演练：MacBook + iPhone 全过） | ✅ |
| 2 | 「N 个在问你」，点一下跳过去 | 「等你」组排在最上；系统通知（`fleet_notify.py`）点开直达 | `fleet-view-selftest.sh`（组序） · 真机（发起人 2026-10-11 真机演练：MacBook + iPhone 全过） | ✅ |
| 3 | 问题原话 | 「等你」那一行下面一行（status_msg / `@claude_needs_detail`） | `fleet-view-selftest.sh`（原话行） · 真机（发起人 2026-10-11 真机演练：MacBook + iPhone 全过） | ✅ |
| 4 | 按仓库分组、父子缩进、已结束折起来 | 按「你该做什么」分组；仓库只在 2 个以上时做行尾标签；子会话缩进；已结束折在最下 | `panel` · `rows`（`claude-fleet` / `no repo` 标签） | ✅ |
| 5 | 置顶 | 「置顶」组；Tab →「置顶」（本机的行；别的机器的行侧栏也不能置顶） | `menus`（Pin） · 真机（发起人 2026-10-11 真机演练：MacBook + iPhone 全过） | ✅ |
| 6 | 别的机器的会话、失联变灰 | 同样列出，行尾标机器；失联 / 过期：顶上整条红字 + 那几行「? 失联 N 分钟」，↵ 说进不去 | `panel`（mac-d 的行）· `fleet-view-hub-fresh-selftest.sh` · 真机（发起人 2026-10-11 真机演练：MacBook + iPhone 全过） | ✅ |
| 7 | 点一行出菜单：回答 · 发消息 · 改名 · 停 · 继续 · 唤醒 · 改回收方式 · 回收 · 换 Claude/Codex · 打开它的改动（「换账号」随 T550 退休：订阅由池子挑） | 选中按 Tab，同一份菜单（`ACTIONS`；`SIDEBAR_ACTIONS` 一一对照）；别的机器的行有 回答 · 发消息 · 改名 · 改回收方式 · 停 · 回收 · 恢复 | `menus` · `fleet-view-actions-selftest.sh` · 真机（发起人 2026-10-11 真机演练：MacBook + iPhone 全过） | ✅ |
| 8 | 改名、发消息、回答时在那一行下面问一句 | 面板底部问一句（↵ 交 · Esc 退），答完回到列表 | `fleet-view-actions-selftest.sh` · 真机（发起人 2026-10-11 真机演练：MacBook + iPhone 全过） | ✅ |
| 9 | 配置坏了「会坏·需重开」 | 那一行的 `✗ 会坏·需重开` 标签 | `fleet-view-selftest.sh`（cfg broken） | ✅ |
| 10 | 已落地的列表、点一下恢复 | 「已结束」组：还开着的之后列出窗口已回收的会话（同 `/fleet-history` 那份账，标「window reaped · ↵ restore」），↵ 或 Tab →「恢复」（#3286） | `rows-after` · `menu-reaped`（Restore） | ✅ |
| 11 | 新会话时问「开在哪台」「什么时候回收」 | 默认不问（家里那台、合并后回收）；事后 Tab →「改回收方式」；每次都问 = R4 有空再做 | 点头 · `menus`（Reap policy） | ✅ |
| 12 | 批次视图、「#N 没人在跑」重开 | EPIC 那一行行尾 k/N；重开 = R3 有空再做；没人在跑照样来通知 | 点头 · `rows`（21/22 · 9/12 …） | ✅ |
| 13 | 铃声、系统通知 | 照旧（`fleet_notify.py`，不靠侧栏） | 不随侧栏删 | ✅ |
| 14 | 上下文、模型、额度 | 照旧在顶上一行（`fleet-topbar.py`） | 不随侧栏删 | ✅ |
| 15 | 顶上一条消息提示、等账号开好 | 照旧（新客户端已有） | 不随侧栏删 | ✅ |
| 16 | 窄屏布局切换、放大、折叠、隐藏侧栏、⌂ | 不要了：新客户端全屏，面板 100 列以下自动全屏 | 点头 | ✅ |
| 17 | 「新任务」红行、管家的待答清单、管家行 | 已随「编排和管家改成插件」（#3111）拿掉，不归这批 | #3119 | ✅ |

**手机上要实测的**（EPIC 页「出处与未核实」，iPhone Termius）：

| 实测 | 结果 |
|---|---|
| Termius 附加键默认那排有哪些键 | 演练够用，具体是哪些键没记（发起人 2026-10-11 真机演练：MacBook + iPhone 全过） |
| ⌃空格（点 Ctrl 再点空格）能不能开面板 — 开不了就把 `FLEET_KEY_PHONE` 默认改成 `f12 ctrl+]p` | 可以（发起人 2026-10-11 真机演练：MacBook + iPhone 全过） |
| 按上面「设置一次」把 F12 放到第一排后，点一下能开 | 可以（发起人 2026-10-11 真机演练：MacBook + iPhone 全过） |
| 音量键能不能设成 F12 | 可以（发起人 2026-10-11 真机演练：MacBook + iPhone 全过） |
| ⌃\ 在面板里能按出（开 shell） | 可以（发起人 2026-10-11 真机演练：MacBook + iPhone 全过） |

**当时的真机演练**（MacBook iTerm2 一遍、iPhone Termius 一遍）：开面板（⌘P / ⌃空格 / F12）→ 派一件新任务 → 开 shell 并回来 → Tab 回收一个 → 回答一个 → 在别的机器上做一个 → 让列表过期看红字。每一步一张截图（当时进证据库，#4898 起附在 PR 里）。

全部 ✅ 后在 #3008 留「侧栏下线清单已全绿，可删」。

## How a ⌘ chord reaches the client

A terminal sends nothing for ⌘ — macOS keeps it. So the client installs an
**iTerm2 Dynamic Profile** named `fleet`
(`~/Library/Application Support/iTerm2/DynamicProfiles/fleet.json`,
`bin/fleet-iterm-profile.py`) whose Keyboard Map turns each chord into a
**private code**:

    ESC [ <code> ~        code 920 next · 921 prev · 922 back · 923 fwd ·
                               925 zoom · 927 quickopen · 928 new · 929 fold ·
                               931 quit · 932 dispatch
                      ⌘\ (home, EPIC T651 C3 — only when named, T685) sends
                      ⌃\'s own byte 0x1c instead: tmux drops a private code
                      while a popup is up

924 (⌘J), 926 (⌘/) and 930 (⌘K, issue #3185) are retired (issue #2362) and never reused: a profile
written before the update still sends them, and the conf catches both and does
nothing with them until the next start rewrites the profile without them. Since
T685 the profile writes only ⌘P (+ what FLEET_KEYS_EXTRA names): every other code
above is caught the same way and does nothing when an older profile sends it.

No terminal sends `ESC [ 92x ~` for a real key. `conf/tmux-view.conf` catches
each as `user-keys[<code>]` → `User<code>`, bound to the same body as the prefix
key. The one table is `bin/dash-keymap.sh --panel switch list` (action · ⌘ glyph
· iTerm2 key · code · prefix key); the conf, the full sheet and the profile are
all held to it by `bin/dash-keymap-selftest.sh` leg 10.

The profile **adds** a profile and changes none: every other setting comes from
its parent — the profile the window was in when it was written, else iTerm2's
default — and its Keyboard Map is the parent's own with the table's rows on top.
`fleet` wears it only while attached (`ESC ] 1337 ; SetProfile=fleet` before the
attach, the profile it came from after the detach), so outside the client
iTerm2 behaves as it always did.

- **Written** at every start of the client (`fleet-thin.py`: the panel + your
  extras) —
  so the install line and every update leave it current. Nothing is written off
  a Mac, or on a Mac with no iTerm2.
- **Removed** with `python3 ~/.claude/fleet/bin/fleet-iterm-profile.py remove`;
  `FLEET_ITERM_KEYS=0` in the environment removes it at the next start and keeps
  it away (the window then never switches profile).
- **Not iTerm2** (Terminal.app, Termius, ssh from elsewhere — no `ITERM_PROFILE`
  in the environment): the attach is the bare `exec tmux … attach` it always
  was, byte for byte; the prefix keys above do the same jobs.

## Popups draw opaque

The home machine draws the panel with its own background and a complete frame
(`fleet_view.py`, `fleet-quickopen.py`'s `Heal`). The client runs no local tmux.

## 复制 — a copy made in a session lands on your device (issues #1766, #2758)

Text you select in a session, and text the session copies for you (Claude Code's
own copy), goes into the clipboard of the device you are typing on — not the
machine the session runs on.

- **How it travels.** The node's tmux (`conf/tmux-attention.conf`) writes
  OSC 52. The home machine's view and the thin loop pass it to your terminal;
  the node enables `set-clipboard on` and passthrough.
- **Drag to select.** Press, drag, release: the release copies (tmux's
  `MouseDragEnd1Pane` → `copy-pipe-and-cancel`). Double-click copies a word. In
  copy-mode (prefix `[`), `y` and `↵` copy and close it. A session that takes the
  mouse itself (Claude Code's own selection) copies with its own OSC 52.
- **iTerm2** drops every OSC 52 unless *Settings → General → Selection →
  「Applications in terminal may access clipboard」* is on, which it is not by
  default. That setting is iTerm2-wide (there is no per-profile one), so the
  client turns it on ONCE at its start (`fleet-iterm-profile.py write`) and
  leaves a mark (`~/.config/claude-fleet/iterm-clipboard`); turn it off
  afterwards and it stays off — `fleet doctor`'s `clipboard` row then WARNs and
  says where it is.
- **A terminal that may not take it** — Termius, macOS Terminal, or one the
  client cannot name (`通用终端`) — gets one line on its own bar when it attaches:
  copy with the terminal itself (⌥-drag on a Mac, long-press on an iPad or a
  phone).

| Terminal | Select in a session → clipboard | Claude's copy |
|---|---|---|
| iTerm2 (Mac) | yes, once the permission is on (the client turns it on) | yes |
| Blink (iPad) | yes | yes |
| Termius (phone) | no OSC 52 — long-press to select with Termius itself | no |
| macOS Terminal | no OSC 52 — ⌥-drag to select with Terminal itself | no |

`bin/fleet-thin-notify-selftest.sh` checks the current connection; historical
clipboard coverage also verified: a
copy-mode copy, a real mouse drag typed into the outer terminal, a program's own
OSC 52 (raw and passthrough) and an outer terminal with no `Ms` of its own all
arrive as OSC 52; the iTerm2 permission's once-only rule; the doctor row.

## 和本地 Claude 的键 — the keys of a local Claude, the same here (issue #2760)

A key you press in a session does what it does in Claude Code run straight in
your terminal (EPIC #2756's yardstick: the same Claude Code version in iTerm2 on
your Mac). The few that do something else on purpose say so below.

- **Extended keys.** The node enables `extended-keys on` and CSI u encoding;
  Shift+Enter reaches a pane that requests extended keys. The thin loop forwards
  these bytes through its pty. `shift-enter-sends` exercises the node on an
  isolated socket.
- **⌥← ⌥→.** The iTerm2 profile makes left Option send Esc+, so word movement
  works like a local Claude session. `FLEET_KEYS_PARITY=0` keeps the parent
  profile's Option behavior.
- **Portable keys.** The view's keys are in `conf/tmux-view.conf`; a direct
  attach keeps the node's normal tmux keys.

| 键 | 本地 Claude | fleet | 说明 | 终端送的字节 |
|---|---|---|---|---|
| ⌃C | 打断 / 清空输入 | 一样 | | `03` |
| Esc | 打断正在做的 | 一样 | | `1b` |
| Esc Esc | 回到之前的一句 | 一样 | | `1b+1b` |
| ⇧↵ | 换行不发送 | 一样 | 扩展键（#2760 之前变成「发送」） | `1b5b31333b3275` · `1b5b32373b323b31337e` · `0a` |
| ⌥↵ / ⌃J | 换行不发送 | 一样 | | `1b0d` · `0a` |
| ⇧⇥ | 切换自动接受 / 计划模式 | 一样 | | `1b5b5a` · `1b5b393b3275` |
| ⌃R | 翻历史 | 一样 | | `12` |
| ⌃L | 清屏重画 | 一样 | | `0c` |
| ↑ ↓ | 上一句 / 下一句 | 一样 | | `1b5b41` · `1b5b42` |
| ⌥← ⌥→ | 按词移动光标 | 一样 | 左 ⌥ 当 Esc+（fleet 的 iTerm2 配置） | `1b1b5b44` · `1b1b5b43` · `1b62` · `1b66` · `1b5b313b3344` · `1b5b313b3343` |
| ⇥ | 补全路径 / 命令 | 一样 | | `09` |
| ⌃B | 把正在跑的命令放到后台 | 一样 | 看台的前缀是 ⌃]，⌃B 原样给会话 | `02` |
| ⌃V | 贴图 | 一样 | 客户端先把图送到会话那台机器（#2757，`fleet-thin-upload-selftest.py`） | |
| ⌘V 多行 | 粘贴多行文字 | 一样 | 括号粘贴原样到会话 | `1b5b3230307e6f6e650d74776f1b5b3230317e` |
| 拖文件 | 得到文件路径 | 一样 | 客户端先把文件送过去（#2757） | |
| 选中 / ⌘C | 复制到本机 | 一样 | 见上一节「复制」（#2758，`clipboard-osc52-selftest.sh`） | |
| ⌃D | 空输入时退出 | 有意不同 | 原样给会话；离开客户端用面板的「退出 fleet」 | `04` |
| ⌃\ | （本地没有用途） | 一样 | T685 起原样给会话；会话 shell 在 Tab 页、本机 shell 是面板的「$ 命令行」，要键在 FLEET_KEYS_EXTRA 配 | `1c` |
| ⌘K | iTerm2 清屏 | 一样 | #3185 起还给 iTerm2（默认只绑 ⌘P） | |
| ⌘T ⌘N ⌘Q | iTerm2 新标签 / 新窗口 / 退出 | 一样 | T685 起还给 iTerm2；新会话、退出 fleet 在面板里 | |

## 停放后继续说话

空闲会话停放后保留最后一屏，底部显示灰字「· 已停放 · 直接打字，回车即接回（约 2 秒）」；英文显示「· parked · just type — Enter resumes it (~2 s)」。窄终端按宽度换行。

切换到这个窗口只查看记录。直接输入，按回车后恢复同一对话，并把整句作为第一轮；输入未提交前不会接回。恢复启动失败时原句仍留在窗口，回车或 r 重试，n 开新对话并带上这句话。只有助手启动确认后才清除暂存的输入。

## Native 的 Claude 执行授权

1. 在原设备选择已冷停放的 Claude 任务。管理员兼任务所有者可从客户端进入接管设置，核对任务号、原节点、系统用户和会话编号后，点「只为这条任务开放申请」。单独管理时使用「入口设置 → Claude 原生会话执行授权」。此开关默认关闭，独立于 Codex。
2. 在原节点发起申请，核实目录和原生 ID 后，在本人 Hub 确认页或支持签名确认的 Fleet 客户端决定是否同意。客户端沿用本人的 Fleet 连接证书，每次只签署指定编号的一条申请。申请可保留 10 分钟，确认后有两分钟领取一次执行权。刷新页面不会产生新申请。
3. 执行授权最长 4 小时。只有原节点能交还。原进程退出前仍须保留独占，超时不代表已退出。若状态不明，先核对本次交接记录，切勿再次启动。
4. 本人确认只授予此任务的执行权。它不会触发 Claude 登录、切换订阅或启用按量计费。是否能够对话取决于节点执行组件及受支持的订阅通路。

## Native 接回冷停放的 Codex 会话

可在本人 Hub 确认页或通过兼容的 Fleet 客户端签署本次决定。客户端使用已有的个人 Fleet 连接证书，授权范围限于原节点、工作树和会话。遇到超时，先查询原交接编号。

此功能默认关闭。原节点需要兼容的 Native 启动组件。其他任务仍可用 Classic。

已有项目标签的冷停放会话（例如带编号的临时工作目录）也可以接回。设置刚保存时，Hub 还要等原节点下一次上报，核对项目标签与原会话编号。若暂时无法核实，等清单刷新再复查原任务即可，无需重新保存或唤醒 Classic。

如果你既是 Hub 管理员又是任务所有者，打开客户端给出的接管设置链接。用平时的 Hub 管理员身份登录后，会回到原任务的核对页。确认任务号、机器、登录名和原生会话相符，再点「只为这条任务开放申请」。Hub 自动查找 Fleet ID，已有其他任务时保留原设置。只打开页面不会修改设置，保存也不会启动会话。

若当前身份只具备普通成员权限，页面会提示需要管理员。设备已经连上 Fleet 并不代表浏览器有管理员权限。由独立管理员管理入口时，管理员仍可在「入口设置 → Codex 原生会话接管」中核对并保存任务的完整 Fleet ID。关闭新申请时在该页选「关」并保存。无需向终端或其他人提供浏览器登录信息。

1. 从支持交接的客户端选择原任务，查看原机器、项目目录和会话编号。只读查看不会申请执行权限。
2. 发起交接，打开客户端给出的 Hub 确认页。用任务所属的个人身份核对这次申请。十分钟内可以拒绝或确认，打开页面本身没有副作用。
3. 确认后两分钟内回到客户端启动。进入 Codex 后由本人发消息并处理工具审批。Hub 沿用原订阅策略，页面无需输入厂商账号。一次执行最长 4 小时，受设备授权期限限制。提前退出时撤销本次授权，不自动续期。
4. 离开前台可再接回同一进程。要交回 Classic，先等 Codex 空闲、退出前台，再正常停止。等客户端确认进程退出和 Hub 已收到退出回执，再唤醒 Classic。

遇到工作目录变化、对话已有执行者或交接结果不明时保留现场。先核对原节点和 [Hub 交接记录](NATIVE-HANDOFF.md)，避免重复启动。

## Where the state lives

The home keeps each view's registration under `$FLEET_CONF_DIR/remote-views/`.
`fleet_view.py` owns its history and panel state. Every switch uses
`fleet-view-go.sh`, preserving the view's current session identity across reconnects.
The local client keeps reconnect/version logs and its saved home connection;
there is no sidebar state, local stage server or warm connection pool.

The terminal's title is the 看台's: its session (never the fleet session) wears
`set-titles on` with `fleet · #{@view_title}` (`rv_thin_title`), and the top
line's run keeps the name it draws as that window's `@view_title`
(`fleet-topbar.py keep_title`, sanitized, ≤60 cells) — so a peer window says the
far session's name, a far 看台 (`*-via-*`) writes none, and the thin loop clears
the title (`OSC 0` empty) when it ends. `FLEET_VIEW_TITLE=0` turns both halves off.

## On a phone — the same road as the Mac (issues #3006, #1904)

A phone or an iPad has no client of its own. You **ssh** into something that has
`fleet` — your MacBook, or any of your machines — and type `fleet`. Over ssh
(`SSH_CONNECTION` set) plain `fleet` is the **thin loop** (`fleet --thin`,
bin/fleet-thin.py), the very one the Mac runs: one connection to your home
machine, and everything you see — the top line, the switcher, the other
machines' sessions — drawn there, in your own 看台. So the phone has none of the
old client's parts, and none of their faults.

- **ssh into the MacBook** (or any computer with the client): the loop there
  asks the hub for home and connects to it, as on the Mac itself.
- **ssh into a machine** (a managed one, `/var/db/fleet-node/machine.env`):
  that machine is home — `fleet-thin.py --local`, no hub asked, no ssh back to
  itself; the 看台 attaches right there, a child of the loop.
- **The machine the hub picks IS the one you ssh-ed into, as the same login**:
  `fleet-connect.py --argv` answers `local` too — no ssh to itself
  (`FLEET_CONNECT_SELF=ssh` keeps it, for a test of the route).
- `fleet <machine>` names the machine to connect to. `FLEET_CLIENT=shell fleet`
  explains that the old client was retired and starts the same thin loop.
- `fleet shell [<machine>] [--print]` (EPIC T651 C5, `bin/fleet-shell.py`) is
  the emergency way in: the home machine's login shell in `$HOME` with no 看台
  (`FLEET_NO_VIEW=1`), on the same `fleet-connect.py --argv` answer the loop
  uses. With the hub down it takes `--argv --offline` — the machine entered
  last (or named) and its remembered routes, never the relay; without a valid
  certificate only that machine's entry port (the device key, the keys file kept
  on the machine), else it says it cannot get in. `--print` prints the one ssh
  line for a phone's ssh app. It opens no client, takes no lease, writes no
  record (BREAK-IT `shell-hub-down`).

**Your address: no command = the 看台** (issue #3071, EPIC #3067 C5). On your
home machine's entry port (`ssh -p 22022 <login>@<name>.cf.example.com`, a key
added on the hub's key page) there is nothing to type: a connection with **no
command on a terminal** lands in your 看台 — the session you looked at last
from that key; ⌃] p opens the panel. A 看台 that ends with a code that is not
a leave (0 · 129) keeps the connection and drops you at the login shell with
`FLEET_NO_VIEW=1` and one line on how back (EPIC T651 C4).
**A command runs exactly as on port 22** — `ssh … ls`, sftp /
scp / rsync, and the thin client's own attach (it sends the same command it
always has); **no command and no terminal** (`ssh -T`) is your login shell. It
is the entry sshd's `ForceCommand`, `bin/fleet-entry.sh` — a dispatch run as
your login, never a limit; each arrival is one line in `logs/entry.ndjson`.

**手机：Termius 四样** (EPIC #3067). One app, no Tailscale, no computer:

1. Open the hub's key page on the phone — `<hub>/fleet/keys` (sign in once).
   The first time it asks for your address's name: lowercase letters, digits
   and `-`, 3–20 (the GitHub name is filled in); your address becomes
   `<name>.cf.example.com`.
2. In Termius: Keychain → **Generate key** (ED25519) → open it → **Copy public
   key**; paste that one line on the key page, give it a name (`iPhone`), **加上**.
   A private key pasted by mistake is refused and never kept.
3. In Termius: **New host** with the four things the page lists, each with a
   copy button — **地址** `<name>.cf.example.com` · **端口** your home's entry
   port as the page says (today 22122 for mac-c, 22123 for mac-d — the
   router's outside port, not always 22022) · **用户名** your login on the home
   machine · **钥匙** the one you just added. Connect: the first time Termius
   asks you to trust the host key — that is the home's entry port's own key.
4. You are in your 看台. Lost the phone? Open the key page anywhere and tap
   **撤掉** on its key: the home refuses it within seconds and cuts the
   connection it holds.

The key is an ordinary key of your login, the same as a computer's. Changing
home on the page changes the port when the new home sits behind the same router
(Termius: edit the port once) and Termius says the host key changed once —
`docs/MULTI-MACHINE-OPS.md` «从外面连进来».

**The keys: one, to open the panel** (issue #3185). A phone has no ⌘; the 看台
opens the panel on **F12** or **⌃] p** — `FLEET_KEY_PHONE`, above (F12 by default,
T705; ⌃] p always; T685 dropped ⌃空格 — write it there to have it back). Put `F12`
on Termius's extra-key row (Settings → Keyboard → extra keys) and one tap opens it. ⌃] ⌃] sends a
literal ⌃] to the session. Want a key per action? `FLEET_KEYS_PHONE_EXTRA` binds
the letters below (`bin/dash-keymap.sh --panel switch view` spells them):

| ⌃] then | Does |
|---|---|
| `p` | the panel: every session — all machines, every login of yours — and every action (default; ⌘P on the Mac) |
| `n` / `b` | the next / the previous session in that list (other machines' too) |
| `h` / `l` | back / forward in where you have been |
| `c` | a new session |
| `q` | 退出 fleet |
| `⌃]` | a literal ⌃] to the session (always) |

Narrower than 100 columns the list opens on **the whole screen**, and the top
line drops 剩余 · 模型 · effort (the session's key, its title and its machine
stay). In the list: type to filter, ↑↓ (⌃P / ⌃N) to move, ↵ to go, Esc to close.

**Termius (iPhone)**: ⌃ is the **Ctrl** key on the extra-key row above the
keyboard — tap it, then `]` (on the symbols page), then the letter. Copy works
by long-press (Termius takes no OSC 52 — see 复制 above); a session asking you
reaches the phone by the hub's push, not the terminal.
**Blink (iPad)**: with a hardware keyboard ⌃] is the chord itself (Caps Lock can
be Ctrl in Blink's keyboard settings); on screen, Blink's Ctrl key then `]`.
Blink takes OSC 52, so a copy in a session lands on the iPad.
*Which taps your own phone needs is confirmed in the C10 drill; the letters
above are what the 看台 binds.*

The old client's phone layout (`‹ i/n ›` taps and F1–F4, issue #1904) has
retired. Use the panel keys above on the current client.

## Stock ssh — `ssh fleet-<machine>`

For everything that speaks ssh but is not `fleet` — scp, rsync, git, an
editor's remote (VS Code, Zed, JetBrains), a script. After one `fleet login`,
`ssh fleet-<alias>` (and the bare `<alias>`, as before) reaches every machine
`fleet connect` reaches, by the same route.

**One stanza a machine, no address in it.** `~/.ssh/fleet-ssh-config` (the
file `~/.ssh/config` already Includes) holds, per machine:

```
Host fleet-<alias> <alias>
  ProxyCommand <python3> <install>/bin/fleet-connect.py --stdio <alias>
  User <your login on that machine>
  IdentityFile ~/.ssh/fleet-cert
  CertificateFile ~/.ssh/fleet-cert-cert.pub
  IdentitiesOnly yes
  HostKeyAlias fleet-<alias>            # fleet-<alias>-pod for a pod behind the door
  UserKnownHostsFile ~/.ssh/fleet-known-hosts ~/.ssh/known_hosts
  ServerAliveInterval 5
  ServerAliveCountMax 3
  SetEnv LC_FLEET_ENTRY=shell           # only where this ssh knows SetEnv (OpenSSH ≥ 7.8)
```

The route is chosen when ssh connects: `fleet-connect.py --stdio` runs the
chooser `fleet connect` runs (a `fleet route` pin, the remembered route
re-checked, else every route measured) and then carries the stream itself —
plain TCP on a direct route (lan · tailnet · entry · public), the hub's relay,
or for a pod behind the door the same `ssh -W` jump `fleet connect` builds.
A sleeping pod is knocked at through the door until its sshd answers (that
arrival is what wakes it): 「<机器> 在休眠，正在唤醒」 once on stderr, a knock every
`FLEET_CONNECT_WAKE_POLL` s for at most `FLEET_CONNECT_WAKE_SECS`. Nothing but
the tunnel's bytes reaches stdout. The certificate is renewed first when due
(quietly); one that is over and cannot be renewed is ONE stderr line and exit
1 — a ProxyCommand cannot scan, `fleet login` can. Each use is one `stdio` line
in connect.log.

**The file follows the hub's machines.** The stanzas are built on the client
from the route list (`fleet-connect.py stable_stanzas`), not from the hub's
per-route text, and written by `fleet-login.py` (the only writer; one rename;
`~/.ssh/config` keeps its one Include): at `fleet login`, at a renewal, and
whenever `fleet` / `fleet connect` / `--stdio` reads a route list with the
certificate and its machines are not the file's — a machine that joined an hour
ago has its name after the next `fleet`. A viewer token's list (the operator's:
every machine, nobody's login) never writes the file. The hub's own blocks stay
below, each under its route's name only (`fleet-<alias>-<route>` — one fixed
address, for a test of that route); the names a stanza answers to are taken off
them, so nothing binds `fleet-<alias>` to the first route any more. The renewal
`Match … exec` at the top covers every stanza's name. Every listed machine's
host keys are pinned into `~/.ssh/fleet-known-hosts` when the file is written,
so a first `ssh fleet-<alias>` asks nothing and `BatchMode` does not fail.

- **One identity for every sshd.** With `CertificateFile` + `IdentitiesOnly`,
  ssh offers the certificate, then the bare device key — nothing from an agent.
  A machine's system sshd takes the first; an entry port, the door and a pod
  (registered keys only, `MaxAuthTries 3`) take the second on try two.
  `fleet-connect-hostkey-selftest.sh` runs the stanza against a real sshd of
  each kind.
- **One host-key name per machine.** The stanza's own sshd is checked under
  `fleet-<alias>` — but under `fleet-<alias>-pod` for a pod behind the door: it
  answers with its own key on the door's road and on the relay, while the hub
  lists the DOOR's key under the pod's name (the jump's outer hop keeps checking
  that one under `fleet-<alias>`, as `fleet connect` always did).
- **A shell, not the 看台.** `SetEnv LC_FLEET_ENTRY=shell` makes an entry port
  and a pod open your login shell on a terminal with no command
  (`bin/fleet-entry.sh`); a command, scp and sftp run as always. A machine's
  system sshd does not read it: a managed machine gives a shell anyway, a
  self-hosted one whose shell profile starts `fleet` still does on that road —
  `ssh -t fleet-<alias> 'FLEET_NO_VIEW=1 exec $SHELL -l'`, or `fleet shell`.
  `fleet connect` is not changed by the line: on the relay road, where it hands
  ssh the bare alias, it says `SetEnv=LC_FLEET_ENTRY=view` itself.
- **By hand.** `fleet ssh-config [<machine>]` prints the renewal Match and the
  stanzas on stdout (one stderr line says what they need: this computer's
  `fleet` and one `fleet login`) for an ssh config kept elsewhere; it writes
  nothing.
- **The hub silent.** `--stdio` falls back as `fleet connect` does: the
  remembered route, then the file's own route blocks (no relay). A hub with no
  routes door, or a computer without `fleet-connect.py`, keeps the old file —
  the hub's blocks, the bare alias on the first route.

`fleet-connect-route-selftest.sh` 15 · `fleet-login-selftest.sh` X ·
`fleet-connect-hostkey-selftest.sh` 3 · BREAK-IT `ssh-alias-first-route`.

## A new session in one command — `fleet claude` / `fleet codex` (issue #2264)

`fleet claude [--node mac-a] [a first sentence…]` (or `fleet codex …`)
opens a HOME session on a fleet machine, then attaches the current client to it.
`fleet-home-session.sh` asks through `fleet-client-place.sh`; failures print the
hub's reason. The session runs in your home directory with no repo. `--here`
runs the agent on this computer through its credential proxy.

## 放到后台 and 退出 fleet — two different things (issue #2349)

Closing the terminal or choosing 「退出 fleet」 in the panel ends the local
connection; sessions keep running on their machines. The next `fleet` can
return to them. There is no resident client process to keep in the background.
`fleet quit` cleans up an old resident client left by an earlier version;
`fleet status` reports any such leftovers and the current identity.

## A session on this computer — `fleet run` (issue #2136)

`fleet claude|codex --here [args…]` is the same thing (issue #2264); `fleet run`
is its older spelling.

A computer with only the client runs no fleet, so a host's launchers never
apply here. `fleet run claude|codex [args…]` is the one way to open a Claude
Code or Codex session on it without a subscription credential in the session:

1. `FLEET_CRED_PROXY=1` in `fleet.conf` `[common]` (off ⇒ `fleet run` refuses,
   exit 3; nothing else changes);
2. `fleet run` starts the local proxy (`fleet-cred-proxy.sh ensure`), signs a
   worker assertion with this computer's node token (`node.env`, from the
   install's `fleet node join`) for its **client fleet** —
   `uuid5(NAMESPACE_URL, "fleet-client:" + sha256(token))`, which the hub
   derives the same way (`fleetid.ClientFleetID`) since no fleet row exists —
   and borrows an `fcp-h1.` pass (`fleet-session-cred.sh mint`). On a login
   whose credentials are separated (`credsep.json`) `node.env` is the store's,
   not its to read: the proxy hands over that sha256 alone
   (`fleet-cred-proxy.sh node-hash`) and the assertion is signed with it.
   The signing is `bin/fleet-run-assert.py`, shared with a person's own
   `claude` / `codex` typed at a managed login's shell (`bin/fleet-pool-run.sh`,
   wired by `shell/fleet-pool.zsh`): a shell is outside any session too, so on
   the central route its mint borrows the pass with the same assertion — and
   with no key to sign with it mints without one and, refused, runs the plain
   program after one line (BREAK-IT `cred-pool-run-central`). Claude Code's
   background sessions there mint through the same code — see «Claude Code's
   background sessions at a managed login's shell» below;
3. the agent talks to `127.0.0.1:<port>` with that pass; an untrusted computer
   (the default — `fleet-node-trust.sh status`) is routed **central**, so the
   real credential never leaves the cluster. At exit the pass is revoked.

`fleet cred-scan scan [--hashes FILE]`, run inside such a session, tries the
four routes to a credential (accounts files · `~/.codex/auth.json` · the
environment of the session and its ancestors · `node.env` → `POST
/v1/node/credentials`) plus the session's own directories and prints **counts
only**. `fleet-cred-scan.py hashes` on a host that holds the pool's credentials
prints their sha256 digests for `--hashes`, so a person's own login is told
apart from a pool credential. ⚠️ On a trusted host `④` is a real lease call —
pass `--no-hub` there.

## An ssh command on a managed login — `claude` / `codex` / `fleet` as typed

At a managed login's own shell the three words work: the `# >>> fleet-pool`
block of its `~/.zshrc` loads `shell/fleet-pool.zsh`, whose functions run
`bin/fleet-pool-run.sh` and `bin/fleet`. Given as an ssh **command** — `ssh
<login>@<node> 'claude -p "hi"'`, a line of a script, an editor's remote — they
were `zsh:1: command not found: claude`. A command arrives through the entry
port's ForceCommand, `bin/fleet-entry.sh`, which ends in `exec "$SHELL" -c
"$CMD"`: a non-interactive shell that does not read `~/.zshrc` (so no
function) on sshd's own `PATH` (so no `~/.local/bin`, where the programs are).
On a login whose `~/.zshenv` puts `~/.local/bin` on `PATH` the words were found
— as the plain programs: `claude -p` answered «Not logged in».

**Which road an ssh command takes decides what covers it:**

| the connection lands on | what runs the command | covered by |
|---|---|---|
| the **entry port** (`FLEET_ENTRY_PORT`, 22022: a person's pod, a managed machine reached through its entry) | the ForceCommand `bin/fleet-entry.sh`, then `$SHELL -c` | `bin/fleet-entry.sh` (`pool_road`), every release that has `bin/pool-shim` — nothing to switch on; sh, bash and zsh |
| the machine's **own sshd, port 22** (a managed Mac over the tailnet — where `fleet`'s own ssh and a stock `ssh <login>@<mac>` go) | sshd itself: `zsh -c '<command>'`, no fleet script in between | a block in the login's `~/.zshenv`, **off unless `FLEET_POOL_SSH=1`**, zsh only — «Port 22» below |

Without either: `ssh <login>@<mac> 'zsh -ic "claude -p …"'` works today on any
managed login — an interactive zsh reads `~/.zshrc`, so the functions are there.
It runs the login's whole interactive rc (its output lands in the command's),
which is why it is a stop-gap and not the mechanism.

`bin/fleet-entry.sh` puts the release's `bin/pool-shim` first on `PATH` for a
person's command and for nothing else (`pool_road`: one assignment — no process
started, no file written, nothing added to a dotfile). Its three programs —
`claude`, `codex`, `fleet` — hand the word to `bin/fleet-pool-run.sh`, and from
there it is what the function runs.

**After the shell's startup files, too.** zsh reads `~/.zshenv` before a `zsh
-c` command, bash reads `$BASH_ENV` (and `~/.bashrc` where it was built to under
sshd) — after the entry exported `PATH`. A line there that leads `PATH` with
`~/.local/bin` is the usual thing on a managed Mac, in two shapes (a one-line
`case "$PATH" in "$HOME/.local/bin"…) ;; *) export PATH="$HOME/.local/bin:$PATH"`,
and a block with `typeset -U path` / `path=("$HOME/.local/bin" "${path[@]}")`),
and it put the plain programs ahead of the shims again. No script of this
repository writes that file — `bin/fleet-login-bootstrap.sh` writes its
`~/.local/bin` line into the interactive rc file (issue #1191) — so the entry
does not look for a marker: for a shell that reads sh (by its name: sh, bash,
zsh, dash, ksh, ash, mksh) it heads the command with a few words of sh that put
the directory first again once those files have run, and take the entry's own
variable (`FLEET_ENTRY_SHIM`, the directory) back out of the environment. The
head sits on the command's own first line, so a line number in the shell's
message is the command's; `$0`, `$#`, a here-doc, a leading assignment or
comment behave as they did; the command and the agent never see the variable;
with `PATH` already led by the directory nothing is changed. The agent still
sees the login's own `PATH` (`~/.local/bin` first, no shim): the runner takes
the directory out wherever it stands. zsh and dash still replace themselves
with a command's last word, as they did; bash 3.2 (macOS's `/bin/bash` and
`/bin/sh`) does that for a lone simple command only, so under it `ssh … 'sleep
9'` now keeps its shell as the parent — as a compound command always did — and
a command killed by a signal comes back as 128+n.

- **the same rules.** Mint → run → revoke; `~/.fleet-pool-off`,
  `FLEET_SHELL_POOL=0`, an environment already wired (`FLEET_CRED_SID`, or
  `ANTHROPIC_BASE_URL` for `claude`) and a pod's bare agent (`bin/pod-agent/codex`)
  pass straight through, as at the prompt. There is no switch of its own: the
  login that turned the pool off at its shell has turned it off here;
- **the shim is never the program, and nothing it starts finds it.** The runner
  knows the directory by identity (`-ef` — whatever path named it, however many
  times): it is skipped in the search and leaves `PATH` before the agent runs,
  so the agent and everything it starts see the `PATH` the command had. No
  road runs the runner twice;
- **found off a bare `PATH`.** With no program on `PATH` the runner looks where
  the launchers look after it (`FLEET_TOOL_DIRS`: `~/.local/bin`, Homebrew's,
  `/usr/local/bin`), `PATH` itself left alone. So with the pool switched off
  the word is the plain program — not `command not found`;
- **`fleet`** follows the function: another `fleet` on `PATH` (or in those
  directories) runs; none ⇒ this install's `bin/fleet`; pool switched off ⇒
  `fleet: command not found`, 127, as without the shim;
- **a script's streams are its own.** argv, stdin, stdout and the exit status
  are the program's. The «共享订阅 · …» line is written only when stderr is a
  terminal (`ssh -t`, the prompt); off one, only a problem is said («没接上 …»),
  as words with no escape sequence. That holds at the prompt too: `claude -p …
  2>err.txt` no longer leaves the routine line in the file.

**Roads the entry leaves exactly as they were** (`PATH` byte for byte): the 看台
arriving as a command (`fleet-remote-view.sh`), the fleet's own programs called
by path (`bash .claude/fleet/bin/<script>` — the thin client, `fleet open` /
`show` / `move`, the peer link, `fleet-direct-attach.sh` — and the runtime's own
`bin/`), sftp, and a login shell asked for as a command (`FLEET_NO_VIEW=1 exec
"$SHELL" -l`, the thin client's and `fleet shell`'s). scp, rsync and git over
ssh are a person's commands: `PATH` gains the directory and nothing in them
names the three words. A login shell, a fleet session, cron, launchd and the
machine's own Terminal never come through the entry's command road at all. A
release without `bin/pool-shim` (an older tree under the same entry) behaves
as before.

**Why a directory on `PATH`, and why at the entry.** A block in `~/.zshenv`
is a second dotfile to own, read by every zsh the login starts (fleet
sessions' included) and by zsh alone — so it is not the entry road's
mechanism, and on port 22, where nothing else is read, it is behind a switch
and leaves at its first test everywhere but in a person's ssh command.
`zsh -ic` would run the person's whole
interactive rc for every command — slower, its output on a script's stdout,
its assumptions about a terminal — and again zsh alone. `PATH` is read the
same by sh, bash and zsh, costs nothing (the head is a `case` in the shell
that runs the command anyway — no process), and at the entry it reaches exactly
the logins the block reaches (the entry admits managed logins only) and
exactly the road that lacked the words.

### Port 22 — a managed Mac's own sshd (`FLEET_POOL_SSH=1`)

Off by default, zsh only, and for a login the node daemon manages only.

On a managed Mac the client's ssh goes over the tailnet to the machine's own
sshd: no ForceCommand, so `bin/fleet-entry.sh` never runs and everything above
is inert there. sshd runs the command as `zsh -c '<command>'`, and the one file
that shell reads is `~/.zshenv`. With the switch on, the conf pass of
`fleet-install-apply.sh` keeps **one marked block, last in `~/.zshenv`**
(`# >>> fleet-pool-ssh … >>>`) — last, because it has to run after any line
there that leads `PATH` with `~/.local/bin`:

```zsh
[[ -o interactive || -z ${SSH_CONNECTION-} || -z ${ZSH_EXECUTION_STRING-} || -n ${TMUX+1} || ! -r ~/.claude/fleet/shell/fleet-pool-ssh.zsh ]] || source ~/.claude/fleet/shell/fleet-pool-ssh.zsh
```

`~/.zshenv` is read by every zsh of the login — each fleet window, each tool
call of an agent, cron. All of those leave at that one test, with no file
opened: an interactive shell, no `SSH_CONNECTION`, no command string (a script,
a shell reading stdin), inside tmux. `shell/fleet-pool-ssh.zsh` decides the
rest, with builtins only (nothing is started or printed; options, parameters
and functions are what they were):

1. **Never in a fleet session or what one started** (`TMUX`,
   `FLEET_SESSION_WRAP`, `FLEET_CRED_SID`, `FLEET_WORKER_CRED`, `FLEET_SESSION`)
   **nor in a session's own shell** (`FLEET_SESSION_SHELL_WIN`): `PATH` there is
   the launcher's, `bin/session-shell` first. A tmux server started under an ssh
   connection keeps `SSH_CONNECTION` for life and hands it to every window —
   tmux's own `TMUX` is what tells those from a person's command.
2. **A pool-shim directory already on `PATH` goes back to the front** — the
   entry put it there, or this file did in a parent shell (a command that runs
   `zsh -c` itself, a script that does). Nothing is added.
3. **Otherwise the install's `bin/pool-shim` goes first**, unless: an agent the
   pool runner started (`FLEET_POOL_SID` — its own tools find the plain
   program, as on the entry road); the pool is off (`FLEET_SHELL_POOL=0`,
   `~/.fleet-pool-off`); the command is the fleet's own — the entry's rules
   (sftp, `fleet-remote-view.sh`, `.claude/fleet/bin/`, the release's own
   `bin/`, `FLEET_NO_VIEW=1 exec …`), a ForceCommand's `bin/fleet-entry.sh`, a
   `tmux` command (a terminal: its panes' shells read the login's rc, and a
   server it starts would keep the directory for every pane), and the PATH
   probe of `bin/fleet-deps-link.sh`.

From there the word is the shim and the runner, as on the entry road: the same
rules, the directory off `PATH` before the agent runs, a script's streams its
own. scp, rsync and git over ssh gain the directory and nothing else.

Turn it on for a login, as that login (one test login first):

```sh
bash ~/.claude/fleet/bin/fleet-conf.sh set-line FLEET_POOL_SSH FLEET_POOL_SSH=1
bash ~/.claude/fleet/bin/fleet-install-apply.sh --conf-only    # «pool: ~/.zshenv — claude / codex / fleet in an ssh command …»
tail -n 3 ~/.zshenv                                            # the block, last
```

and off again — `~/.zshenv` is then byte for byte what it was before the block
went in (a file the pass made is removed):

```sh
bash ~/.claude/fleet/bin/fleet-conf.sh set-line FLEET_POOL_SSH FLEET_POOL_SSH=0
bash ~/.claude/fleet/bin/fleet-install-apply.sh --conf-only    # «pool: ~/.zshenv block taken out …»
```

The pass (it also runs at every release) keeps the block last — lines a tool
appended after it move it back to the end — and in this release's words, and
takes it out when the switch is off or the login is released. `touch
~/.fleet-pool-off` needs no pass: it is read where the block runs.

Check it on the real road, from another computer, nothing run by hand in
between:

```sh
ssh <login>@<mac> 'command -v claude codex fleet'              # three paths under ~/.claude/fleet/bin/pool-shim
ssh <login>@<mac> 'claude -p "say hi"; echo "rc=$?"' 2>err.txt  # the answer, rc=0, err.txt empty
ssh <login>@<mac> 'fleet ls --json | head -c 200'               # this login's list
ssh <login>@<mac> 'FLEET_SHELL_POOL=0 claude --version'         # the plain program
```

What this road does not cover: a login whose shell is not zsh; a login shell
inside the command (`zsh -lc …` reads `~/.zprofile` after `~/.zshenv`, and a
line there that leads `PATH` wins); a command whose first word is `tmux`.
BREAK-IT `cred-pool-ssh-zshenv`; `bin/fleet-pool-ssh-selftest.sh`.

### What neither road does

- **A machine's own sshd (port 22) without the switch** has nothing in front of
  the command: the words are what the login's own files make them (the
  stop-gap above works).
- **A shell that does not read sh** (fish, csh, nushell …) gets the exported
  `PATH` alone: its own startup files have the last word on the order.
- **A function or alias named `claude` / `codex` / `fleet` in `~/.zshenv`**, or
  a command that itself changes `PATH` before it uses the word, is that
  login's own: the entry orders `PATH` once, before the command's first word.
- **The rest of `PATH` is still sshd's.** What the agent itself starts — `git`,
  `node`, `rg` from Homebrew — is found as that `PATH` finds it; the entry adds
  one directory, not the login's interactive `PATH`. A login that wants more on
  its commands sets it in `~/.zshenv`.
- **A command that names `.claude/fleet/bin/`** is taken for the fleet's own and
  gets no shim: `bash ~/.claude/fleet/bin/x.sh; claude -p hi` on one line is
  `command not found`, as before.

Check a node, as the login (the entry port, from another computer):

```sh
ssh -p <entry port> <login>@<node> 'command -v claude codex fleet; echo "$PATH"'   # three paths under …/bin/pool-shim; it leads PATH, whatever ~/.zshenv does
ssh -p <entry port> <login>@<node> 'claude -p "say hi"; echo "rc=$?"' 2>err.txt     # the answer, rc=0, err.txt empty
ssh -p <entry port> <login>@<node> 'FLEET_SHELL_POOL=0 claude --version'            # the plain program
```

The entry road: BREAK-IT `cred-pool-ssh-command`; `bin/fleet-entry-pool-selftest.sh` (the entry
itself, under sh / bash / zsh / dash — every road above, with and without the
shims, a `~/.zshenv` of both shapes and a `$BASH_ENV`), `bin/fleet-pool-run-selftest.sh` (the runner), and `command-pooled` in
`bin/entry-e2e-selftest.sh` (through a real sshd).

## Claude Code's background sessions at a managed login's shell

Off by default (`FLEET_POOL_LAUNCH`), and for a login the node daemon manages
only.

At such a login's shell a person's own `claude` already runs on the shared
subscriptions: `shell/fleet-pool.zsh` → `bin/fleet-pool-run.sh` mints a session
pass, runs `claude` as its child and revokes the pass when it exits. Claude
Code's background sessions — `claude --bg`, `claude agents`, the agent view —
are not that child. A detached background service hosts them, started from
Claude Code's own binary and outliving the shell, so they never see the
runner's pass («Not logged in»), or see one that is revoked when the command
that started the service exits.

Claude Code ≥ 2.1.208 starts every process it runs from its own binary through
the launcher named in `CLAUDE_CODE_PROCESS_WRAPPER` — read from the `env` block
of the **user** settings file only. `bin/fleet-pool-launch.sh` is that launcher:

- each process mints a pass **of its own**, held by its own pid
  (`FLEET_SESSION_WRAP=$$`; `exec` keeps the pid), so the proxy renews it while
  the process lives and it ends with the process — nothing to revoke. The mint
  and Claude's wiring are `bin/fleet-pool-lib.sh`'s, the runner's own; the
  worker assertion is always signed here (`bin/fleet-run-assert.py`), never a
  session's;
- in order: `~/.fleet-pool-off` or `FLEET_SHELL_POOL=0` → started as is · a
  re-exec of a process that already minted (`FLEET_POOL_LAUNCH_PID` is its own
  pid) keeps its pass · the terminal host (`--bg-pty-host`) gets none · a fleet
  session's or the runner's own process (their pass in the environment, no
  `FLEET_POOL_LAUNCH_PID`) passes through untouched · everything else mints —
  the background service (`daemon`) always, and every process it starts;
- it ends in `exec "$@"` on every road: argv, directory, stdin and the inherited
  environment untouched, nothing on stdout. The mint has `FLEET_POOL_LAUNCH_MS`
  (2200; 100–2600) — python3 runs it in a process group of its own and kills the
  group at the deadline, and a watchdog kills that python 300 ms later. A mint
  that fails or runs out of time starts the process without a pass and leaves
  one line in `$FLEET_CONF_DIR/logs/pool-launch.log` (no credential, no
  assertion, no argv). `FLEET_POOL_LAUNCH_TRACE=1` in the environment also logs
  each decision.

Turn it on for a login, as that login:

```sh
bash ~/.claude/fleet/bin/fleet-conf.sh set-line FLEET_POOL_LAUNCH FLEET_POOL_LAUNCH=1
bash ~/.claude/fleet/bin/fleet-install-apply.sh --conf-only
claude daemon stop --any     # a background service already running keeps its old start
```

The conf pass of `fleet-install-apply.sh` (it also runs at every release) writes
`env.CLAUDE_CODE_PROCESS_WRAPPER` into `~/.claude/settings.json` through
`bin/fleet-hooks-merge.py wrapper`: the launcher by the login's stable path,
`$HOME/.claude/fleet/bin/fleet-pool-launch.sh` — never a versioned directory,
which the next release moves away. A path Claude Code would split or refuse (a
space in `$HOME`) is written as a JSON array string, `["…"]`. A value the
person set — or their `processWrapper` key — is never touched; the fleet's own
value (remembered in `$FLEET_CONF_DIR/pool-launch.json`) is taken out again
when the switch is `0` or gone, `~/.fleet-pool-off` exists, or the login is no
longer managed. `settings.fleet-override.json` listing
`env.CLAUDE_CODE_PROCESS_WRAPPER` keeps the fleet's hands off altogether.

Check it: `claude daemon status` (and `/status`) show the launch command Claude
Code resolved — the launcher's path first; a background session then answers
instead of «Not logged in», and with `FLEET_POOL_LAUNCH_TRACE=1` the log has
one `minted` line per process. If Claude Code cannot run the launcher it
refuses to start the process: before a node goes back to a release from before
this launcher, set the switch to `0` and apply. BREAK-IT `cred-pool-bg-no-pass`;
`bin/fleet-pool-launch-selftest.sh`.

## Continuing a fleet session from a managed login's shell

A person at a managed login's shell can pick up one of that login's own fleet
sessions with the agent's own command, on the shared subscriptions:

```sh
codex fork <id>                   # a copy of the conversation, in the TUI
codex exec fork <id> "next step"  # the same, one prompt, no TUI
claude --resume <id>              # Claude Code; add --fork-session for a copy
```

`<id>` is the conversation's own id (a UUID — Codex shows it in `/status` and in
the list `codex resume` opens), and the conversation's record has to be in the
Codex home the shell uses.

Claude Code needs nothing more: its API takes the whole conversation in each
request. Codex resends **provider state** — response ids, encrypted reasoning —
that only the subscription it came from accepts, and the credential proxy (on
the central route, the hub) knows that origin **per worker**. So before it
mints, `bin/fleet-pool-run.sh` looks the id up:

- the line has `resume <id>` / `fork <id>`, also after `exec` or `e`, with
  options before, between and after — read as Codex reads it
  (`bin/fleet-pool-origin.py`; the agent's row in `bin/fleet_agent_adapter.py`
  says whether to look at all: `resume_worker`);
- `fleet_id.owner_of` finds the fleet ID whose conversation it is, in this
  login's own ID ledger; the worker is `<fleet uuid>/<fleet id>`, the fleet uuid
  from this login's one fleet (`fleets/<name>/identity`);
- the mint gets `--continues <worker id>` (`bin/fleet-session-cred.sh`): on the
  direct and relay routes the proxy files the shell's sid under that worker; on
  the central route the hub pass is borrowed with an assertion for that worker
  (`bin/fleet-run-assert.py --worker`), and if the hub will not take it the
  pass is borrowed as before.

The shell is then one more opening of that worker — the rule a reopened fleet
window already follows (BREAK-IT `cred-codex-reopen`); the routing rule itself
is unchanged. What follows from that:

- **nothing new is granted.** A login could always name a worker to its own
  proxy (`fleet-cred-proxy.sh mint --worker`). The tenant is still the peer uid
  of the socket on a node and the node's own person at the hub, so a worker id
  from another login finds none of its records; no answer names a subscription;
- the shell's pass is its own: exiting revokes that one, and the fleet
  session's credential stays good. Usage of the shell's turns is filed under
  the session's worker;
- the origin subscription paused, used up, removed or signed in again ⇒ the same
  409 a fleet window gets. A continuation never moves to another subscription;
- the lookup is one short `python3` start, only when the line carries a UUID,
  cut off at 2 s, and silent. Anything short of a clear answer — an id no fleet
  session of this login owns, no ledger, more than one fleet under this login —
  mints exactly as before.

What does not work this way:

- `codex resume --last`, the picker (`codex resume` with no id) and `/resume`
  inside the TUI: no id is on the command line when the pass is minted. Quit
  and start again with the id;
- a conversation whose history the proxy never recorded in full — it ran while
  capacity tracking was off, its early turns fell past the per-session
  reference cap, it carries an item shape the proxy cannot read, or it ran on
  the other route (central ↔ direct) — is refused with the same 409;
- `codex resume <id>` (not `fork`) while the fleet window is still open: two
  programs then append to one conversation record. The runner says so in one
  dim line and names `codex fork <id>`; it does not stop you.

BREAK-IT `cred-codex-shell-continue`; `bin/fleet-pool-run-selftest.sh`,
`bin/session-cred-selftest.sh` leg K, `bin/fleet-run-selftest.sh` leg J,
`bin/fleet-cred-capacity-selftest.py`
(`test_shell_opening_continues_its_worker_http`).

## 直连会话 — a login's own sessions, outside any fleet window, on the session list

A fleet session is a tmux window: the node's inventory lists it, the hub knows
it, `fleet ls` shows it on every machine. What a person runs **at a managed
login's own shell** is none of that — Claude Code's background sessions
(`claude --bg`, the agent view), a `claude` or `codex` typed in a terminal —
and was on no list: to get back to a background session on another machine you
ssh'd there and looked through `claude agents` yourself. They are **direct
sessions** now (`bin/fleet_direct_sessions.py`), listed and enterable, and
nothing else: no fleet verb acts on one.

**Off until a login turns it on.** `FLEET_DIRECT_SESSIONS` is `0` by default:
a login that never said otherwise reads no session of its own, never runs
`claude agents`, leaves no `codex` record and reports no row. Turn it on per
login, on the machine it is a login of:

```sh
bash ~/.claude/fleet/bin/fleet-conf.sh set-line FLEET_DIRECT_SESSIONS FLEET_DIRECT_SESSIONS=1
bash ~/.claude/fleet/bin/fleet-conf.sh drop-line FLEET_DIRECT_SESSIONS    # off again
```

(the environment wins over `fleet.conf`; the node reads the line on its
heartbeat's read — nothing is restarted). The switch is that login's side only: whatever it
says here, `fleet ls` lists the direct sessions **other** machines report,
`fleet open` goes into one on a machine that has it on, and the `fleet`
function at the shell is there. `fleet open` of a session on a machine whose
login has it off is refused there in one line that says how to turn it on
(`fleet-direct-attach.sh`, rc 6).

It is off by default because of what is **older than these rows**:

- **A hub older than them** relays the row (it relays any worker row) and
  cannot address it, but it counts it: one more in the machine's session number
  of `fleet_sessions` and in the admin overview's totals; a session with no id
  among the owner's, which a repo-authority change lists as a `legacy
  execution` blocker; and, while it has a turn running, one of the person's
  working sessions (their limit — a start can be queued behind it) and one whose
  usage the hub expects to hear (`usage silent`). Roll the hub first, then turn
  logins on.
- **A node agent older than them** drops the `direct` list: nothing is reported.
- **A client older than them** never sees one: its session cache keeps only rows
  with a `worker_id` (`fleet-hub-sessions.sh`), and `fleet ls`, the sidebar and
  ⌘P read that cache or the hub's board, which has no row without an id. Nothing
  is mis-drawn and nothing fails; the group 「直连会话」 is simply not there.

Known, on a hub that has them: the admin pages that list a machine's raw rows
(Machine detail, Usage › Sessions) show a direct row as one more session, under
its name; the MCP tool `fleet_sessions` returns it with no `worker_id`
(`sessions_list` / `session_get` do not carry it); and a live re-read of a
fleet (`fleet_status`, `fleet_list` with refresh) stores the windows alone, so
the row is gone from the hub's answer until the node's next heartbeat.

**`fleet` at the shell.** `shell/fleet-pool.zsh` (the `# >>> fleet-pool` block
of a managed login's `~/.zshrc`) defines `fleet` beside `claude` and `codex`: a
function that runs this install's `bin/fleet`. It steps aside whenever something
else answers — a `fleet` already on `PATH` (a client installed there, a fleet
session's own) is the one that runs — and with `~/.fleet-pool-off` or
`FLEET_SHELL_POOL=0` the word is what it was without the file. Given as an ssh
command the word is the same thing as a program, `bin/pool-shim/fleet` — «An
ssh command on a managed login» above.

**What is listed**, per login, read on the node's heartbeat
(`fleet_control.py` `workers`, the beat's read only):

| type | what | read from |
| --- | --- | --- |
| `background` | Claude Code's background sessions — running, blocked, done, stopped, failed | `claude agents --json --all` |
| `interactive` | a live `claude` in someone's terminal | the same list, less the fleet's own windows |
| `shell` | a `codex` typed at the shell | the record `bin/fleet-pool-run.sh` leaves in `$FLEET_CONF_DIR/direct/run-<pid>` (tool · pid · start · directory — no credential, no argument) while a pooled run lasts, removed at its exit, and by the reader once the runner is gone |

The fleet's own windows are `claude` processes too and Claude Code lists them as
interactive. They are left out by **process ancestry**: an interactive session
with a fleet session pane (any pane of this login's fleet servers except its
home / panel windows) among its ancestors is that window's. This holds whatever
the session's id is now — a `/clear`, a resume and a fork each mint a new one —
needs nothing from the session, and reads no other process's environment. When
the process table (`bin/fleet_ps.py`, the shared snapshot — never a scan of its
own) or a fleet's tmux cannot be read, **no** interactive session is listed: a
fleet window is never listed twice. Not listed: a `codex` run with the pool off
or on a pod's bare-agent road (no record is written there).

The read is bounded: `claude agents` is asked at most once in 45 s, for at most
2 s (its process group is killed), and whatever it said — nothing, garbage,
nothing in time — is kept for those 45 s; no `claude` on the machine asks
nothing. A failure lists no direct session and never fails the heartbeat. Of
the ended background sessions Claude Code still lists, the newest 10 are
carried (the rest is its own history: `claude agents --all`); 50 rows at most.

**The row.** It rides the inventory in a list of its own (`direct`, beside
`workers`); the node agent adds it to the rows it reports **without counting
it** — the heartbeat's session count, a node's cap and placement read the
count; what the hub counts off the rows themselves (a machine's sessions, a
person's working limit, the sessions whose usage it expects) leaves the marker
out — and an agent older than this drops the list.

```json
{"kind": "direct", "name": "nightly build", "state": "working", "agent": "claude",
 "park_na": true, "born": 1766500000,
 "direct": {"type": "background", "id": "ab12cd34", "state": "working", "cwd": "/w/app",
            "session_id": "<uuid>", "pid": 4242}}
```

`kind: direct` is the marker. There is no `worker_id`, no `identity` and no
window: the hub has nothing to address, so it can neither message, stop, park,
reap nor wake one; its session list (the console, ⌘P's panel) leaves a row with
no id out, the client's session cache skips a row with no `worker_id` (so the
sidebar and ⌘P never see one — on every client version), and a lease or a
repo's «legacy execution» is never a direct row. `state` is `working` (a turn
running) · `idle` · `done` · `exited` · `unknown` (a codex in a terminal) — never
a word the hub reads as asking: only a session really working keeps a person's
pod awake (it counts in the park census's `sessions_working`) and holds its
roll; Claude Code's own word (`blocked`, `failed`…) is in `direct.state`.

**`fleet ls`** prints them under the sessions, in a group of their own
(`fleet-hub-sessions.sh` writes every machine's to `global/direct_rows.json`;
this machine's own are read here):

```
直连会话 · 2 个（不在 fleet 窗口里：登录的后台会话和终端里开着的；fleet open <key> 进去）
名称           机器   Agent   类型  状态        目录     key
nightly build  mac-a  Claude  后台  在干活      /w/app   direct:mac-a/ab12cd34
at my shell    mac-b  Claude  终端  终端里开着  /w/site  direct:mac-b/10000000
```

An ended one (`done` / `exited`) shows with `--all`. `fleet ls --json` carries
them after the sessions, each with `kind: "direct"`, its `login` and the
`direct` object — a session row has no `kind` key, and with no direct session
the output is byte for byte what it was. `fleet show <key>` prints one.

**`fleet open <key>`** (`direct:<机器>/<id>`, `direct:<id>`, or a name no session
answers to) goes **into** a background session, on the machine that holds it:
`bin/fleet-direct-attach.sh <id>` there reads the session now, changes to its
directory and runs, through `bin/fleet-pool-run.sh` (so it stays on the shared
subscription), `claude attach <id>` — or `claude --resume <session id>` once it
has ended, refused when its directory is gone. This machine's: on this
terminal. Another's: over that machine's link (`fleet-peerlink.py exec --tty`,
as the session's login); from a client computer the verb runs on the home with a
terminal (`fleet-thin.py --run --tty`) when the key is a `direct:` one. No link
up ⇒ it says where to type the command instead. A session **open in a
terminal** is never taken over: the line says where it is (machine · tty ·
directory). A sleeping pod reports nothing, so its direct sessions are not
listed until it is woken the usual way (the door, a start); `fleet open` does
not wake one. Every other verb (`close`, `rename`, `reap`, `answer`, `archive`,
`continue`) refuses a `direct:` key before any write — stopping or renaming one
is Claude Code's own (`claude stop <id>`).

Check a node (with the switch on for the login):

```sh
python3 ~/.claude/fleet/bin/fleet_direct_sessions.py list --fresh   # this login's rows
bash ~/.claude/fleet/bin/fleet-direct-attach.sh <id> --print        # the command `fleet open` would run
```

The suite runs with it off whatever it inherited (`bin/run-selftests.sh`
exports `FLEET_DIRECT_SESSIONS=0`): the reader asks the host's own `claude`,
and a login that turned it on exports the key to its sessions — a worker
running the suite there would list that person's sessions beside every test's
fixtures. `bin/fleet-direct-sessions-selftest.sh` turns it on against a stand-in.

BREAK-IT `direct-session-unlisted`; `bin/fleet-direct-sessions-selftest.sh`.

## 常见问题 — 连不上 · 中文乱码 · 列表停住 · 会话结束了 · 额度在哪看 (issue #3216)

The `fleet-help` skill (`skills/fleet-help/SKILL.md`) answers from here; each
answer is a person's steps, the reasons live in the sections it points to.
`<入口>` is the hub's address — `FLEET_HUB_URL` in `fleet.conf`.

**连不上**
- 手机（Termius）：
  1. 打开钥匙页 `<入口>/fleet/keys`：那把钥匙还在（没被「撤掉」）、页上写的**端口**和
     Termius 里那台主机的端口一样——换过家端口会变（`docs/MULTI-MACHINE-OPS.md`
     «手动换家»）。
  2. 页上写「从外面连不上」：家机器的入口端口从外面够不着。在家机器上跑 `fleet doctor`，
     `public` 行说卡在哪（超时 · 被拒 · 钥匙不符 · 这台没有公网地址），或在同一页换一台当家。
  3. Termius 说**主机钥匙变了**：刚换过家就接受一次；没换过家先别接受，问运维。
  4. 家里宽带刚换了公网地址：地址最多 15 分钟跟上，等一会儿再连。
- Mac：`fleet` 说证书过期就 `fleet login`；`fleet doctor` 的 `fleet` 行写着版本、入口和证书。
- 还不行：把 `fleet doctor` 的输出交给运维。

**中文乱码**（中文画成 `_` 或方块）——连入口端口时手机没带 `LANG`。家机器的入口自 #3196
起自己补 UTF-8（BREAK-IT `entry-no-lang`），断开、重连一次即可。还乱：打开面板，选中会话，
Tab →「在它的目录开 shell」，打
`locale`，`LC_CTYPE` 不是 `…UTF-8` 就是家机器还没更新到那一版——`fleet doctor` 的
`install` 行看版本。

**列表停住**（⌘P 里别的机器的行不动、点进去进不去）——⌘P 第二行写「远端列表 N 没更新 ·
标「失联」的行可能已不在」时，是家机器取列表的身份断了（#3164）。在家机器上 `fleet doctor`
看哪一行红；在 Mac 上 `fleet login` 续证书、`fleet update` 跟上 stable。
只是某几行变淡、底行写「不可进入 · 正在重连」：入口没事，是本机到那台的连接断了——Tab 看「连接」
那块的状态与上次错误（«进不去的行与连接详情»），`fleet doctor` 的 `peerlink` 行同一份。

Claude 会话每次新建、恢复或 fork 时，显示名取当前窗口名，经 `--name` 传给 Claude Code；
重启恢复后，输入框底栏仍显示「会话名@主机」。显式指定的 `--name` / `-n` 优先，空名和
`resume-*` 占位名跳过，Codex 不传这个参数。更新不会重启正在运行的会话，下次恢复自然生效；
想立即给当前 Claude 会话补名字，可在该会话输入 `/rename <名>`。

**会话结束了**（`/exit`、⌃C、进程被杀）——窗口留在恢复页：↵ 用同一段对话续上 · r 新开 ·
q 回收（`docs/BREAK-IT.md` `session-exit`）。客户端说「会话已结束（mac-b）。fleet 可以恢复。」
时，下一次 `fleet` 就回到那个恢复页。关终端或面板里选「退出 fleet」只断开连接，会话照跑；
⌃D 原样交给会话，空输入时可能退出里面的程序（见「和本地 Claude 的键」）。

**额度和用量在哪看**——入口网页：`<入口>/quota`「我的额度」：每个订阅的 5 小时 / 7 天窗、
什么时候重置、是否用尽。`<入口>/usage`「我的用量」显示每天用了多少和个人预算。
个人节点按会话记录统计，共享云端任务按网关账本中的账号和任务编号归集。两者可同时使用。
用量包含输入、缓存写入和输出，缓存读取不重复计入。远端网关同步后才会显示新记录。看台顶行的
「剩余 N%」是**这个会话的上下文**还剩多少，不是额度（手机窄屏不显示它）。
Claude `/clear`、新会话、`/compact` 完成或恢复/接手后立即撤掉上一段读数；未有历史时灰显
「已清空」，有历史时灰显「剩余 ≈N%」。估算来自这台机器、这个模型最近 5 次 clear/startup
后首轮实测的中位数（本机配置目录 `ctx-baselines/`）；compact/resume 不加入新会话样本。
首轮真实 context 测量到达后去掉 ≈、恢复正常颜色。估算不参与自动交接判断；⌘P、`fleet ls`
和远端看台沿用同一状态，远端按现有 inventory/cache 刷新周期到达。发布列车切换 stable、
本机安装跟随后，既有 SessionStart hook 使用新脚本清掉旧展示；运行中的 mod 固定在启动时
的 release，不会随 stable 切换。完整的即时 end 处理和基线学习，从加载新版 mod 的新开会话
或重新启动后恢复的会话生效。旧 mod 的真实读数仍能替换占位，不会自动重开长期会话。
没有历史时要先完成一次 clear/startup 后的首轮才能学到基线。

会话列表收纳：个人 bundle 的 `session_list` 为 `{max_visible: 10, idle_hours: 24}`，
数量可选 5/10/15，小时可选 0/12/24/72（0 关闭）；Hub board 携带有效设置且纳入 ETag。
网页 `compactRows` 与终端 `compact_task_list` 共享策略测试夹具。PIN 保留顺序并计入额度；
当前、选中和需要处理的会话（包括子会话需要处理的整棵树）额外保留，不占普通近期会话名额；例如 11 个等你会话仍可与 10 个普通近期会话并列。
网页顶部只留一个「待处理 · N」计数，点开下一条；更多会话均可搜索。无 Turn 活动且未执行的普通会话超时收起，
已结束的会话同样按最近活动留在主列表，只有超过空闲时限或名额才进入「更多会话」，仍可查看历史和恢复。
运行中的会话仅可能因名额收起。收起不改变 board 生命周期、历史保留期限或停止策略。
列表样式：`session_list.layout` 为 `tree`（默认，不写即是）或 `flat`。层级时会话派出的子会话
缩进挂在开它的会话下（▸ 默认折叠）；平铺时每个会话各占一行、按自己的最近活动排序并各自参与名额与
空闲收起，行尾灰字「← 来自 <开它的会话标题>」；「定时任务」里同一定时任务的多次运行仍折叠在它那一行下，
PIN、API 派发、已归档与重复折叠照旧，网页会话详情的「派出的会话」和来源保留。网页设置页「列表样式」
或 `fleet config session-list 10 24 flat` 切换；未设置的人 board 字节与 ETag 不变。

最后活跃列：终端在 Agent 后、网页在标题后右对齐 5 格，使用与排序相同的树活动时间；本机旧节点缺少对话活动时间时使用窗口活动。
刚刚、N分、N时、昨天、周X、MM-DD 逐级显示，5 分钟内为正文色，其余灰色。归档行同样显示，调度父行取最近运行的活动时间。
终端不足 60 列、网页不足 480px 时隐藏该列；终端选中行底栏、网页悬浮或长按详情仍显示「最后活跃 N前」。
## 冷停放会话进入

电脑与手机看台、搜索和网页使用同一个会话 ID。冷停放没有窗口时会显示「正在唤醒」，
在原机器、原登录恢复停放页后进入。暂时无法恢复时，打开会话详情选择「恢复」；
`fleet doctor --park` 会列出缺窗的开放 ID 和缺失工作区。参见[进入协议与排查矩阵](SESSION-ENTRY.md)。
命令行同样：一台机器自己的 `fleet ls` 列出本机冷停放的会话，与别的机器看到的是同一行（同一个键和分组），
`fleet show / open <代号 | ID | 键>` 在本机也找得到它（[列表的来源](SESSION-ENTRY.md#列表的来源)）。
