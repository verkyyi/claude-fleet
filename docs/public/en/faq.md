# FAQ

Questions are written on this page only. The FAQ on the website's front page, the structured data for search engines and `llms.txt` are all generated from it; the questions marked for the site appear on the front page word for word.

## The basics

### How do I start? Do I need to apply?
<!-- faq: site -->
Not from WorkBuddy: add the connector "Tokenman 云端定时任务", sign in by scanning with WeChat and press Allow; the first time opens a 7-day trial (1 million tokens) by itself, and from then on one sentence in WorkBuddy sets up a scheduled task. Signing in on tokenman.io itself works the same way, with WeChat, email or GitHub: the first sign-in opens the same trial, with no review to wait for (one trial per WeChat, mailbox or GitHub account). Hosted teams and self-hosting still go by application or by installing it, see below.

### What does Tokenman do now?
It runs tasks for you in the cloud on a schedule: every day, every week or every hour (at most hourly). Each run opens a fresh Claude or Codex session that follows your instruction (up to an hour per run) and keeps going with your computer off; the result goes to your WeChat by default, and can also be kept as a private LivePage page. From WorkBuddy you can have it list, change, pause, resume or delete tasks, or run one right now.

## Plans and tokens

### How is it charged?
By tokens (input + output + cache writes, added up). The trial is 7 days with 1 million tokens; the basic plan is ¥49 a month with 4 million tokens a month; yearly is ¥470, 4 million a month for 12 months; an add-on is ¥29 for 2 million tokens, valid for 3 months, and needs a running plan.

### Where do I buy, and how do I pay?
Open [tokenman.io/app/me/plan](https://tokenman.io/app/me/plan) ("Me · Plan"), pick one and pay by scanning with WeChat Pay; the page updates once paid and the tokens are in at once. It also shows what is left, when the plan ends and your orders.

### What happens when the tokens run out? Am I charged by itself?
Never. When the tokens run out or the plan ends, scheduled tasks pause and stay as they are; after an add-on, a renewal or the next month's tokens, a paused task resumes on its next run — nothing to recreate. The service account tells you at 80% used, when they run out and 3 days before the plan ends.

### Do unused tokens expire?
Unused monthly tokens carry over while the plan keeps being renewed; an add-on's tokens last its 3 months.

### How many scheduled tasks can I have?
There are per-person limits: by default at most 10 scheduled tasks, 24 run slots and 30 starts a day, 1 running at a time; past them you get "schedule limit reached". Ask WorkBuddy to "list my scheduled tasks" to see your usage and limits.

### Invoices and refunds?
Handled by hand for now: leave a message on the service account 「二四 活页」 with the order number (in the orders list under "Me · Plan").

### How is it different from installing Claude Code myself?
<!-- faq: site -->
It is the same official Claude Code; tokenman sets up the machine, the skills and publishing, gives each task its own session, and keeps it running when you close your laptop.

### Can I use it without coding?
<!-- faq: site -->
Yes. Say what you want in plain words; changing code and opening pull requests is optional, and chatting, pages and documents work too.

### Do I need my own Claude subscription?
<!-- faq: site -->
Bringing your own is optional: use the subscription we provide, or connect your own Claude or ChatGPT subscription; either way you sign in with the subscription and need no API key.

### What is the difference between hosted and self-hosted?
<!-- faq: site -->
Hosted means we run a hub just for your company and you only connect subscriptions and invite colleagues; self-hosted means you install the same open-source software on your own machines, so the hub, the machines and the data stay with you.

### Where do my code and files live? Are they safe?
<!-- faq: site -->
They live on the machine that runs your sessions, in your own OS account that nobody else can read; subscription keys are kept by the hub and never enter a session, and actions are logged.

### Does it work offline?
Sessions need to reach Claude's or ChatGPT's service to work; a self-hosted single computer needs no hub, and no GitHub either.

### Is this an Anthropic product?
<!-- faq: site -->
No. tokenman is an independent open-source project (MIT) that runs the unmodified official Claude Code; Claude is a trademark of Anthropic.

## Using it

### How many sessions can one computer run?
There is no fixed limit by default: before a new session starts, tokenman checks how much memory is left and how busy the machine is, and a session that does not fit waits; running sessions are never touched. For a hard limit, set `FLEET_GLOBAL_MAX_SESSIONS` in the configuration.

### If I close the terminal, do my sessions keep running?
Yes. Sessions run on the machine, not in your terminal; type `fleet` again and everything is where you left it — you land on the session you looked at last (from any computer or phone), or on a new one if that session has been closed. `fleet quit` closes only the client.

### Can I use it without GitHub?
Yes. Sessions that only chat or make pages and documents do not need GitHub; to let a session change code in a repository and open pull requests, install `gh` and run `gh auth login`. GitHub only hosts the code and the pull requests — tasks and sessions live on the hub; what carries on and what waits when GitHub is unreachable is in [Troubleshooting](troubleshooting.md#when-github-is-unreachable).

### A session stopped on a question. What now?
It is most likely waiting for your answer (pick an option, approve an action). The ⌘P panel lists those sessions under "Waiting on you"; select one to see its question.

## Self-hosting

### What is the least I need to self-host?
One macOS or Linux computer, a Claude or ChatGPT subscription, and the `claude` or `codex` command line signed in once. One computer needs no hub; the [self-host quick start](self-host/quickstart.md) gets you to a first session in about ten minutes.

### When do I need my own hub?
When you want to connect several machines, invite colleagues, or watch sessions from the web console or a phone. The hub is one program on one port that stores its data in SQLite or Postgres; see [Install and deploy](self-host/install.md).

### Does a self-hosted hub show the website?
No. A self-hosted hub opens straight into the console; the website runs only on our own hub.

### How do I upgrade? Does it interrupt running sessions?
Machines and clients follow the stable release: `fleet update` catches up at once, and they catch up by themselves anyway. A switch replaces the programs and background services, never a running session.

### How do I find out what is broken?
Run `fleet doctor` first; what each line means and what to do when it is red is in [Troubleshooting](troubleshooting.md). To have someone else look, send the output of `fleet doctor --json` to your admin.
