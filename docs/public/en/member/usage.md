# Everyday use

This page is about every day: one key opens the panel, where you open sessions, see how they are doing and answer their questions; and how to say when something is wrong. Connecting from a computer or phone has its own page: [Connecting from a computer or phone](connect.md). Using it for the first time, follow [Member · Quickstart](quickstart.md) to your first session.

Remember one sentence: **sessions run on tokenman's machines, not on your computer.** Close the terminal, shut the laptop, go offline — sessions keep working; come back, type `fleet`, and everything is as you left it — you land on the session you looked at last; if it has closed, ⌘P's list opens with the cursor on your most recently active session (Enter goes back to it), and only when you have no session on any machine is a new one opened (setting `FLEET_VIEW_LAND`: `panel` default · `last` straight back to the most recent · `new` a new one every time).

## Scheduled tasks, plans and tokens (WorkBuddy users)

### Cloud agents and remote MCP

Open [My account → Agent → MCP services](https://tokenman.io/app/me/agents?view=plugins). Activate your personal LivePage space with Tokenman or link an existing account and confirm the workspace. Exa search and Firecrawl web reading can work without keys. Third-party services receive your query when a tool runs. Review each provider and tool first.

1. Choose a built-in service, a marketplace preset or **Custom service**. Custom connections use public HTTPS on port 443 and Streamable HTTP. Keep query parameters and credentials out of the URL. Authorize in your browser.
2. Under **Cloud agents**, choose the tools, save a profile and preview it. Accounts with shared execution can run it now or schedule a run. Saving creates a new version. Active tasks and existing schedules keep their original version. To test a new profile schedule, choose **Save paused**, then **Run now**. Choose **Resume** to start scheduled runs.
3. In WorkBuddy, authorize Tokenman again and select the use or management permissions you need. Ask for a specific version, for example “Use daily@1 to find this week’s updates and save a private LivePage report.” Follow-ups use the same profile. Replace affected versions after disconnecting a service.

### Manage scheduled tasks
Just say it in WorkBuddy: "list my scheduled tasks", "change X to 9:00 every day", "pause / resume / delete X", "run X once now", "how did X's last run go". Every run is a new session that starts from the task's instruction, so write it in full (what to look at, where to find it, how long, nothing made up). Tasks and each run's result on the web: [tokenman.io/app/schedules](https://tokenman.io/app/schedules).

### How results arrive
On WeChat by default (service account 「二四 活页」); when WeChat cannot be reached, by email. Say "also keep it as a LivePage page" when setting it up and each result is also kept as a private LivePage page.

### Tokens and plans
"Me · Plan" at [tokenman.io/app/me/plan](https://tokenman.io/app/me/plan) shows the tokens left, when the plan ends and your orders; buy the basic plan or an add-on there with WeChat Pay. When the tokens run out or the plan ends, tasks pause and nothing is charged; once there are tokens again, the next run resumes by itself. Prices and rules: "Plans and tokens" in the [FAQ](../faq.md).

## One key: the panel

Everything starts from one key. The tables below are generated from tokenman's key configuration, so when a default key changes, this page follows:

<!-- docs-gen:keys -->
| Where | Press |
|---|---|
| iTerm2 on a Mac | `⌘P` |
| A phone (Termius) or another terminal | `F12` or `⌃] p` |

| Key | What it does |
|---|---|
| `↵` | go |
| `Tab` | act |
| `↑↓` | pick |
| — | type to filter |
| `?` | legend |
| `esc` | close |
| — | Rows of the panel (pick one, ↵ — or type its name): + New session · $ Shell (this machine's shell, in your home directory) · ⏏ Quit tokenman (sessions keep running) |
<!-- /docs-gen:keys -->

**The status line carries the brand, the session's name and the quota; messages get a row of their own.** The 看台's status line, at the bottom, shows tokenman's name (its o in clay) and the session's name 「tokenman · fix cache」 on its left, whatever its state — the session's state, number and question are the ⌘P panel's; on its right the change number (PR), the context left and the quota. It turns grey while the machine is out of reach or on the relay. Whatever tokenman has to tell you — a session asking you, stuck or done, an alert, a result nobody took, a passing notice (e.g. 「暂停开新：内存紧张」) — goes on a row **under** it, there only while something is unseen: the newest on the left, 「✦ 3 · ⌘P」 on the right. Every message goes by itself: an error (red ✖) and a result nobody took (yellow ✓) stay 30 seconds (or until you have seen them), a warning (yellow ▲) 6 seconds, a note (grey ∙) 3. Folded, it stays in ⌘P's ✦ Messages until you have seen it. Click the row, or open ⌘P's first row **✦ Messages** (or type 消息 / message in ⌘P), for all of them, grouped: ↵ reads one, g goes to its session, r marks it read, f hands a result nobody took to the orchestrator. Another home shows the same messages and count. `fleet notices` on your computer's command line prints them too.

The panel looks roughly like this (sample data). ↑↓ follows the visible order. Pinned sessions come first (no heading of their own), each with a ⇡ after its title; pin and unpin from the Tab page. Within each section, including pins and older sessions, the most recently completed agent turn comes first. Local, remote, pod and parked sessions share that order with the web console. Prompts, tool traffic, status redraws and parking do not advance the timestamp; sessions with no known completed turn follow dated ones. Refreshing preserves the selected session. A session asking you is never folded. The session ID is internal: the row does not show it, the Tab page does. A session opened by one of your sessions (its fleet tools) sits under the session that opened it, folded by default: the ▾ / ▸ before a title opens and folds them (→ opens, ← folds, ← on a child goes up a level and folds it; `g` jumps to the session that opened it; clicking ▸ works too; the panel remembers what you opened). Folded hides everything under it, a session asking you too; the ▸'s colour says what it holds — red when one asks you, the running colour when one runs, grey otherwise — and the (N) after the title counts the hidden ones, red too when one asks you. Search still finds hidden sessions, and the cursor landing on one opens the levels above it. Sessions with the same title opened by the same session show as one row, the newest, with ×N after the title and the most urgent state of them; ↵ opens the newest. When the opener has ended, the child is a row of its own and its bottom line says “From <title> (ended)” while it is selected. A session asking you never goes into “More sessions”. After “More sessions”, sessions opened by a schedule or a script sit in their own folded group per source, newest first: “Scheduled” (each run of a schedule), “Via API” (a script or the hub MCP calling with a token); a group heading's ▸ is coloured by the same rule. Inside “Scheduled” each schedule is one row (the heading counts schedules): its runs hang under it, newest first, folded by default — → / ← / clicking ▸ open and fold it as for sessions above. The row shows the schedule's name, the (N) runs while folded, then the last ended run's result and time, such as `✓ 20:00` (succeeded) or `✗ 20:00` (failed, cancelled or no result) — a time today, month-day before. Its status slot is its most urgent run's (asking you > running > about to start), and ↵ opens the newest run. Search finds each run directly; the web's “Needs attention” count includes them.

```text
  › Search sessions
  ✦ Messages
  + New session
  $ Shell
  ↻ Fix export timeout ⇡        Codex   web-app
  ⟳ Check service availability  Claude  ops
    ▾ Login page redesign       Claude  web-app
  !   ├   Copy for the hero ×2  Claude  web-app
  ↻   └   Screenshot tests      Codex   web-app
  ◷   Add API tests             Codex   api
    ▸ Upgrade dependencies (2)  Claude  web-app
  ▸ More sessions
  ⇄ Language / 语言
  ⏏ Quit tokenman (sessions keep running)
  ↵ go  Tab act  ↑↓ pick  ? legend  esc close
```

### Open a session

- **Open a new session**: pick “+ New session” and press Enter (at the top of the list, under Messages) to open the “New session” box: three items only — “Repo ‹›”, “Agent ‹›” and “Open ↵” — already chosen, with the cursor on “Open”, so another Enter opens it. To change one: ↑↓ or Tab moves between items, ←→ changes the repository or agent (“No repo” when you need none), and Enter on a value goes back to “Open”. The defaults: the repository of the session you are looking at (when it has none, the one you chose last time — “No repo” counts), and the agent that repository last opened with; `⌘N` opens this box directly, Enter then opens the session, Escape closes it. There is nothing to write — say what to do inside the session once it opens. On “Open” the new session's window is in front of you at once and takes typing straight away: the window lists the start step by step (each step ticked with its time, the ones to come with their usual time, and the usual total at the top); while the session still starts behind it, what you type is kept — a line you press Enter on is queued and sent the moment the session is up, an unsent line goes into its input box; if it cannot start, the reason is written in that window (Escape twice closes it). After your first message, the top bar, list row and task record use that message's first line as the title (up to 30 characters). This also applies to tasks addressed by short code; later messages do not rename it again.

- **Open a session on DeepSeek**: when your team has turned DeepSeek on for you, the “New session” box has one more item, “Model ‹Default›”. Pick “DeepSeek” or “DeepSeek Pro” with ←→ and press “Open”: tokenman places the session on a machine that can use DeepSeek (possibly not your usual one) and switches you to it once it is open; it keeps that model for its whole life. Leave it on “Default” and nothing changes. Without DeepSeek turned on, the item is not there.
- **Switch sessions**: type part of a title or ticket number, select a session with ↑↓, and press Enter.
- **The name on your terminal tab**: while the view is connected, the terminal's title is `fleet · <session name>` — the name the view's bar shows — and it follows every switch, a session on another machine too; quitting tokenman clears it. `FLEET_VIEW_TITLE=0` in `fleet.conf` turns it off.

The actions page, a question such as a rename, and the new-session box are whole pages: the list area is replaced, the top line names what it is about (the session, or “+ New session”), and below it one item a line — ↑↓ to pick, ↵ to run; there is no floating box. Escape goes back a level (from a rename to the actions page, then to the list), the list keeping its selection; another Escape closes the panel. Click to select a row, double-click to enter a session or open the new-session box; items on a page are clickable (click a repository or agent again for the next one, click “Open” to open).

The repository and agent chosen in the box are stored privately on this machine for this view, and come back the next time it opens. Resize keeps the selection, clamping scroll ranges only where necessary. At least 48 columns is recommended; narrower terminals show a notice and keep Tab and Escape working. Long content scrolls inside the page.


### Session states

The title counts open sessions and shows matched/total while searching. Folding and pinning do not change the total. Finished sessions whose window is still open count; folded-away ones do not. `+?` marks an unconfirmed remote count. Selection changes the background while status glyphs and name columns stay fixed. Ctrl+T still pins or unpins. The footer contains shortcuts, the optional legend and brief feedback.

The list initially shows **10 sessions**, including the current session and PIN. Ordinary sessions fold after **24 hours without Turn activity while not executing**. Current and pinned sessions remain visible; explicit pins may exceed the limit. Sessions asking you or failed stay in time order, outside the limit, and never fold. “More sessions (N)” includes the running count: → expands, ← collapses, and Enter toggles it. Search includes folded sessions. Folding only changes presentation: it never stops, parks or deletes a session; background resource policies operate independently.

In the web app, **Settings → Session list** offers 5 / 10 / 15 visible sessions and 12 hours / 24 hours / 3 days / Off. These preferences follow your account to web and terminal. You can also run `fleet config session-list 10 24`; the second number is hours, with `0` disabling age folding. New Turn activity competes for visible places again. Reordering pauses during interaction, and refreshing never closes an expanded More section.

Rows keep the same columns: status slot · short code such as `K3F9` · agent · title · repository. Narrow terminals hide the repository first, then the agent. **All status symbols share one fixed slot on the left**:

| Symbol | Meaning |
|---|---|
| `!` | Needs your answer or approval; open the session to respond |
| `◷` | A start request exists, with execution not yet confirmed |
| `↻` | Running |
| `⟳` | An observed recurring plan is active; a one-shot reminder is not a Loop |

When several apply, the first in this table wins; other facts remain in the selected row's details. Quiet rows leave the slot empty, without done, failed, idle or exited icons. Results and errors remain available in details. Press `?` for the legend. A reserved record without an accepted start request is not pending, and missing Loop observations from older nodes are not guessed from a state name.

Questions, native state, pull requests, machines and configuration notices appear in the footer or details. Search still finds linked ticket numbers such as `4539` or `#4539`. Lost rows are dimmed and described as unknown; an empty status slot does not prove execution stopped.

### What you can do with a session

Pick a row and press **Tab** for its actions page: Enter, Open PR when present, Rename, Switch agent, Open in web, and **Stop (resumable)**. Unavailable actions are hidden or explain why. A digit runs an action, `[` `]` change its target, and Escape returns to the same list selection. Older conversations keep their history and restore actions; an exited agent with a window still open uses Enter to reach its recovery page. Use `⌃T` or the footer action to pin a row.

When the current turn finishes, choose **Tab → Switch to Codex**. After a remote switch says “switch requested,” wait for the same row to show Codex, then enter the session and check that it accepts input. If the preflight reports that Codex could not read its configuration or sync macOS managed preferences, Fleet keeps the original session running. Try starting Codex separately on that machine. If it fails too, share the error with the machine administrator.

Background tasks can keep running after the main conversation replies. If the menu detects a running Claude shell command in a worktree, it keeps the session open. Wait for the background tasks to finish and try again. To keep an existing `/loop` in a worktree session, confirm the next wakeup in the source conversation and explicitly request that the handoff carry that loop. The menu does not migrate subagents.

Stop directly requests that the current session stop, without a reap confirmation or waiting for its PR to merge. The web task page's Stop and `fleet close` use the same stop entry point, preserving files and history. Failures are reported; acceptance does not prove the remote process has exited. For a task explicitly waiting to start that has never opened a session, choose Cancel start in the terminal action page or web page, or run `fleet close <task code>`. If a session has opened, refresh and stop that session. Cancellation does not require the target machine to be online; stopping does not yet cancel every future automatic wakeup.

After stopping is confirmed, choose Continue task and then the original agent, Claude or Codex. Use `fleet continue T123` in the CLI, or explicitly select `fleet continue T123 --agent codex`. Continuation keeps the same task and history. Retry an unconfirmed request with its original agent choice; it cannot be replaced by a different start. If user credentials are missing, the command provides the task’s web link. Opening history does not start a session.

You can do the same from the terminal with commands (`<session>` can be part of a name or a `#ticket`; when it is not clear which one you mean, it lists the candidates rather than guess):

```sh
fleet ls                       # my sessions: name · ticket · machine · left · state · PR · reap policy
fleet ls --all                 # ended ones too
fleet open login               # open the client and switch to this session
fleet answer login keep        # answer its question without going in
fleet close report             # request a stop; keep files and history
fleet continue T123 --agent codex  # explicitly continue the same task with Codex
fleet quit                     # quit fleet (see below)
```

## Pasting images and dropping files

In the desktop tokenman terminal, drop files or press `Ctrl+V` to paste a clipboard image. tokenman uploads them and inserts their remote paths automatically, including multiple files. Ordinary text paste works as before.

Output and resizing continue while tokenman prepares and uploads attachments. The top bar shows Preparing → Uploading (received bytes and total progress) → Confirming → Uploaded. Input is paused: text, Enter and further drops are discarded, never saved for later. `Ctrl+C` cancels only the upload and restores input without interrupting remote work. Success inserts the confirmed remote paths once, without pressing Enter. Failure, switching sessions or disconnecting inserts nothing; type again after input resumes.

Each operation allows 16 files: 10 MiB per image, 100 MiB per other file, and 100 MiB total. It times out after 120 seconds. If tokenman cannot verify the current session, attachments fail visibly while ordinary text input remains available.

### Sessions without a repository: your home base `~/home`

A session opened with “No repo” starts in your home base, `~/home`. It holds context, not code:

- `CLAUDE.md`: what this directory is for; every session here reads it. It is written once and is yours from then on; an upgrade never overwrites it.
- `REPOS.md`: the repositories your login hosts and where their code is, updated whenever one is added or removed. Do not edit it.
- `memory/`: what Claude remembers from sessions here; the next session without a repository reads it.
- `inbox/`, `projects/`, `wiki/`, `scratch/`: handoffs and loose material, material per piece of work, reference that spans them, throwaway.

A session on a repository does not read this `CLAUDE.md` or memory. A session without a repository opened before the upgrade keeps resuming in its old directory.

**It follows you to other machines.** The home base syncs through tokenman about every 10 minutes: memory and notes written on one machine reach your others, and a new or rebuilt machine gets the whole of it back on its first sync. `REPOS.md`, `scratch/` and each machine's own settings stay put. When two machines changed the same file, this machine keeps its copy and puts the other one beside it as `<file>.from-<machine>`, with a note in `inbox/`; merge them and delete the extra file. Anything that looks like a secret (a token, a private key, a password) is never synced, and the sync names the file; write where a secret lives, never its value. tokenman keeps one copy per person and deletes it with the account.

## Working in a code repository

For a task in a repository, the session changes **its own copy of the code** and touches nobody else's; when it is done it opens a pull request, merges it itself once the checks pass, and then tells you the result. Its row stays in place; read what changed on the PR.

You do not have to watch it. To change direction, open it and say so; to stop execution, use Stop. A question needing your answer is marked with `!`.

## Closing the computer, changing computers, watching on a phone

Sessions run on tokenman's machines: close the terminal, shut the laptop, switch to another computer or open it on a phone — it is the same set of sessions. How to connect, and how to come back after closing: [Connecting from a computer or phone](connect.md).

## Task records: T numbers

Everything you hand over on the + New session line is first written down by tokenman, numbered with a **T** (for example `T42`): your own words, which machine and which session it went to, and where it stands now.

- A task has this one number: it is yours, not a repository's. A task given a repository changes code and opens pull requests there — GitHub holds only the code and the pull requests, with no second ticket.
- The hub's **Sessions** page uses the same PIN, ordinary tasks and More sessions layout. Opening a row opens its web conversation; details keep the task description, native observations, PR and history. Task pages no longer offer a browser-terminal switch.
- Historical results remain in details, without a completed icon in the list. A missing session is not proof of completion; unknown observations are not proof of stopping. Failed reads preserve existing content and explain the problem; retrying a read does not start work.
- For native terminal interactions, open the task in iTerm2. The separate personal browser Shell remains available. Old task links containing `?view=term` open the same task's web conversation.
- Tell a colleague "the T42 thing" and they can find it by its code on the Sessions page.
- A task a session hands out for you runs that session's own agent unless it names one: a Claude session's tasks are Claude's, a Codex session's Codex's. A named agent ("do it with Codex") wins; a start no session asked for (a schedule, the command line, the web) uses the fleet default.

## Reaping: when a session closes

Parking releases an idle agent process while keeping its window, identity, conversation and worktree. Speaking resumes the same conversation. Reaping closes the window only after recording resumable history; the worktree stays.

Background resource policies are separate from your explicit Stop request. New tasks use the same ordinary idle/park default (`idle:2h`), regardless of creator, interface or agent. PIN only orders the list. A missing result no longer triggers reminders or automatic closure.

For Hub-controlled tasks, automatic cleanup only parks safely: the task binding, window, history and worktree remain, while an acknowledged park releases the native process and running capacity. Existing policies such as `keep` and `merged` are preserved without bulk migration. Keep prevents automatic archival, allows safe parking, and never prevents your Stop request. Legacy parked retention still requires resumable history before closing a window. Older wrappers that cannot park do not count as released capacity. Explicit test probes retain their dedicated policy; title words never make an ordinary task a probe.

Settings: `fleet.session.park_idle` **5m**, `park_idle_unattended` **5m** (the conservative cache-measurement fallback; **1m** is configurable), `park_presence` **15m**, and `fleet.session.reap_parked` **3d**. Sessions waiting for your reply use the same idle timer. Parking keeps their question in “Needs you” and removes them from Active; replying resumes the same conversation. `keep` permits parking and prevents automatic closure. Claude and Codex background holds expire after `FLEET_BG_STALE_SECS` (**6h** by default) without transcript, output-file or activity progress; new progress resets the timer. Memory pressure may park earlier. Watched windows, drafts, active turns, open choice dialogs and background work hold parking. `fleet doctor --park` lists each window's origin, park/reap rule, next UTC deadline and hold reason. Probe timeouts name the stage (Claude inbox unclaimed/handler, background check, or relay); `delivery_uncertain:<id>` identifies a legacy delivery without a confirmed receipt, even when the composer is empty.

The window's explanation line says why parking is held: someone is looking, a draft is in the input box, background work is running, a choice dialog is open, or an older wrapper cannot park. Doctor carries the same reason instead of promising a parking time that a protection condition has blocked.

Ask the session to change its automatic reap policy; the simplified Tab page no longer lists Reap policy. An existing keep remains effective, including after a historical result.

## Quota and usage

The line at the top of the panel is only about the session you are looking at: how much context is left and which model it uses (for example `62% left · Opus 5.5 · high`). Grey means the reading is more than 5 minutes old.

When the context is nearly full, a repository task's session hands itself off to a new session that carries on; in a blank session you can just say "hand off".

### A limit on sessions working at once

When the admin turns this limit on, the sessions you have **working at once** (running a turn) are capped, counted across all your machines; sessions that are open but idle do not count. The default is 2 on a trial and 4 on a paid plan, and the admin can set yours by hand.

Opening a new session at the limit (⌘P, a session dispatching a task, a scheduled task) does not fail: it queues, you see 「排队中（第 N 个）」 (queued, number N), and it starts by itself when one of your sessions finishes. Talking to a session that is already open is not affected.

## Optional: your own keys for common actions

tokenman uses one key, ⌘P (phone: `F12` or `⌃] p`); everything else is in the panel: New session, Shell and Quit tokenman are rows of it — pick one and press ↵, or type a few letters ("shell", "quit") to land on it; quitting asks first. ⌘K (clear), ⌘T (new tab), ⌘N (new window) and ⌘Q (quit) are iTerm2's again. If you are used to the old shortcuts, add them back in `~/.config/claude-fleet/fleet.conf` on your own computer:

```ini
[client]
FLEET_KEYS_EXTRA="next=cmd+down prev=cmd+up new=cmd+n"
[common]
FLEET_KEYS_PHONE_EXTRA="ctrl+]n=next ctrl+]b=prev"
```

The actions you can set (this table is generated too):

<!-- docs-gen:keys-extra -->
| Name | What it does | On a Mac (⌘) | On a phone (⌃] then) |
|---|---|---|---|
| `next` | the next session; the right pane follows at once | `⌘↓` | `⌃] n` |
| `prev` | the previous session | `⌘↑` | `⌃] b` |
| `back` | back through the sessions you were on (no task list: the machine before) | `⌘[` | `⌃] h` |
| `fwd` | forward again | `⌘]` | `⌃] l` |
| `new` | new session: straight to the “New session” box — the repo of the session you are looking at (else the last one used), the agent that repo last used; Enter opens | `⌘N` | `⌃] c` |
| `dispatch` | dispatch: a title + a repo (the last one used) + optionally Codex, ↵ files it and starts its worker; from any window, no model on the way | `⌘T` | `⌃] t` |
| `quit` | quit this client connection; sessions keep running on their machines; type fleet to open it again | `⌘Q` | `⌃] q` |
| `home` | From any screen: the home machine's command line ($HOME), no session or hub needed; again to come back | `⌘\` or `⌃\` | — |
<!-- /docs-gen:keys-extra -->

Without iTerm2 (for example Ghostty, or the system's own Terminal) ⌘ keys never reach tokenman; open the panel with `F12` or `⌃] p` (⌃], then p). In iTerm2, F12 does not open the panel: it stays the session's.

## Saying something is wrong

- **Cannot connect, will not open**: first see [Troubleshooting](../troubleshooting.md). When you need someone to look, type `fleet doctor --json` in the terminal and send the output to your admin.
- **Common questions**: [FAQ](../faq.md).

A managed conversation without a repository can also switch to Codex from the list menu. Finish its current turn first. For native scheduled tasks, the panel asks the source to verify its current tasks and prepare handoff notes before switching. The source keeps running during preparation; missing sign-in, folder trust or task details are explained. Session-only patrols and one-shot reminders keep their own timing and expiry, and deleted tasks stay deleted. A durable Claude reminder in the project moves too: the source deletes it with its own scheduler only after tokenman has saved an inactive copy, and the copy goes live once the source has exited — so the reminder arrives once, on time, in the switched conversation. If the source cannot do that itself (for example it is out of quota), the switch takes the reminder only while no other Claude could be rewriting that project's task list; otherwise it explains which process is in the way and the original conversation and reminders keep running. You do not need to find or export JSON. A trusted node fills a missing HOME trust entry while respecting explicit distrust and pre-trust opt-out. Unsent input remains a draft.

For accepted remote tasks, tokenman verifies the selected agent before delivering the first input. If launch verification fails or the connection loses its receipt, tokenman keeps the task for recovery instead of choosing another agent or starting it again. A resume keeps the original conversation. An explicit agent switch starts a new attempt only after the source has stopped; an uncertain switch needs recovery before another attempt.

## Webchat connections

When you open a session, the page first checks whether sending is available. You can draft while it checks or reconnects, then send after it recovers; drafts are never sent automatically. A read-only sign-in or an older session without web continuation remains read-only, with an explanation on the page.

Webchat goes through the hub to your home node. The hub keeps one connection to your node open, so each request is a single round trip rather than a fresh connection. The conversation still runs only on your home node, with the same conversation and quota rules; the local page works as before.

If the connection drops after submission, the page reloads the conversation and says that the message may already have arrived. Review the recovered conversation before retrying. Messages, stop requests and answers are never sent again automatically.

The hub keeps a copy of your conversation in China (your words, the replies' text and one line per tool step; never a tool's output), encrypted and readable only by you. The chat shows this copy first, marked "Syncing", and replaces it with your home node's answer, marked "In sync"; while your node is out of reach you can still read the history ("Syncing · your machine is out of reach"). A copy not refreshed for 90 days is deleted; you can turn it off under Settings → Conversation history, which deletes it at once.

## Private live development previews

When enabled by the deployment, the Task details show your running HTTP/API/WebSocket
applications under Live previews, including SSE and hot reload (HMR).
Only the Task owner can open a preview. An existing login on another configured
console origin is used automatically. Sign-in allows ten minutes for scanning or
consent; an expired authorization restarts. The preview login lasts up to two hours,
subject to the original console session's expiry and revocation. Disconnected nodes
show Offline. The default lease is two hours; renew or close it in Task details.
Closing disconnects active streams without stopping the application.

The usual way is to ask the Agent in the Task: "start the dev server and give me a
preview link". It calls the `preview` tool with `action: dev` and your dev command
(`npm run dev`, `next dev`, `uvicorn …`). The command runs in the background, and the
Agent hands you the URL once the server answers. The lease renews while it runs, and
`action: stop` ends both the server and the preview. From your own shell on that
machine, the same thing is `fleet preview dev -- npm run dev`, stopped with Ctrl+C.

The dev server keeps its usual loopback port. The preview forwards to that port only
while one of the command's own processes listens on it; a port held by anything else on
the machine gets a "not listening yet" answer instead. Vite and Next.js work as they
are, hot reload included. Frameworks that check the Host header (Django, Rails,
webpack-dev-server) need the preview's host name allowed. It is in the
`FLEET_PREVIEW_HOST` environment variable, and the `fleet-preview` skill gives each
framework's one line.

A server that opens its own Unix socket instead can be registered directly:
`fleet preview register app.sock`, `list`, `renew <id>`, `close <id>`, with the socket
in your own `~/.fleet-preview/` (directory 0700, socket 0600).

Each account gets up to three previews and 32 concurrent requests, including
WebSockets, independently of Task concurrency. Without an explicit, separate preview
domain, the feature shows as disabled.

Live previews serve running applications. Saved HTML/Markdown remains accessible
through the existing Space / LivePage entry. Trial accounts need an active managed
login and their own Task; chat-only trials without Task identity cannot register.


See [Service health](health.md) for availability, first-reply latency and recent incidents.

## Scheduled tasks

Ask in a session: “Summarize my notes every day at 7.” The agent uses the `schedule` tool to register a task under your own login. The default timezone is Asia/Shanghai; specify an IANA timezone for local time elsewhere. A pending registration is not active until your runtime acknowledges it.

Choose agent type `claude` or `codex`, or leave it at the fleet default. Ask “Use Claude to summarize my notes every day at 7”, or choose an agent in the Web create/edit form; the list displays that choice. Omitting the field on update preserves the choice; selecting **Fleet default** resets it. An active run keeps its original choice.

Schedules appear above your conversations in a collapsible **⏰ Schedules** group. Select one to manage it and open each run’s full conversation in the main area. On phones, tap the summary above the list for cards. **New schedule** and **Create schedule** in a conversation’s ⋯ menu share the same form; the menu prefills the first user message. Each run appears with a ⏰ badge and the task name and date. Old `/app/schedules` links still work. Set a daily time or five-field cron, inspect last/next runs, status, the last log line and the final answer. Pause stops future runs; an active run continues. Run now works while paused and leaves the task paused. Edits use revision checks; refresh on a conflict.

Run history shows time, result, conclusion and delivery together; select a row to open the full conversation. Finished runs show elapsed time and retries separately. On phones, New session and Schedule share the bottom bar. A successful create displays a receipt in the conversation or form, with View in list and Change time links. Pending registration is stated explicitly and does not mean the task is scheduled.

Each person may save 10 tasks, including paused tasks. The minimum interval is hourly, with 24 planned daily slots across enabled tasks, 30 daily starts including manual runs and retries, and one scheduled session running at a time. Runs use your own allowance and wait when it is exhausted. Every run gets its first hour; past it, a run that is still making progress (its transcript keeps growing) goes on, stops after 20 minutes without progress, and never runs past four hours (an administrator can change both per person). When the machine has no free session slot the run queues for one (up to 30 minutes) instead of failing. A failed run is retried twice, five minutes apart, and its notice says which limit ended it. Offline recovery catches up only the latest occurrence within six hours. Missing daylight-saving times are skipped; repeated times run once.

Final answers appear in the app with an unread notification; run history is retained for 30 days. Optionally send to your own WeChat or private live page. Link your WeChat first; opting into live pages provisions your personal account on first publication. Delivery has separate pending, failed and unconfirmed states. Opening a session or producing a tool log is not success. Existing service failure alerts remain in use; failure delivery follows the final retry.

To adopt an existing CLI task without duplicating it, pause it and wait for its active run to finish. In the same login, ask the agent to create a schedule with `adopt` set to that task's name and the exact existing prompt, recurrence, timezone and agent choice. This retains the registry entry, completion file and history. An active, mismatched or already adopted entry is refused.

CLI example: `fleet task add daily --at 07:00 --prompt "/daily-brief" --agent claude`. For an existing CLI task, `fleet task schedule daily --agent claude` changes only the agent, keeping its recurrence. `fleet task ls` shows the choice. Do not substitute `--env FLEET_AGENT=…`.

## Archive a session

In the Web session list, choose Archive beside a session. Open Archived to find it and choose Unarchive. In Terminal, select a session and press Tab → Archive; expand Archived to unarchive it from the same menu.

You can also use `fleet archive <session>`, `fleet ls --archived`, and `fleet unarchive <session>`. Archiving syncs across both interfaces. **Archiving stops the session first**, then hides it: while it is still running (working, asking, a Loop, a pending start) you are asked to confirm; an idle one is archived at once (`--yes` skips the question on the command line). A session whose machine is out of reach cannot be stopped and is only archived. History is kept, you can unarchive and continue it, and new replies do not unarchive it.
