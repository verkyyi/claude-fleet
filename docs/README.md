# 文档 · Docs

两处，按读者分（EPIC #3569，#3576 定）：

| 目录 | 写给谁 | 内容 |
|---|---|---|
| [`public/`](public/) | 用 fleet 的人：自托管团队、托管客户的管理员、成员 | 按读者分三路（[`public/zh/index.md`](public/zh/index.md)）：自托管 · 托管管理员 · 成员，各有一篇快速开始；安装部署、日常使用、管理员手册、问答、排障、安全逐篇补齐。中文先行，英文在 `public/en/`，缺的英文页构建时显示「准备中」 |
| [`dev/`](dev/) | 开发和维护 fleet 的人 | 设计、协议、运维手册、弄坏它的方式——下表 |

对外页面不链进 `dev/`；开发者文档直接看代码仓库。`bin/docs-build.sh` 把 `public/` 渲成静态 HTML（每页同时保留 `.md`），地址 `/docs/<读者>/<篇>` 与 `/en/docs/…`，`bin/docs-build-selftest.sh` 守着它。问答只写在 `public/<lang>/faq.md`（官网问答、FAQPage、llms.txt 由 `bin/docs-faq.py` 从它生成）；`public/zh/troubleshooting.md` 给 `fleet doctor` 的每一行一节，体检新加一行而页面没跟上时 `bin/docs-faq-selftest.sh` 会红，`bin/docs-build.sh --troubleshooting-skeleton` 打出缺的骨架。

## 开发文档（`dev/`）

- [HEALTH.md](dev/HEALTH.md) — 已登录用户健康页、启动计时与每分钟合成探测

**先读**

- [PRODUCT-DIRECTION.md](dev/PRODUCT-DIRECTION.md) — 产品方向与设计原则（后续设计的依据）
- [AGENT-ADAPTER.md](dev/AGENT-ADAPTER.md) — 两种 Agent 有什么不同：适配表每列为什么不同、Codex 独有部分、原生迁移边界
- [NATIVE-HANDOFF.md](dev/NATIVE-HANDOFF.md) — 冷会话的原生接续（Hub 可选能力）：在原节点、原工作树上续接一条已停放的任务
- [BIN-INVENTORY.md](dev/BIN-INVENTORY.md) — 程序归属汇总、静态调用方及待删候选
- [COMPONENTS.md](dev/COMPONENTS.md) — 组件类别与保留理由（核心 / 按需 / 移除 / 待定）
- [ARCHITECTURE.md](dev/ARCHITECTURE.md) — 整体设计
- [INSTALL.md](dev/INSTALL.md) — 安装 / 卸载步骤（CLAUDE.md 让 agent 照它装）
- [TERMS.md](dev/TERMS.md) — 术语表
- [BREAK-IT.md](dev/BREAK-IT.md) — 已知的每一种弄坏方式、后果、自愈与演练
- [CI.md](dev/CI.md) — 开 PR、列车、每晚各跑什么；唯一必过的「CI 结论」、每个检查的触发规则、怎么加一个

**会话与工具**

- [PRIVATE-PREVIEWS.md](dev/PRIVATE-PREVIEWS.md) — 私人实时开发预览、Unix socket 示例、部署与验证
- [FLEET-MCP.md](dev/FLEET-MCP.md) — 会话用的 `fleet` 工具服务
- [STATE.md](dev/STATE.md) — 窗口上的 Claude 状态怎么刷新
- [CLEANUP.md](dev/CLEANUP.md) · [REAP-SAFETY.md](dev/REAP-SAFETY.md) — 合并后的回收与回收安全
- [FLEET-ID.md](dev/FLEET-ID.md) — 一个窗口一个 ID：节点账本、短码与原生段
- [ID-SWITCH.md](dev/ID-SWITCH.md) — 切到「一个窗口一个 ID」：MacBook 会话照做的切换说明书（迁移 + 开关 + 回退）
- [WORKER.md](dev/WORKER.md) — 执行会话的规则背景与排障（流程由 SessionStart hook 给出）
- [TASK-LIST-DESIGN.md](dev/TASK-LIST-DESIGN.md) — Terminal / Web 任务列表设计与交互原型
- [Hub 任务完整调整方案](dev/HUB-TASK-IMPLEMENTATION-DESIGN.md) — 最终交互、唯一执行权、停止、迁移与验收。
- [HUB-TASK-SIMPLIFY.md](dev/HUB-TASK-SIMPLIFY.md) — Hub 任务与编排减法提案：原生协作、统一事件、可关闭的任务
- [TASK-ACCEPTANCE.md](dev/TASK-ACCEPTANCE.md) — 无 GitHub 任务控制：夹具验收与独立的 live 演练单
- [CODEX-AUTH-RECOVERY.md](dev/CODEX-AUTH-RECOVERY.md) — Codex 认证拒绝的恢复与验收
- [SESSION-TRANSFER.md](dev/SESSION-TRANSFER.md) — Claude / Codex 之间换手
- [CODEX-RUNTIME.md](dev/CODEX-RUNTIME.md) · [NATIVE-AGENT-BOUNDARY.md](dev/NATIVE-AGENT-BOUNDARY.md) — 已合进 AGENT-ADAPTER.md，只留指路
- [CODEX-AUTH-RECOVERY.md](dev/CODEX-AUTH-RECOVERY.md) — Codex 认证恢复与后续设计
- [AGENT-CONFIG.md](dev/AGENT-CONFIG.md) — agent 配置的团队 / 个人 / 本机三层
- [EMIT.md](dev/EMIT.md) — 会话事实外送

