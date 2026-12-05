# 长期开着的自动化工具：每周清理（`bin/fleet-tool-tidy.py`）

**为什么有它**：一台机器（mac-a，开机四周）内存压力到 warn，内存闸拦住了所有新会话、定时任务和 CI runner。
会话本身只占几 GB；占内存的是三样长期不关的工具——一个 CDP 端口上的自动化 Chrome（几十个标签页开了几周）、
一个桌面 IDE（Electron，跑了好几天，大半是压缩内存，`ps` 看不到）、某个会话的 playwright-mcp。
memguard 只管 fleet 自己的进程（这是它的边界，不改），这些工具没人管。

## 它是什么、不是什么

- **一台机器上、一个 GUI 登录的工具**，不是每个节点都有：没有配置文件就打印一行、退出 0，**什么都不写、什么都不碰**。
- 不在内存闸里，不在节点守护的表里。它以拥有这些工具的登录跑，由那个登录自己的 LaunchAgent 每周触发一次
  （`open -a` 重开应用要在这个登录的 GUI 会话里，守护降权起的进程不在那里）。
- Label 是 `local.tool-tidy`，不是 `com.claude-fleet.*`：fleet 的清扫只收自己命名空间里的启动项（MANAGED-NODE §14），
  这项是机器所有者自己装的，和那张期望表无关。

## 配置：`$FLEET_CONF_DIR/tool-tidy.json`（默认 `~/.config/claude-fleet/tool-tidy.json`）

```json
{
  "backup_dir": "~/chrome-tab-backups",
  "keep_backups": 8,
  "browsers": [
    {"name": "auto-browser", "port": 9222, "profile": "automation-profile",
     "avoid_weekdays": ["mon", "thu"],
     "busy_procs": ["fleet-task-run\\.sh .*auto-browser"],
     "busy_tasks": ["auto-browser"],
     "keep_min": 1}
  ],
  "apps": [
    {"name": "example-ide",
     "match": "ExampleIDE\\.app/Contents/MacOS/(Electron|ExampleIDE)( |$)",
     "min_age_days": 7, "min_mb": 6144,
     "ports": [4100], "window": "03:00-06:00",
     "busy_procs": ["ExampleIDE\\.app/Contents/MacOS/cli"],
     "start": ["/usr/bin/open", "-a", "/Applications/ExampleIDE.app", "--args", "--cli", "--remote-port", "4100"]}
  ],
  "report": {"match": "playwright-mcp|mcp-server-playwright|@playwright/mcp", "min_mb": 4096}
}
```

`busy_procs` / `busy_tasks` 的值按这台机器上用这个浏览器的定时任务的真实名字填；上面是写法示例。

| 键 | 意思 |
|---|---|
| `browsers[].port` | 要清的 CDP 端口。**只清清单里的端口**：同机别的 CDP 浏览器不在清单里就从不被访问。 |
| `browsers[].profile` | 端口上的浏览器主进程 argv 里必须含这段（`--user-data-dir`），否则跳过——端口被别的浏览器占了不误伤。 |
| `browsers[].keep_min` | 至少留几页（默认 1，最小 1）。 |
| `apps[].match` | 主进程的 ERE；匹配的进程里父进程不匹配的那个是主进程，正好一个才动。 |
| `apps[].min_age_days` / `min_mb` | 两条都过线才重启：运行天数、进程树的 RSS + 压缩内存（`top -l 1 -stats pid,cmprs`）。 |
| `apps[].window` | 只在这个本地时段里重启（`HH:MM-HH:MM`，可跨零点）。 |
| `apps[].quit` / `start` | 退出 / 启动的 argv。不写 `quit` = 给主进程 SIGTERM；不写 `start` = `open -a <bundle> --args <原来的参数>`。 |
| `avoid_weekdays` · `busy_procs` · `busy_tasks` · `ports` | 「正在用」的判断，见下。 |
| `report` | 只报告的一类：匹配的进程树过线就记一行，**从不发信号**。 |
| `backup_dir` · `keep_backups` · `log` | 标签页备份目录、每个端口留几份、日志（默认 `$FLEET_CONF_DIR/logs/tool-tidy.log`，留最后 500 行）。 |

## 一次运行做什么

**浏览器**（每个端口）：

1. 找主进程（argv 有 `--remote-debugging-port=<端口>`、没有 `--type=`）；没在跑、两个进程抢一个端口、profile 不符 ⇒ 跳过。
2. 「正在用」⇒ 跳过（下面）。
3. `GET /json/list`，只看 `type: page`；**先**把全部页（id · 标题 · URL）写进
   `<backup_dir>/<name>-<端口>-<时间>.json`。
