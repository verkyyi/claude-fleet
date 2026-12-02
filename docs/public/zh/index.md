# tokenman 帮助

Tokenman 是**云端定时任务 / 长任务**：在 WorkBuddy 里说一句要做的事（比如「每天早上 8 点给我出一份行业简报」），它在云端替你跑 Claude 或 Codex，电脑关机也照跑，结果推到你的微信。下面按你是谁找起点。

## 在 WorkBuddy 里用（大多数人从这里开始）

1. 在 WorkBuddy 的连接器里找到「Tokenman 云端定时任务」，添加（或添加自定义连接器 `https://tokenman.io/mcp`）。
2. 弹出的登录页用**微信扫码**登录，再点「允许」。第一次用微信登录会自动开通 **7 天试用，含 100 万 token**。
3. 回到 WorkBuddy，用一句话说要什么、什么时候跑，例如「每个工作日 7:45 整理 AI 芯片的新闻，发到我微信」。它会替你建好定时任务。
4. 每次运行的结果由服务号「二四 活页」推到你的微信；建议关注并置顶它，推送才不会被挤掉。

试用之后：基础套餐 ¥49/月（含 400 万 token）、年付 ¥470，额度不够可买加量包 ¥29 / 200 万 token；在 [tokenman.io/app/me/plan](https://tokenman.io/app/me/plan) 用微信支付扫码购买。详细见 [常见问题](faq.md) 的「套餐与额度」；任务没跑、没收到微信，见 [故障排查](troubleshooting.md) 的「WorkBuddy 和定时任务」。任务列表和运行记录在 [tokenman.io/app/schedules](https://tokenman.io/app/schedules)。

## 用起来

| 你是 | 从这里开始 |
|---|---|
| **成员**：收到一条邀请 | [第一次登录到第一个会话](member/quickstart.md) · 之后看 [日常使用](member/usage.md) |
| **管理员**：管人、订阅和额度 | [开号、接订阅、看用量](hosted/quickstart.md) · 之后看 [管理员手册](admin/index.md) |
| **想在手机或另一台电脑上接着用** | [电脑和手机上怎么连](member/connect.md) |

几个词：

- **会话**：一个替你干活的 AI（Claude 或 Codex）。关掉电脑它也照常做。
- **任务**：你交代的一件事。每件任务一个会话，做完会提醒你。
- **设备**：会话真正跑在哪台机器上。你不用挑，tokenman 替你安排。
- **额度**：订阅在 5 小时 / 7 天里还能用多少。管理员给每个人分。

遇到问题：[常见问题](faq.md) · [故障排查](troubleshooting.md) · [看台出问题时](view-trouble.md)

## 自托管与开发

想在自己的机器上部署一整套（入口、机器、订阅都自己管）？这一路给自托管团队和开发者：[自托管 · 快速开始](self-host/quickstart.md) · [安装与部署](self-host/install.md) · [安全与隔离](security.md)

[架构蓝图](architecture.md)：四层职责、请求流程与信任边界。