**客户端**

- [CLIENT.md](dev/CLIENT.md) — 客户端与按键
- [CLIENT-LOGS.md](dev/CLIENT-LOGS.md) — 客户端自己的日志
- [WEB-CHAT.md](dev/WEB-CHAT.md) — 浏览器里和会话对话（最小版）
- [WEB-TERMINAL.md](dev/WEB-TERMINAL.md) — 浏览器里打开自己的终端（中继、授权、视图）
- [LOCAL-AND-HUB.md](dev/LOCAL-AND-HUB.md) — 本机模式与联机模式

**入口与机器**

- [FLEET-HUB.md](dev/FLEET-HUB.md) — 入口（hub）
- [DOMESTIC-MODELS.md](dev/DOMESTIC-MODELS.md) — 国内模型直连：评估与实现路线（DeepSeek 已上线，P1–P3 待定）
- [MANAGED-NODE.md](dev/MANAGED-NODE.md) · [MANAGED-LINUX.md](dev/MANAGED-LINUX.md) — 托管机器（macOS / Linux）
- [DOOR-SIMPLIFY.md](dev/DOOR-SIMPLIFY.md) — 门简化方案（设计，待确认）
- [TASK-RUNNER.md](dev/TASK-RUNNER.md) — 外部用户的任务交给共享执行器（不叫醒个人 pod）
- [MATERIALS.md](dev/MATERIALS.md) — 快速物料台：一个组织的内部页面，场景包 + 三个出图模型 + 文案 + 按人记账；二期代码排版 + 渲染服务 + 对话改
- [TOKENMAN-RUNTIME.md](dev/TOKENMAN-RUNTIME.md) — 云端 Agent 运行配置、远程 MCP 授权、活页交付与灰度验收
- [INTERNAL-HUB-M5.md](dev/INTERNAL-HUB-M5.md) — 云端入口只跑任务（CCQUOTA_PROFILE=task），对话搬回内网第二个入口的步骤
- [HOST.md](dev/HOST.md) — 只跑会话的 Mac 怎么设
- [SHARED-MACHINE.md](dev/SHARED-MACHINE.md) — 一台机器一人一个登录
- [MULTI-MACHINE-OPS.md](dev/MULTI-MACHINE-OPS.md) — 多机运维手册
- [TOOL-TIDY.md](dev/TOOL-TIDY.md) — 机器上长期开着的自动化工具（自动化 Chrome、桌面 IDE）每周清理
- [MULTI-ACCOUNT.md](dev/MULTI-ACCOUNT.md) — 订阅由池子挑（凭据代理）
- [CRED-SEPARATE.md](dev/CRED-SEPARATE.md) · [CRED-RELAY.md](dev/CRED-RELAY.md) — 凭据隔离、凭据转发
- [CRED-GATEWAY.md](dev/CRED-GATEWAY.md) — 凭据网关：凭据与记账的边界、接口、声明、分步计划（P1）
- [CREDGATE-CUTOVER.md](dev/CREDGATE-CUTOVER.md) — 在用 hub 切远程核心的手册：顺序、命令、核对点、回退点、演练记录（P2a）

**记录与计划**

- [OSS-PACKAGING-PLAN.md](dev/OSS-PACKAGING-PLAN.md) — 开源打包计划（第三章是瘦身定案）
- [OSS-INVENTORY.md](dev/OSS-INVENTORY.md) — 仓库里的内部名字和地址 · 清单（`bin/oss-scan.sh`）
- [OSS-DRILL.md](dev/OSS-DRILL.md) — 外人照对外文档从零装一遍的演练单（自托管 · 托管管理员）
- [USAGE-EVIDENCE.md](dev/USAGE-EVIDENCE.md) — 使用实证

新文档放进上面两处之一，链接用相对路径；`bin/docs-links-selftest.sh` 在每个 PR 上读一遍所有链接。

- [报告监督委托：授权、读回与撤销](dev/REPORT-DELEGATION.md)

- [会话进入与冷停放排查矩阵](dev/SESSION-ENTRY.md)：跨机进入、消息唤醒、缺窗诊断与恢复边界。
