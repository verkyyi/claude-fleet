# tokenman help

Tokenman runs **cloud scheduled and long tasks**: say in WorkBuddy what you need done (say, "an industry brief every morning at 8"), and it runs Claude or Codex for you in the cloud — it keeps running with your computer off — and sends the result to your WeChat. Find where to start by who you are.

## Use it from WorkBuddy (where most people start)

1. Among WorkBuddy's connectors, add "Tokenman 云端定时任务" (or a custom connector `https://tokenman.io/mcp`).
2. On the sign-in page that opens, **scan with WeChat**, then press Allow. A first WeChat sign-in opens a **7-day trial with 1 million tokens** by itself.
3. Back in WorkBuddy, say in one sentence what you want and when, e.g. "every weekday at 7:45, collect AI chip news and send it to my WeChat". It sets up the scheduled task for you.
4. Each run's result reaches your WeChat from the service account 「二四 活页」; follow it and pin it so the messages are not buried.

After the trial: the basic plan is ¥49 a month (4 million tokens) or ¥470 a year, and a ¥29 add-on gives 2 million more; buy them at [tokenman.io/app/me/plan](https://tokenman.io/app/me/plan) with WeChat Pay. Details under "Plans and tokens" in the [FAQ](faq.md); a task that did not run or a missing WeChat message, under "WorkBuddy and scheduled tasks" in [Troubleshooting](troubleshooting.md). Your tasks and their runs are at [tokenman.io/app/schedules](https://tokenman.io/app/schedules).

## Use it

| You are | Start here |
|---|---|
| **A member**: you got an invite | [From first sign-in to your first session](member/quickstart.md) · then [Everyday use](member/usage.md) |
| **An admin**: people, subscriptions and quota | [Invite people, connect subscriptions, see usage](hosted/quickstart.md) · then [Admin handbook](admin/index.md) |
| **Continuing on your phone or another computer** | [Connecting from a computer or phone](member/connect.md) |

A few words:

- **Session**: an AI (Claude or Codex) doing the work for you. It keeps going when your computer is off.
- **Task**: one thing you asked for. One session per task; you are told when it is done.
- **Device**: the machine a session actually runs on. You don't pick it — tokenman does.
- **Quota**: how much of the subscription is left in the 5-hour / 7-day windows. The admin sets each person's share.

Having trouble: [FAQ](faq.md) · [Troubleshooting](troubleshooting.md) · [When the view breaks](view-trouble.md)

## Self-host and develop

Want to run the whole thing on your own machines (entry, machines and subscriptions all yours)? This road is for self-hosting teams and developers: [Self-host · Quickstart](self-host/quickstart.md) · [Install and deploy](self-host/install.md) · [Security and isolation](security.md)

[Architecture blueprint](architecture.md): layers, request flows and trust boundaries.