4. 关「上一份备份里就有、现在还开着」的页（按 target id；Chrome 一个标签页一生一个 id）。上次之后新开的不动；
   没有上一份备份（第一次）只备份不关。全关会少于 `keep_min` 时，从 `/json/list` 最前面（最近用过的）留起。
5. 逐个 `GET /json/close/<id>`；**永远不退出浏览器**（登录态在里面）。旧备份每个端口只留 `keep_backups` 份。

**应用**（桌面 IDE）：运行 ≥ `min_age_days` 且进程树 ≥ `min_mb`，且在 `window` 里，且两次判断（隔 `recheck_secs`，
默认 10 秒）都不忙 ⇒ 退出 → 等进程树全没（`quit_wait` 60 秒，没退干净就**不**再起第二份，记一行）→ 启动 → 等新的主进程出来，
比对它的参数和原来的一样（不一样记 `ARGS DIFFER`）。

**报告**：`report.match` 的进程树（含它起的 Chrome）RSS + 压缩过线 ⇒ 日志里一行 `pid · 用户 · 大小 · session agent pid <n>`
（往上找最近的 `claude` / `codex` 进程）。不杀：杀了会打断那个会话。别的登录的进程，非 root 读到的压缩内存可能是 0，
报出的是「这个登录看得到的」大小。

每次运行（非 `--dry-run`）在日志追加**一行**摘要；`--dry-run` 只打印会做什么，不写备份、不写日志、不关页、不重启
（只读 `/json/list`）。

## 「正在用」怎么判断

任一条成立就跳过这一项，并写进摘要行（`skipped: <原因>`）：

- 今天是 `avoid_weekdays` 里的一天（用这个浏览器的定时任务跑的日子）；
- 有进程的命令行匹配 `busy_procs`（例：跑着的 `fleet-task-run.sh … auto-browser`、IDE 的 `cli`）；
- 节点守护登记表里 `busy_tasks` 的任务状态是 `running`（读 `/var/db/fleet-node/state.json`）。**这张表不一定读得到**：
  守护以服务账号 `_fleetnode` 跑时（MANAGED-NODE §22），`state.json` 是指向 `node/state.json` 的链接，那个目录
  0770、属主是服务账号，GUI 登录打开它得到 `Permission denied`。读不到（没有守护、没权限、不是 JSON）时
  **不当成「没在跑」**：这一项照常按其余三条判断，摘要行（`--dry-run` 也一样）末尾写
  `busy_tasks unjudged (<路径>: <原因>) — only busy_procs / port connections / avoid_weekdays checked`。
  所以在这种机器上，「任务正在用浏览器」要靠 `busy_procs`（任务进程的命令行）、CDP 端口上的连接和
  `avoid_weekdays`（任务跑的日子）来挡，配置时这三条要配全；
- 工具自己的监听端口上有 **ESTABLISHED** 连接——看的是工具这一侧的套接字（`lsof -a -p <它的进程> -iTCP -sTCP:ESTABLISHED`），
  所以连过来的是别的登录的会话也看得见，不需要 root。浏览器的 CDP 端口自动算在内。

**IDE 的剩余风险**：cli 调用是短连接 + 一个短命的 `cli` 进程；两次判断之间正好没有调用、而下一秒有人调，
判断不出来。所以它只在 `window`（建议 03:00–06:00）里重启，再加二次判断；被打断的那次 cli 调用会失败一次，
重试即可。这个风险写在这里，不靠代码消除。

## 装（机器所有者自己做，一次）

以拥有这些工具的 GUI 登录：

```sh
mkdir -p ~/.config/claude-fleet && $EDITOR ~/.config/claude-fleet/tool-tidy.json   # 按上面的样子写
python3 ~/.claude/fleet/bin/fleet-tool-tidy.py --dry-run                            # 看它会做什么
python3 ~/.claude/fleet/bin/fleet-tool-tidy.py plist > ~/Library/LaunchAgents/local.tool-tidy.plist
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/local.tool-tidy.plist       # 每周日 04:30
```

`plist` 写进启动项的是**调用它时用的路径**，不解析链接：经 `~/.claude/fleet` 或运行时的 `<root>/current`
调用，启动项就跟着这个链接走，发版后照样找得到脚本；别用带提交号的版本目录（`<root>/<sha>/bin/…`）调用它，
那个目录发版后会被清掉，启动项就失效了。相对路径按 shell 的 `$PWD`（链接形式）补全；`--config` 同理。

卸：`launchctl bootout gui/$(id -u)/local.tool-tidy`，删 plist 和配置文件。

## 测

`bin/fleet-tool-tidy-selftest.py`：假的 CDP 端点（127.0.0.1 临时端口）+ 假的进程表（`FLEET_TOOL_TIDY_PS` /
`_TOP` / `_LSOF` 指向的文件），退出 / 启动是改写假进程表的脚本；不碰真浏览器、不发信号。
