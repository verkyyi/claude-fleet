# claude-fleet — how Claude state refreshes on windows

> Answers issue #426: *"how [is] Claude state refreshed on windows?"*

Every fleet window carries a **semantic state** — what its Claude session is
doing right now — that the dashboard, the needs badge, and the watcher all read.
This doc traces the whole refresh path: **who sets the state, where it lives, how
it is rendered, and the backstops that correct it** when the fast signal is wrong —
or when it was right once and nothing has re-checked it since.

The design rule underneath it all (see [ARCHITECTURE.md](ARCHITECTURE.md) and the
README): **the agent's own report outranks the hooks, and nothing guesses below them.**
The agent says its state over OSC 7501 (issue #2537); hooks give the instant signal
on every turn edge; the native reconcile and the spinner only demote a stale
`working`. All write the **same** window option, so there is exactly one source of
truth per window. (The change-gated haiku screen classifier that once corrected
what a hook could not know retired with issue #2543.)

## The states

State lives in one tmux **window option**, `@claude_state`, whose value is one of:

| `@claude_state` | Meaning | List glyph | Color |
|---|---|---|---|
| `working` | mid-turn — a tool is running or a prompt was just submitted | braille spinner (`⠋…`, animated) | cyan |
| `done` | turn finished cleanly, nothing pending | `✓` | green |
| `needs` | waiting on **you** — a question, a permission/elicitation prompt, or a `⛔ blocked` | `!` — one glyph for every kind since #1328; the kind is in words (see below) | red (loud: bold + bell) |
| `looping` | stopped, but really cycling between `/loop` iterations (not truly done) | `↻` | indigo |
| *(unset / empty)* | never ran a turn — idle/ad-hoc pane | blank | dim |

Only **`needs`** is loud (red font, bold, a terminal bell). Everything else is
quiet colored text — a fleet of seven spinning workers should not shout. See the
"loud/quiet hierarchy" rule in the README.

A companion option, **`@claude_state_ts`**, is stamped with the epoch second on
every state write; it drives the task list's *"Nm ago"* last-activity reading.

### `@claude_needs` — *why* a window is red (issue #640)

The subtype tells the operator how to respond to a red window:

The task list draws ONE red `!` for every kind (issue #1328 — ten state
glyphs were more than anyone could keep apart); the kind is said in words
(`在问你` / `等授权` / `被卡住` / `恢复失败` / `运行失败`) on the row and in ⌘P's panel. The window *tab* keeps the
glyphs below.

| `@claude_needs` | What is open | Tab glyph | What to do |
|---|---|---|---|
| `ask` | an `AskUserQuestion` | `?` | answer it from the 看台 — ⌘P's question page or `fleet answer`, no attach |
| `perm` | a **permission prompt** | `⊘` | only a human may approve one; `fleet-permission.sh --show` shows you *what* is blocked |
| `blocked` | a worker-declared blocker (#704) | `⊠` | read the blocker on its task record (「问过你」) and send a new prompt when resolved |
| *(empty)* | anything else (an unrecognized `Notification`; an older window's screen-read verdict) | `!` | go look |

`ask` arrives at `set-claude-state.sh` free, off the `PreToolUse` `tool_name`. The
`Notification` leg costs one transcript read, and **#656 is why the wording could
never have done it**. Measured on Claude Code 2.1.272, an open `AskUserQuestion`
fires the *identical* `Notification` a blocked `Bash` call does:

```json
{"hook_event_name":"Notification","message":"Claude needs your permission",
 "notification_type":"permission_prompt", …}
```

So the `*permission*` match overwrote the `ask` `PreToolUse` had just stamped, and
the row showed `⊘` — *"only a human can press this"* — on a question the
answerer could have answered. The first real remote-answer attempt hit exactly that and gave up.
The subtype is now settled against the **transcript**, via
[`bin/fleet-pending-tool.sh`](../../bin/fleet-pending-tool.sh): the newest `tool_use`
with no `tool_result`. That is the same rule `fleet-answer.sh` and
`fleet-permission.sh` already gate on, so **the list glyph and the two tools that
act on it can no longer disagree** — which was the actual defect, not the glyph.
A pending `AskUserQuestion` ⇒ `ask`; anything else ⇒ the wording's `perm`; and any
failure (no `python3`, no `transcript_path`, unreadable file) also falls back to
`perm`, the direction that sends the operator to the pane rather than promising an
answer channel that is not there.

**Freshness is by construction, not by timestamp.** `@claude_needs` is written on
*every* non-`leave` state write — a `working`/`done` write clears it — and the other
writers of `@claude_state`
(the spinner's stale-`working` demote, the native reconcile) clear it as well. So no reader can ever pair a fresh state
with a stale reason, and readers consult it only while the state is `needs`.
Pinned end to end by [`bin/needs-reason-selftest.sh`](../../bin/needs-reason-selftest.sh).

**Worker-declared blockers persist across the rest of the turn (#704).** The
charter uses `sh ~/.claude/fleet/bin/set-claude-state.sh blocked`, which stamps
`needs/blocked` and rings. Ordinary `PreToolUse`, `PostToolUse`, `Stop` and benign
idle notifications preserve both the red and its timestamp. An idle
transcript cannot expire it: a blocked worker has stopped with no tool pending.
The reconcile also re-checks the stamp after its probe before applying a verdict.

A new `UserPromptSubmit` clears the declaration and resumes `working`. Its root
`hook_event_name` is parsed only on the blocked path, since prompts and tool
results share the installed `working` hook argument. Invalid input preserves red.
If that prompt did not resolve the blocker, the worker re-stamps `blocked` before
stopping. A live question or permission notification supersedes the declaration
with `ask`/`perm`; those dialogs then follow their ordinary lifecycle. Two checks
confirming no live Claude also clear it; Codex remains outside the Claude
transcript reconcile. The lifecycle and in-flight-reader cases are pinned by
[`bin/blocked-state-selftest.sh`](../../bin/blocked-state-selftest.sh).

Construction keeps the reason *consistent with its state*; it cannot keep either
consistent with **reality**, because both are written on events and a blocked session
produces no further event. That is what the [stale-`needs`
reconcile](#the-other-backstop--stale-needs-reconcile-658) below is for.

## The fast path — Claude Code hooks (instant, semantic-blind)

Claude Code fires shell **hooks** on turn edges. Each one runs
[`bin/set-claude-state.sh`](../../bin/set-claude-state.sh), which stamps
`@claude_state` on the **current pane's window** (`$TMUX_PANE`). It is wired in
[`hooks/settings-hooks.json`](../../hooks/settings-hooks.json):

| Claude Code hook | Arg passed | Resulting state |
|---|---|---|
| `PreToolUse` | `busy` | `working` (**except** the `AskUserQuestion` tool → `needs` + bell + `@claude_needs=ask`) |
| `PostToolUse` | `working` | `working` |
| `UserPromptSubmit` | `working` | `working` |
| `Notification` | `needs bell` | `needs` + bell (**except** the benign idle prompt → *leave as-is*); the subtype (`perm` / `ask`) comes from the transcript, not the wording (#656) |
| `Stop` | `done` | `done` |

The `working`/`done` results above preserve an existing `needs/blocked`, except
for `UserPromptSubmit`, which clears it. `AskUserQuestion` still takes precedence.

Because Claude Code **re-reads `settings.json` hooks every turn**, a running
session picks up hook changes with no restart.

**What a tool call costs.** `PreToolUse` and `PostToolUse` are every tool call of
every session, and nearly all of them find the window already `working`. Those
two verbs read the window **once** (one `tmux display-message` carrying the state
trio, the agent's own report, `@prompted`, `@task_line`, `@agent_cwd` and the
clock) and every rule in the script answers from that read. When the write that
would follow sets every option to the value it already holds — the same second in
`@claude_state_ts` included, nothing to clear — it is not sent, and neither is
the `fleet-state-changed` signal: two processes (the hook's shell, the read), a
third (`cat`) for a payload over 8192 characters. Anything that differs is the
full write and the signal, in the order they always had: four processes. The idle
marks and `<socket>.dirty` are builtin writes and are made either way. Every other
verb, the mod's and the agent's own writes, and a window still being checked out
take no snapshot. `FLEET_STATE_FAST=0` (in the agent's environment) is the road
before it; `bin/tool-hook-forks-selftest.sh` holds the two against each other.

`set-claude-state.sh` is more than a bare write — it carries two important
discriminations so the fast signal does not cry wolf:

- **`AskUserQuestion` → `needs`.** That tool opens a blocking multiple-choice
  popup mid-turn. Left alone the window would masquerade as `working` the whole
  time it is really waiting on you, so the `busy` path inspects the hook's stdin
  JSON for `"tool_name":"AskUserQuestion"` and flips to `needs` + bell immediately.
  (A `Notification` *does* follow about a minute later — as `permission_prompt`,
  indistinguishable from a real permission prompt; this doc used to say none fired
  at all. #656 measured it, and the `Notification` leg now defends the `ask` this
  path stamped rather than overwriting it.)
  **Answer it from the 看台** (⌘P's question page or `fleet answer` →
  `bin/fleet-answer.sh`, issue #605). A `SendMessage` structurally cannot: a peer message is delivered
  *between* turns, and a pending question **is** the turn — measured, the frame
  reaches the pane and only queues (`enqueue` … then `remove … "absorbed_mid_turn"`
  once answered). So the message waits for the answer that waits for the message;
  somebody has to answer first. `fleet-answer.sh` types the option's digit at the
  pane, but only while the **transcript** shows an `AskUserQuestion` tool_use with
  no tool_result — which is why it can never mistake the OTHER thing `needs` means,
  a permission prompt, for a question. It also stamps `@claude_needs=ask`, which is
  what puts the `?` on the row.
  Every comparison it makes **against the screen** is whitespace-insensitive
  (#656): a narrow pane wraps a long question or option label onto follow-on lines
  — and a CJK break inserts no space where a Latin one eats the space it broke at
  — so a literal `grep -F` missed and the answerer refused a dialog that was on the
  screen and that `--show` had just parsed correctly. Squashing whitespace out of
  both sides keeps the gate exactly as strong while making a line break a non-event.
  And every one of those comparisons is anchored on **the row it is about to press,
  never on the question text** (#702). The question text is the weaker anchor — it
  proves the dialog exists, not that the target row does — and it is the part that
  goes first: options with per-option descriptions routinely run taller than the
  pane, so the question scrolls off the top while every option row is still plainly
  visible, and the gate refused four remote answers in one evening on dialogs the
  operator could read. `right_tab` keeps the only thing that anchor was
  load-bearing for: that a *multi-question* dialog is on OUR tab, which matters
  because two tabs can share option labels in different orders. The same issue's
  second cause is a **column** one: options carrying `preview` text render a
  bordered panel to the RIGHT, and `capture-pane` returns whole terminal rows, so a
  slice of that panel is glued onto every option row — "the row equals the label"
  was false for every row at once, and squashing only pulled the panel's words into
  the comparison. Each row is therefore cut at its column boundary (the first
  whitespace-preceded box-drawing character) before anything looks at it. The three
  screen shapes that broke it — wrapped label, scrolled question, preview panel —
  have a selftest leg each, because the fourth shape will look like none of them.
- **A permission prompt → `needs` + `@claude_needs=perm`.** The `Notification` says
  only that *some* dialog is open, so what puts `⊘` on the row is the transcript's
  pending `tool_use` being something other than an `AskUserQuestion` (#656). This is the half #605 left open, and on 2026-09-14 it
  cost a worker its session: the prompt is mid-turn for its whole life, so
  `SendMessage` queued underneath it, `fleet-answer.sh`
  correctly refused (not a question), and `tmux send-keys` is hook-blocked (#437) —
  and a relayed message could not have pressed the key anyway.
  [`bin/fleet-permission.sh`](../../bin/fleet-permission.sh) closes it, without ever
  approving anything:
  - `--show` makes the **blocked command and the prompt's own reason readable
    without attaching** (the transcript gives the pending `tool_use`; the reason is
    Claude Code's own text and exists only on the screen, so it is scraped with
    `capture-pane`).
  - `--deny` presses **`No`, and only `No`** — behind `FLEET_ALLOW_AUTO_DENY=1`,
    **off by default**. Refusing a blocked operation destroys nothing; it hands
    control back to the worker, which can then rewrite the command safely (in the
    real case, `[ -n "$G" ] && rm -f "$G"/*.tick`). "May I auto-answer No?" and "may
    I auto-answer Yes?" are different questions, and nothing in the fleet may answer
    the second. The digit comes from the row the **screen** labels `No` and is
    re-asserted against `/^No\b/` before a key is sent; a missing, ambiguous or
    Yes-only dialog refuses with nothing sent. After the refusal lands (confirmed in
    the transcript, not on the screen) the deadlock is gone, so the reason is handed
    to the worker over the ordinary peer channel.
- **Benign idle prompt → *leave*.** Claude Code emits an idle
  `Notification` (*"Claude is waiting for your input"*) ~60s after **any** session
  goes idle. Unfiltered, that would flip every finished window to `needs` + bell
  and clobber the Stop's `done`. The `needs` path substring-matches the
  wording; a match writes **nothing** (state `leave`) — it just drops the bell —
  so whatever the Stop decided stays authoritative. Anything
  unrecognized keeps `needs` + bell (the safe direction: an idle session rings
  rather than a real prompt being silently missed).

The hook always exits `0`, so it never blocks or slows a turn.

## Where the state is rendered

`@claude_state` is a plain tmux option — a shared **state bus** on the window.
Several read-only surfaces render off it; none of them owns it.

### 1. The task list — the primary visible surface

[`bin/tmux-dashboard-rows.sh`](../../bin/tmux-dashboard-rows.sh) is a **self-contained
renderer**: it reads `@claude_state` (and `@claude_state_ts`) directly off every
window and paints one row per session — the state glyph, bound issue, summary, PR
status, and context %. It animates the `working` spinner from **its own** frame
clock (perl `Time::HiRes`, quarter-second frames), independent of the spinner
daemon. This is where you actually *see* per-window state.

### 2. The needs badge (the spinner daemon)

[`bin/tmux-spinner.sh`](../../bin/tmux-spinner.sh) is an always-on daemon (launchd
`com.claude-fleet.spinner`) that scans every window ~8×/second (`SPIN_INTERVAL`,
default `0.12s`), **change-detected** — it only re-writes an option when the value
actually moves, so a calm fleet costs a handful of `tmux` reads per frame. Its
live jobs today:

- **The needs tally.** It counts windows whose `@claude_state == needs` per
  session and publishes `@attn_needs`; the status-left renders it as the red
  **`● N`** badge (a node's bar until issue #1714; the client's task list reads it now).
  It also still publishes `@attn_other_windows` (needy windows in OTHER fleets),
  but nothing renders it: one fleet per login retired the orange other-fleet dot
  and its jump (#980); the loop is left as is, and with one fleet it reads 0.
- **Per-window styling options** `@spin` / `@sfg` / `@nfg` — historically these
  drove an inline per-window status strip, but that strip was **removed in #105**
  (`window-status-format` is now empty). The options are still tracked; they are
  simply not painted inline anymore. The dashboard (above) is the glyph surface.

> **Per-fleet fan-out (#159).** Each fleet is its own tmux server on its own named
> socket, so there is no single `tmux list-windows -a` across the estate. The
> spinner iterates the live fleet sockets (a POSIX copy of `fleet_sockets`, kept
> in sync with `bin/fleet-lib.sh`) and applies one batched `tmux -L <sock>
> source-file` per fleet per frame.

## Recorded waits — `@loop` and `@claude_wait`

**The deterministic half: `@loop`** (issue #1331). A `/loop` is not invisible to
the hooks after all — the agent schedules its own next round with `ScheduleWakeup`
or `CronCreate`, and a PostToolUse hook (`bin/fleet_loop_mark.py hook`, matcher
`ScheduleWakeup|CronCreate|CronDelete`) records it on the window as `@loop`
(`kind=wakeup next=<epoch> ttl=<s>` / `kind=cron id=<job>@<until>,…`; cleared by
`stop:true` / the last `CronDelete`). Only the main conversation updates the
mark used for transfer and cancellation. The hook ignores events with
[`agent_id`](https://code.claude.com/docs/en/hooks#common-input-fields)
because a child shares the pane. A main session started with `--agent` can have
`agent_type` and still owns its timers. Expiry is the reader's: a wakeup not renewed
by `next + max(600, ttl/2)` has stopped; a recurring cron lapses after 7 days. A
`fleet-loop.py` ledger that will still deliver counts too. `fleet_window_loop`
(shell) / `fleet_loop_mark.status` (Python) is the one answer. The Stop hook stamps
`looping` instead of `done` while it is active; `fleet-reap-live.py` answers `retained:loop` before any age or state
gate; the list's `k/N` and `fleet-children.sh` count only `done` with no Loop
(sleeping / preparing / waking are quiet, not finished). A Codex worker has no
such tools — its `@loop` stays empty and nothing changes for it.

**Why a ↻ is waiting: `@claude_wait`** (issue #1370). A Loop is not the only way a
quiet window is unfinished. At every Stop (and at the mod's own `done` report)
`fleet_stop_wait` → `fleet_window_wait` asks only this session's current work and the Stop writes
`looping` + `@claude_wait=<reasons>` (comma-separated, fixed order) when any holds:

- `loop` — the `@loop` answer above. A session that scheduled its wakeup BEFORE the
  PostToolUse hook was synced has no mark, so when the window has no `@loop` and no
  live mod heartbeat, the Stop first replays the tail of its own transcript
  (`fleet_loop_mark.py backfill`, ≤ `FLEET_LOOP_BACKFILL_BYTES`, default 256 KiB,
  5 s timebox) through the same `apply()` and writes the mark only if it is still
  pending. `fleet-install-apply.sh`'s `loopmark` step does the same for every
  Claude window at sync time (`fleet_loop_mark.py sweep`). Only adds, never clears.
- `bg` — its agent still owns a Bash-tool job (`fleet_window_bg_busy`: the
  `fleet_worker_life.py busy` walk behind `fleet_child_busy`'s `bg`, gated on a direct
  `…/shell-snapshots/snapshot-…` child so an idle pane pays one `ps`).

`@claude_wait` only explains `looping` — no new state value — and a Stop with no
reason removes it, so a window that waits on nothing carries exactly the options
it always did. Native background work and in-flight tools still retain the
session (`retained:bg` / `retained:tool`); active cron/wakeup marks retain their
owner as before. Fleet Parent links, remote child maps and historical reports
are not evidence of this Task's native activity. The old
`fleet_window_waiting_children` and `_fleet_remote_tally` entry points remain
inert for one compatibility version; stored history is not rewritten.

**Re-asked while idle** (issue #1376). A Stop decides this once, at the edge — so a
window with an old `children` reason, or a job that ended without waking its
agent, would otherwise keep the edge's
answer until its next turn. `fleet_window_reeval` re-asks `fleet_window_wait` for a
window that is `done`, or `looping` WITH a `@claude_wait` (a reasonless `looping` —
an older window's screen-read verdict — is left), and rewrites only `done` ↔ `looping` +
`@claude_wait` — never `working`/`needs`, never a sleep transition, never
`@claude_state_ts` (nothing ran in the pane); the write re-checks the state
server-side. `bin/fleet-wait-reeval.sh` runs from each reconcile tick and the
install-apply `reeval:` step after `loopmark`. Each eligible window is read once;
there is no Parent cascade. A Stop changes only its own window, and the legacy
`--parent-of` option is a no-op without reading `@origin`. Old children-only
waits clear on this existing idle pass; native work still holds the session.
Changes log to `logs/reconcile.log` with
`via=reeval`; `FLEET_WAIT_REEVAL=0` turns it off. **A process snapshot that cannot
be read is no answer**: bg / tool / human come off the machine's shared snapshot
(`fleet_ps`), unreadable for a moment of every refresh. The probes read it settled
(`fleet_ps_settled`: five reads half a second apart, a whole pass waits 20 s at
most), and one that still cannot tell leaves its reason as the window shows it —
kept when held, not added when not — so the pass writes nothing for it; the batch
hands such a window back to the same function. The Stop edge and the idle judges
that ask a probe directly still read an unreadable snapshot as «a call is running»
(BREAK-IT `wait-snapshot-blind-flaps`, `fleet-wait-reeval-blind-selftest.sh`). A quiet window costs the pass
no process: the tick reads the window options and one process table for the
whole pass and hands `fleet_window_reeval` only the windows where a wait reason
is possible (a superset of the probes' own conditions, listed in the script's
header; anything unreadable ⇒ every window is asked). A window that carries a Loop
mark is read the same way: one `fleet_loop_mark.py windows` a fleet gives
`fleet_window_loop`'s own answer for each, and a window whose state already says it
— `done` with a lapsed mark, `looping` + `loop` with a pending one — and has nothing
under its pane is not asked; a Loop that appeared or ended, any other reason, or a
batch that failed is.
`fleet_task_notify.py settle` (a task's Stop wrote `looping`: re-asked every 5 s for
two minutes) asks ONE `fleet-wait-reeval.sh --serve <pane>` shell — the same
pre-filter, then `fleet_window_reeval` itself — instead of a new bash and a sourced
library per ask (`FLEET_TASK_NOTIFY_SERVE=0`: the old way).
`FLEET_WAIT_REEVAL_PREFILTER=0` asks every window again;
`fleet-wait-reeval.sh --marks` prints each idle window's `ask` / `quiet`.
`bin/fleet-wait-reeval-prefilter-selftest.sh` holds the filter to the probes.
The windows that ARE asked cost 45–55 processes each (a fresh look a probe).
`FLEET_WAIT_REEVAL_BATCH=1` has ONE process a fleet answer them all
(`bin/fleet-wait-reeval-batch.py`: one tmux read of every pane, one process table,
the probes' own functions — `fleet_loop_mark.status`, `fleet_pending_tool`'s agent
walk, `fleet_worker_life.child_busy`, the reaper's `tool_walk`, a line-for-line
port of `fleet_window_human`), asked a window at a time so the job walk's own
`@bg_stale` stamp lands where it did. It only asks: a window that would change is
handed to the unchanged `fleet_window_reeval` with the reasons, and that function
re-reads the state and issues every write; a parked native (Codex) window, whose
job look can only fail, is answered with no process; whatever the batch cannot
answer exactly goes to the per-window probes. `report` runs both, lets the old
path decide and records every difference (`global/wait-reeval.held-report`,
`logs/held-report.log`); `0`, the default, is the pass as it was.
`bin/fleet-wait-reeval-batch-selftest.sh` holds the batch to the probes and the
whole tick to the old one.

What a hook cannot see and nobody recorded — a `/loop` paused between iterations
with no schedule, a plain-text question at Stop — reads `done`. The screen
classifier that used to send the pane to a model to guess it (`classify-sessions.sh`,
its `CLASSIFY_BACKEND` haiku / jev / shadow backends, the Stop hook
`classify-hook.sh`) was off by default from #4551 and is deleted (issue #2543);
`classify-hook.sh` stayed one version as a quiet exit-0 shell and left with #4798. Only sourced states take the default path: the agent's 7501
report, the hooks, recorded waits, native status and pending requests.

## The floor — native-truth reconcile (#806)

The demoter below reads *activity*; this pass reads the **agent**. Every tick of the
reconcile unit ([`bin/fleet-reconcile-tick.sh`](../../bin/fleet-reconcile-tick.sh), 60s,
`com.claude-fleet.reconcile` / `claude-fleet-reconcile.timer` — not the spinner) runs
[`bin/fleet-state-reconcile.py`](../../bin/fleet-state-reconcile.py) first, over every
live fleet socket:

- **Claude** — Claude Code registers each TUI under `~/.claude/sessions/<pid>.json`
  with `status` (`busy` / `idle` / `shell`), `statusUpdatedAt`, its tmux pane and
  `procStart`, written by the TUI itself with no hook involved. A `working` window
  whose record says `idle`, when both that idle status and the `working` stamp are
  at least `FLEET_STATE_IDLE_SECS` (default **30s**) old, has no turn running —
  its turn ended without a `Stop`: it is demoted to `done` and the reason
  cleared.
  `busy`, `shell`, a stamp younger than the grace (a turn the TUI has not marked
  yet), or a record whose pid is gone or reused are all left alone.
- **Codex (bound)** — the private app-server RPC: thread `idle` with its last turn
  completed at least the grace ago, stamp equally old → the same demotion.
  Legacy/unbound Codex is left alone.
- **No agent under the pane** (a dead pane, a bare shell) with a stamp older than
  120s → `done` with reason `exited`, so nothing spins on a window nothing runs in.

It only ever demotes `working` — never promotes, never touches `needs`/`blocked`,
panels, or a window in a sleep transition — and the write is one server-side
`if-shell` that re-checks `working`, so a prompt submitted between the read and the
write is never overwritten. Each change is one line in `logs/reconcile.log`; the
heartbeat `global/reconcile.heartbeat` (`at=`, `working=`, `demoted=`, `skipped=`)
feeds `fleet-doctor.sh`'s `state` line.

Why it exists: on 2026-09-19 a window sat `working` for 50+ min at an empty prompt
while the TUI's footer repaint kept `window_activity` bouncing between 44s and
209s — under the demoter's 120s bar as often as not — and the spinner, with the
demoter inside it, had just spent 15h wedged in a busy loop. `logs/stuck.log` held
300 missed-Stop demotions averaging 757s late, 39 of them past 30 min, and the
sleep daemon's largest rejection (`worker is not done`, 34% of verdicts) was fed by
the same windows. Pinned by
[`bin/fleet-state-reconcile-selftest.py`](../../bin/fleet-state-reconcile-selftest.py).

## The backstop — stuck-working demotion (#101)

A window pinned at `working` whose `Stop` hook was **missed** (a crash, a race, a
turn that didn't emit `Stop`) would otherwise stay `working` *forever*. The spinner daemon catches this
**marker-agnostically**: a genuinely-working Claude session repaints its pane at
least once a second (the elapsed-time counter ticks), so tmux's `window_activity`
stays fresh; a stopped pane freezes and its activity goes stale.

So a `working` window whose `window_activity` age exceeds
`FLEET_STUCK_WORKING_SECS` (default **120s**) across **two consecutive** checks
(a 2-strike debounce) is provably idle → demoted to `done`. The large threshold + the
debounce make a false demote of a live session effectively impossible. Set
`FLEET_STUCK_WORKING_SECS=0` to disable. Since #806 this is the **fallback** for a
worker with neither a registry record nor a bound endpoint; the reconcile above is
the floor, and it is not fooled by a pane that keeps repainting while idle.

### This backstop is the floor under the handoff cycle (#677)

It is not only a cosmetic fix for a stale window colour. `/fleet-handoff`'s
cycle waits for `@claude_state` to leave `working` and, past
`FLEET_HANDOFF_IDLE_TIMEOUT`, **aborts without clearing**. For the case that
matters most — a turn that emitted no `Stop` hook *at all* (a model cap, #580; a
crash), which pins `working` forever — this demotion is the **only** thing that
can ever open that gate. So two numbers in two different files are load-bearing
on each other:

```
FLEET_STUCK_WORKING_SECS + 2 × STUCK_CHECK_SECS  <  FLEET_HANDOFF_IDLE_TIMEOUT
            (bin/tmux-spinner.sh)                      (bin/fleet-handoff-cycle.sh)
```

Reverse it and nothing errors: an overnight loop simply fills its context and
stops. Shipped, the margin was 40s and nothing was guarding it; it is now 100s
(140s vs 240s), with a required minimum, because the spinner runs at launchd's
lowest CPU/IO tier where a sweep can slip several-fold under load (#653).

`bin/fleet-handoff-invariant.sh` is the explicit check — it parses both constants
out of the two scripts rather than re-declaring them, then layers the conf on top.
`fleet-doctor.sh` prints its verdict per fleet next to a spinner liveness line
(`logs/spinner.heartbeat`, stamped every ~20s — this unit is KeepAlive, so it is
absent from the interval-daemon registry every other daemon's liveness comes
from), `fleet-handoff-cycle.sh` reads both when it has to explain a wait-idle
abort, and `bin/fleet-handoff-invariant-selftest.sh` reds if either default moves
into a dangerous relation.

## The other backstop — stale-`needs` reconcile (#658)

Every writer above fires on an **event**. Nothing re-reads a stamp afterwards — so a
red that was right when it was written stays red once its cause is gone, and a
window that has stopped moving is exactly the window nothing will re-evaluate. Two
shapes of that were live on 2026-09-14:

- a window whose Claude **exited** while red — no hook can ever fire there again;
- two windows showing `⊘` (*"only a human may press this"*) over an **open
  `AskUserQuestion`**. They were stamped by the pre-#657 wording rule minutes before
  that fix went live, and were out of its reach forever after, because a session
  blocked on a dialog fires no further hook. The mislabel is **self-sealing**: it is
  precisely what tells the operator not to answer the thing that would end it.

So the spinner reconciles the stamp against the **transcript**, using the same
[`bin/fleet-pending-tool.sh`](../../bin/fleet-pending-tool.sh) oracle that set the
subtype in the first place — asked now about a **window** rather than a file
(`fleet-pending-tool.sh [-L <sock>] <target>` resolves pane → Claude pid → the
session registry's `sessionId` → the transcript, and reports *no live Claude* and
*could not find out* as distinct exit codes, because a reconcile must act on the
first and never on the second). Per red window:

| What the oracle says | Verdict |
|---|---|
| subtype `ask`/`perm`, **nothing** pending | clear to `done` — the red is provably over |
| **empty** subtype, **nothing** pending, stamp older than `FLEET_NEEDS_PLAIN_SECS` | clear to `done` — the screen verdict has served its dwell and the transcript still holds nothing |
| **empty** subtype, **nothing** pending, stamp *inside* that dwell | **leave it** — a worker that stopped to ask a question in prose is really waiting, and must outlive the 20s grace |
| **empty** subtype, something pending | **leave it** — the reconcile re-settles a *wrong* subtype; it never invents a missing one |
| subtype `blocked`, live Claude, any transcript result | **leave it** — the worker's declaration is cleared by a new prompt, not a dwell timer (#704) |
| **no live Claude** in the pane (any subtype) | clear to *(empty)* — nothing can be waiting |
| subtype `ask`/`perm`, something pending | re-settle the **subtype** only (`ask` ⇄ `perm`); the window stays red and `@claude_state_ts` is left alone — the session's activity did not move, only our reading of it |
| anything unknown (no transcript, no `python3`, …) | **leave it alone** |

Three rails make this safe to run unattended:

- **One direction only.** It never creates a `needs` and never re-reddens a window;
  inferring a red out of band is the hook's job, and a second guesser would only
  manufacture false alarms.
- **Strong evidence clears fast; weak evidence clears slowly** (#699). `ask`/`perm`
  are *defined* by a pending `tool_use` (#656 settles both off this very oracle), so
  "nothing pending" refutes the stamp outright — clear at the ordinary grace. A
  **plain `needs`** (empty subtype) is a judgement about the *screen*, and #658 read
  that as no evidence at all: it required `ask`/`perm`, so a plain `needs` produced
  **no verdict** and nothing could ever clear it. That stranded an entire red path,
  not a few legacy stamps — an empty subtype is what the screen classifier wrote
  (it cleared the subtype by design, #640; retired with #2543), and it only ever
  ran at **Stop**, where a pending `tool_use` cannot exist. Clearing it on the same 20s grace is no better, because
  that red is a real **category**: a worker that ends its turn asking the operator a
  question *in prose* is genuinely waiting on a human with nothing open. So the empty
  subtype gets its own, far longer age, `FLEET_NEEDS_PLAIN_SECS` (default **900s**).
  The number is a **trade** — lower and a real "I asked you something" red fades
  before the operator looks; higher and a stale red survives longer. `0` collapses it
  onto the ordinary grace; a very large value restores #658's "never clear an empty
  subtype". The *no live Claude* verdict is deliberately **not** slowed by it: that is
  proof nothing can be waiting, not weak evidence about what is.
- **Grace on both axes.** A stamp younger than `FLEET_NEEDS_RECONCILE_SECS`
  (default **20s**, `0` disables) is still settling, and the same verdict must repeat
  across **two consecutive checks** before anything is written — the same 2-strike
  idiom as the stuck-`working` sweep, keyed on the *verdict* so a changed reading
  restarts the count. The strike table is a file, aged out at `FLEET_NEEDS_STRIKE_TTL`
  (default **3× the interval**), so a restart cannot let one stale reading count as
  agreement. That age is a **separate knob** from the interval (#691) because the two
  answer different questions — how *often* to look, and how long one reading stays
  meaningful. Welded together, turning the interval down (as
  `needs-reconcile-selftest.sh` does, to pin the 2-strike rule by **count**) silently
  turned it back into a wall-clock rule: at an interval of 1s the test's arm-then-act
  pair had 3 seconds to run two forking scans, and went red on a busy machine with
  nothing wrong in the code under test. The daemon's own default is unchanged.

Cost, measured on the machine that reported #658: **0.33 s for one pass over the
whole estate** (4 fleet sockets, 22 windows, 2 of them red) — ~150 ms per *candidate*
(a `ps` tree walk for the pane's Claude, plus a `python3` read of the transcript:
35 ms on a 2.1 MB file), and 0.03 s for the window scans. Candidates are only windows
already stamped `needs`, which is 0–2 on a live fleet. At one pass per 20 s that is a
**1.7% duty cycle**, and the cost inside a *frame* is one integer compare — the 0.12 s
animation loop is untouched. `NEEDS_BUDGET` caps a pathological fleet at 8 windows
per pass; the rest are picked up by the next one.

`tmux-spinner.sh --needs-check` runs exactly **one** pass and exits — for an operator
who wants a stale red re-judged now instead of at the next tick, and for
[`bin/needs-reconcile-selftest.sh`](../../bin/needs-reconcile-selftest.sh), which drives
passes one at a time so the two-checks-agree rule is pinned by *count* rather than by
wall clock (a wall-clock assertion passes for the wrong reason, which is the mistake
#658 itself was filed on).

`FLEET_NEEDS_TRACE=1` makes every pass leave a line in `logs/needs.log`, acting or
not (#675):

```
12:52:35  (reconcile)   pass  cand=8 acted=0 starved=2 armed=|fleetR:@1:dead|fleetR:@2:idle|
```

`needs.log` is otherwise a record of what the reconcile **did** — a pass that only
arms a strike writes nothing, which is right for a daemon ticking every 20 s forever
but leaves the one question a *stalled* reconcile raises unanswerable. #675 was filed
on seven assertions that all read `got: state=needs` and nothing else, and that single
symptom covers three different defects: a daemon that never started, a pass starved
out by `NEEDS_BUDGET`, and passes that ran but could never get two readings to agree.
The trace separates them at a glance — `cand=` says the pass saw the window, `acted=`
says whether it wrote, `starved=` says the budget ran out first, and `armed=` is the
strike table verbatim, so a stall shows as the *same* set armed over and over. (It was
the third: #691's 3 s strike TTL.) Off by default;
[`needs-reconcile-selftest.sh`](../../bin/needs-reconcile-selftest.sh) drives its daemon
with it **on** and dumps the trace, the strike table and every window's stamps when
PART B goes red, so a flake there arrives with its own evidence.

> The spinner carries this errand — as it carries the stuck-`working` sweep and the
> interval-daemon self-heal — because it is **KeepAlive**: one process, up since
> boot, while every other fleet daemon is a `StartInterval` unit,
> and #639 showed those can be pended by launchd for over an hour. A reconcile that
> lived in an interval unit would go dark alongside its patient.

## Who writes `@claude_state` — the whole picture

Four writers, one option, exactly one source of truth per window:

| Writer | When | Writes |
|---|---|---|
| `set-claude-state.sh` (hooks) | every turn edge — instant | `working` / `done` / `needs` (+ the `@claude_needs` reason) |
| `fleet-state-reconcile.py` (reconcile tick, #806) | a `working` window whose agent is natively idle since after the stamp, or has no agent process | `done` (reason **cleared**) |
| `tmux-spinner.sh` stuck-demote | a `working` pane frozen ≥120s (fallback) | `done` (reason **cleared**) |
| `tmux-spinner.sh` needs-reconcile | a `needs` window the transcript contradicts, ≥2 checks running | `done` / *(empty)*, or the **reason** re-settled — never a new `needs` |

Only the hook knows *why* a window went red, so only the hook **invents**
`@claude_needs`; the reconcile and the stuck-demote clear it rather than let a stale
`ask`/`perm` ride a state they just rewrote, and the reconcile only ever corrects it
against the same transcript the hook read.

```
Claude Code hooks (PreToolUse / PostToolUse / UserPromptSubmit / Stop / Notification)
      │  instant, semantic-blind
      ▼
set-claude-state.sh  ─►  @claude_state + @claude_state_ts + @claude_needs  (window options)
      ▲                        │  state bus (one source of truth per window)
      │                        ├──────────────► task list  (tmux-dashboard-rows.sh)
      │                        │                 self-contained glyph renderer
      │                        ├──────────────► spinner daemon (tmux-spinner.sh, 0.12s)
      │                        │                 needs tally  →  ● N badge  (@attn_needs)
      │                        └──────────────► (@attn_other_windows — unrendered since #980)
      ▲
      │
   native-truth reconcile (reconcile tick, #806): a working window whose agent's own
                                          registry/RPC says idle since the stamp → done
   stuck-working demote (spinner, #101): a working pane frozen ≥120s → done (fallback)
   stale-needs reconcile (spinner, #658): a `needs` the TRANSCRIPT contradicts → cleared
                                          (or its reason re-settled) — never re-reddened
```

**How often the spinner reads the bus (#887).** Not every frame. A fleet with an
animated window (`working`/`looping`/`preparing`/`waking`) is read by the same tmux
process that writes its frame (`list-windows ';' source-file`); a quiet fleet is
re-read every 1s, or on its next 0.25s tick when `set-claude-state.sh` has dropped
`<socket path>.dirty` beside the tmux socket. So a hook write reaches the bar in
≲0.3s, any other writer in ≤1s, and a machine with nothing working pays ~1 tmux
fork/s per fleet instead of ~8. `logs/spinner.heartbeat` is `<epoch>
tmux_calls_per_s=<n.n>` — the epoch stays the first token for the liveness readers.

## The fleet mod — the session reports from inside (#1335, EPIC #1334)

Every Claude session `bin/fleet-claude.sh` opens loads the repo's `mod/fleet/`
plugin (`--plugin-dir`, while `FLEET_MOD` is on — the default). It is one more
writer on the same bus — never a second store — and its first job is to say it
is there:

| Option | Written | Means |
|---|---|---|
| `@mod_state` | at `session.start` | `on`, or `off:version` — Claude Code is outside `SUPPORTED` (`mod/fleet/hooks/version.ts`) and the mod registered nothing |
| `@mod_ver` | at `session.start` | the mod's own version |
| `@mod_alive` | at start, then every 15s; unset on a real exit | epoch seconds of the last beat; survives `/clear` (the timer is the module's, not the session's) |

`fleet_mod_alive <win> [session]` (`bin/fleet-lib.sh`) is the one reader: a beat
within `FLEET_MOD_ALIVE_SECS` (45) → take the mod's path; stale, missing, or
`FLEET_MOD=0` → take today's path, which is never removed. `fleet-doctor.sh`'s
`mod` line counts each Claude window as alive / out of range / stale / not loaded.
Feature files under `mod/fleet/hooks/` stand behind the version gate
(`gate.ts`); `lifecycle.ts` owns `session.start` / `session.end`, since the
engine takes one unmatched hook per event per plugin. Checks:
`claude plugin validate mod/fleet` and `claude plugin test mod/fleet`
(`bin/fleet-mod-selftest.sh` runs both where a `claude` CLI exists).

**Context + quota (#1338, `hooks/usage.ts`).** The engine pushes
`session.measure` after every turn and when a rate-limit window moves a point —
rendered or not, so a background window nobody watches reports too. The mod
writes the SAME options [`conf/statusline.sh`](../../conf/statusline.sh) does, on
the same scale (newest write wins): `@ctx_pct` / `@ctx_limit`, and — only when
both windows have a reading — `@rl5h` `@rl7d` `@rl_reset` `@rl_ts` plus
`@rl_src mod` (a status-line stamp unsets `@rl_src`, so absent = the status
line). The status line alone also stamps `@ctx_band` / `@model` / `@effort` for
the pane header's right segment (issue #1452); the mod does not write those. (The
quota watch that merged these per account retired, T549; the stamps are the
session's own 剩余 % on the top line.)

**Quota from the credential proxy (#1978).** With `FLEET_CRED_PROXY=1` every
session's requests pass `bin/fleet-cred-proxy.py`, which keeps each session's
newest `anthropic-ratelimit-unified-{5h,7d}-*` / `x-codex-{primary,secondary}-*`
reading (ctl `quota`, memory only). `bin/fleet-proxy-quota.sh push` stamps it
through `conf/statusline.sh --from proxy` onto the window whose `@cred_sid` it
is — `@rl*` with `@rl_src proxy` and `@rl_ts` = the reading's time — so a Codex
window has `@rl*` too. The proxy kicks the push itself (not separated) and the
reconcile tick runs it every minute (T549). While that stamp is younger than `FLEET_RL_PROXY_FRESH` (300 s) the
status line and the mod leave `@rl*` alone.

**Tools** — none with the service mounted (mod 0.4.0, issue #1812, EPIC #1813
C10): the fleet tool service (`bin/fleet-mcp.py`, `docs/FLEET-MCP.md`) serves
`status` / `spawn` / `await` and the rest to Claude and Codex alike, and
`hooks/bash-guard.py` logs or refuses a worker that still calls the old names
there. **The fallback** (mod 0.4.1, issue #2057): a session launched before the
service (`--plugin-dir` only, no `FLEET_MCP_SERVER=1`) still lists the mod's
`fleet_status` / `fleet_spawn` / `fleet_await` (issue #1340) — a hot reload swaps
the code, never the list — so `mod/fleet/hooks/tools.ts` keeps them there:
registered from `fleet-mcp.py --spec`, each call forwarded to `fleet-mcp.py --call`
(one implementation, logged `road=call`; the guard logs them `fallback`), and one
actionable message — reopen the session, or run the script by hand — when the
forward itself cannot run.

**The state, said by the session (#1336).** `mod/fleet/hooks/state.ts` writes
the same `@claude_state` the settings hooks do, as the engine knows it:
`turn.start` → `working`; `turn.complete` → `done` (or `looping` while `@loop`
says a Loop is pending); an `AskUserQuestion` call → `needs` + `@claude_needs=ask`
while it is open, `working` once answered; `ScheduleWakeup` / `CronCreate` /
`CronDelete` → `@loop`, through `fleet_loop_mark.py hook` with the PostToolUse
payload (same writer, same value, whichever arrives first). Every state write is
`set-claude-state.sh --via mod <working|done|ask>`: the state write alone —
stdin pinned to `/dev/null`, no Stop decision, no bell, no parent report; the
Stop hook still owns those. Subagent turns are skipped.
`bin/mod-state-selftest.sh` holds the bash half.

### The command inbox — commands run, not typed (#1337)

`/clear` + the handoff pickup (`bin/fleet-handoff-cycle.sh`) and `/model …`
(`bin/fleet-model-switch.sh`) used to be TYPED into the pane. Each now goes through `fleet_session_command [--socket L]
[--from who] <target> '/cmd args'` (`bin/fleet-lib.sh`; `bin/fleet-session-command.sh`
is its CLI) first:

```
$FLEET_CONF_DIR/global/mod-inbox/<socket-label>/<pane-number>/
  <seq>.json    {"cmd":"/clear","args":"","from":"handoff-cycle"}  (posted by rename)
  <seq>.taken   the mod's claim — an atomic mv of the .json
  <seq>.done    {"ok":true} | {"ok":false,"error":"…"}
```

The mod (`mod/fleet/hooks/inbox.ts`) polls it every second on a module timer — so
it keeps polling after a `/clear`, which fires no new `session.start` — and runs
each post with `$.command.run`, which the engine queues until the session is idle.
Keyed by socket label as well as pane id: a pane id is unique per tmux server only.

| exit | meaning | caller |
|---|---|---|
| 0 | ran (`.done` ok) | done — logs `via mod` |
| 6 | taken, not done within `FLEET_MOD_DONE_SECS` (20) — running, e.g. a long `/compact` | done — never type it as well |
| 3 | no mod (`fleet_mod_alive` false, `FLEET_MOD=0`, no pane / socket) | today's send-keys |
| 4 | not taken within `FLEET_MOD_TAKE_SECS` (5) — cancelled by the same rename, so a late mod can never run it | today's send-keys |
| 5 | the engine refused it (`.done` ok=false, reason on stderr) | today's send-keys |

**Making another session run a command — the sanctioned roads.** A raw
`tmux send-keys` into a live fleet pane is refused by `hooks/bash-guard.py`; each
of these finds the window, gates on it being idle, delivers (mod first) and checks:
`/clear` — `fleet-id.sh clear <ID | code>` (`bin/fleet-clear-send.sh`, the
`clear` tool of `fleet-orch`, T592: by ID, this machine only, refused unless the
turn is over (done / idle) or while a person types there, confirmed by a new native
segment on the ID's ledger, audited in `logs/clear-send.log`; Claude and Codex
differ only in its keystroke adapter) ·
`/model` — `fleet-model-switch.sh` · a dialog's answer — `answer_dialog`
(`fleet-dialog-answer.sh`) · a message — `send` (`fleet-peer-send.sh`) · `/exit` —
the worker stop / migrate / restore scripts.

The callers' own gates (idle wait, the operator-typing hold, the handoff's
fresh-session verify, the model switch's status-line verify) are unchanged and
run on both paths. Logs: `handoff-cycle.log` (`/clear via mod`, `… pickup via
mod`), and the model switch's
report line (`… in place (Ns) via mod|send-keys`).

Two things a feature file must know about the engine. First, `$` is followed
only within the file it is spelled in, so a feature cannot hand `$` to a
function in another file (validate refuses it). It starts its own timer from a
**matched** `session.start` hook in its own file (e.g. `{ isInteractive: true }`),
which calls `await next(e)` first so the gate in `lifecycle.ts` has run. Second,
a `ui.render` hook is pure: a state write made while it is drawing is denied. A
render hook also has to `read()` its atom on **every** draw, before any early
return, because that read is what subscribes it to redraws.

## The state service — the window table as a snapshot file (shadow mode)

Half a dozen readers ask tmux for the same window table on their own clocks
whether or not anything changed: the task list (`tmux-dashboard-rows.sh --rows`
behind `fleet-panel-server.py`), the hub report (`fleet-control-read.sh
workers`), the collector, the wait re-evaluation's prefilter, the idle reaper.
The state service keeps that table current once, from what tmux pushes, and
publishes it as a FILE.

**It is not a daemon.** `bin/fleet_state_snapshot.py` lives inside the resident
spinner (`bin/tmux-spinner.py`) and rides the control-mode transport that process
already holds for each fleet (`fleet-render-watch.py` `Control`, registered as an
internal client by its `<socket>.render-<pid>` marker, so «is a person watching»
still ignores it). It only READS tmux. Its worst failure is that readers get
slower — they find the snapshot stale and read tmux themselves — never a wrong
action.

**Step 1 is SHADOW MODE: the service writes the snapshot and nothing reads it
for a decision.** A comparator checks the snapshot against direct reads and
books every difference. Readers move one at a time, each behind its own
switch, only after the gate below. **Step 2 moved the first two — the task
list's rows and the hub report's inventory — each behind a switch that is OFF
by default** («The readers» below): until a login turns one on, that login is
still in shadow mode. `fleet-state-snapshot-selftest.py` K holds «nothing reads
it but the switched readers» as a lint over the tree.

### What tmux pushes (measured on 3.2a · 3.3a · 3.4 · 3.5a · 3.7b)

One probe, the same transcript on all five apart from what the last two bullets
of this list say about escaping and names.

`refresh-client -B <name>:@*:<format>` exists since tmux 3.2, the oldest the
fleet accepts (`fleet-install` counts 3.1 as none).

- tmux evaluates a subscription about **once a second** and pushes
  `%subscription-changed <name> $s @w <index> - : <value>` for each window whose
  value differs from what it last pushed. 200 changes inside one second are ONE
  push carrying the last value. A new subscription pushes every window once.
- `@*` covers the windows of the session the transport is **attached to** only —
  the fleet's. A grouped view session shares those windows and is not listed twice.
- A window **closing** is never pushed (there is no value to push). It arrives at
  once as `%window-close` / `%unlinked-window-close @id`; a new window as
  `%window-add`, a rename as `%window-renamed`, a session rename as
  `%session-renamed`. With a grouped session these come doubled and with
  `%window-add` for windows that did not move — they are only good as signals.
- A pushed value is raw on every version: a newline in an option splits the
  line. `list-windows` prints a unit separator raw on 3.2a, 3.3a and 3.7b and as
  the four bytes `\037` on 3.4 and 3.5a — so there a push and a direct read of
  the same value differ.
- Window names never hold a control character: 3.2a – 3.5a store `\n` / `\t`
  escaped at the rename, 3.7b refuses the rename.
- Values up to 1.1 MB were pushed whole; no size limit was found.
- Cost in the server, 40 windows × 64 option fields: about 0.5 ms of CPU a
  second with nothing changing; adding `pane_current_path` (tmux asks the OS for
  each pane's directory every second) about 1.5 ms.

So every push and every notification is treated as a **signal** and nothing
more. The table itself is always one `list-windows` over the same transport (no
process), which makes the snapshot exactly what a direct read prints on every
version; one read answers a whole burst.

### Fields

The union of what the five readers ask for (`FIELDS` in the module — append
only; any other change bumps the schema):

| field | how it stays current |
|---|---|
| every `@option` the readers read (state, needs, waits, ctx, reap, park, task, repo, identity … 76 of them) | pushed: named in the subscription |
| `window_name` · `window_index` · `session_name` · `pane_id` · `pane_pid` · `window_created` | pushed (in the subscription), and signalled at once by `%window-renamed` / `%window-add` / `%session-renamed` |
| a window existing | add: notification, then its first push. **Close: notification only** — a missed one is found by the next comparison or full read |
| `pane_current_path` (class `slow`) | read only: refreshed by every read the service makes, at the latest by the full read. Not subscribed, so tmux is not made to ask the OS for every pane each second |
| `window_activity`, `pane_current_command` and other fields that move with no state moving | not in the snapshot; a reader that needs one keeps its own read |

Who reads what: the task list — name, index, path, state/needs/wait, issue,
origin, worktree, agent identity, wid, expand, pin, the warn flags, reap_*, repo,
norepo, repo_fold, loop, title_info, born, agent_cfg/ver, task_line, epic,
backfill, ctx_*, model, effort, name_manual, fleet_id, task, turn_activity_at ·
the hub report — those plus raw, parked/park_*, origin_wid, session_source,
session_origin, reap_origin, from_fid, agent_status, reap_why, mod_accept,
codex_identity, fleet_role, pane_pid · the collector — state, state_ts,
escalated, model_migrating, migrated_banner, codex_identity, cc_launcher_pid ·
the wait re-evaluation — state, claude_wait, human_wait, pane_pid, agent, loop,
handoff_manifest · the reaper — agent, park_wrap_ver, parked, park_held,
reap_policy/key/due/why/skip, task_flow, task, task_execution, norepo, issue,
raw, state, park_refusal, park_since, fleet_id, state_ts.

### The file

`$FLEET_CONF_DIR/state/<fleet>/snapshot` — per login, per fleet, `0600` in a
`0700` directory. Written to `snapshot.<pid>.tmp` beside it and renamed over.
Line oriented, so bash 3.2 parses it with `read` and no process:

```
fleet-state 1                 schema
fleet <name>
status live|down
reason -|exit|transport|read|error
writer <pid>
release <install directory name: the version on a managed install>
seq <n>                       +1 each time the table changes; never runs backwards
heartbeat <epoch>             when this file was written
changed <epoch>               when seq last moved
read <epoch>                  the last read of tmux: how fresh the `slow` fields are
full <epoch>                  the last full read
fresh fast=heartbeat slow=read
slow pane_current_path
windows <count>
fields <name> <name> …        the columns, in order
rows
<one line a window: the values joined by \037>
end <seq>                     the trailer: a file without it is torn
```

A value is escaped `\\` · `\n` · `\r` · `\_` (the separator); a TAB and
non-ASCII are kept as they are. The separator is `\037` and not a TAB because
bash's `read` folds consecutive whitespace separators — empty fields would vanish.

Writes are coalesced: at most one read per 250 ms and one write per 250 ms
however many signals arrive, and a heartbeat rewrite every 5 s with nothing
changed.

### The staleness rule (the reader's)

A reader uses the snapshot only if ALL hold; otherwise it is **stale** and the
reader reads tmux directly — its existing path:

1. the file is there, whole (`end <seq>`, the row count is `windows`), schema 1,
   for this fleet — else `missing` · `torn` · `schema` · `fleet`;
2. `status live` — else `down` (the service said its transport is gone: the tmux
   server was restarted, the spinner stopped cleanly, a read failed);
3. `heartbeat` is at most **15 s** old (three missed beats) — else `old`;
4. the writer's pid is alive (`kill -0`, a builtin) — else `writer`.

**Stale never means «no windows».** The spinner runs only while a login has
sessions (the node supervisor's `session` class, `conf/node-tasks.tsv`): a login
with none has no snapshot — `missing`.

`fleet_state_snapshot.load(conf, fleet)` (Python) and
`fleet_state_snapshot_load <fleet> <now>` (`bin/fleet-state-snapshot.sh` — bash
3.2, builtins only, no process; bash 3.2 has no clock builtin, so the caller
passes the clock it already read, and without one the answer is `clock`) return
the rows or the reason. The two readers of step 2 go through
`fleet_state_read_open`, which adds a reader's own rules («The readers»).

### The spinner comes first

The spinner drives park timers and the wake path. The service is built so it
cannot take it down or slow it:

- one `tick()` a loop, wrapped whole: any unexpected error marks every snapshot
  `down`, writes one line to `logs/state-service.log` and turns the service off
  until the spinner restarts;
- at most ONE command on the transport per fleet per loop, bounded by the
  transport's own 2 s reply clock like every spinner read; a transport that
  times out is dropped and reconnected by the spinner as for its own reads, and
  the service then backs off (10 s doubling to 5 min);
- its pushes never wake the renderer (`Control.pump` routes them to
  `snap_dirty`, not `changed`) and a pushed value's lines are swallowed before
  the protocol parser sees them;
- `spinner-budget-selftest.py` (BREAK-IT `spinner-process-budget*`,
  `spinner-protocol-budget`) passes unchanged.

Process cost: 0 per state change, 0 per snapshot write, 0 per comparison over
the transport, 1 per full read (`fleet-state-snapshot-selftest.py` M counts what
the spinner process itself reports starting; `fleet-state-snapshot-procs-selftest.sh`
reads the kernel's pid counter).

### The comparator and the full read

- every 60 s (`FLEET_STATE_COMPARE_SECS`): one more `list-windows` over the
  transport, compared with the table as it stood;
- every 5 min (`FLEET_STATE_FULL_SECS`): a full read by a process of its own
  (`tmux -S <socket> list-windows`), a second road that shares nothing with the
  transport's parser — a watch can miss events, so this one always runs. With
  the comparator off it is a read over the transport and still repairs.

A difference is given 2 s (tmux pushes within one) and judged again: a cell the
snapshot moved on its own, or that tmux now reads as the snapshot does, was a
change in flight (`settled`). Still different with the snapshot unmoved =
`mismatch`: counted, repaired by that read, and the subscription is set again.
`slow` fields that drifted are counted apart (`slow=`), never as a mismatch.

`$FLEET_CONF_DIR/state/<fleet>/compare.log` — one line a comparison, field
NAMES and counts only (no value, no window name, no path); rotated to
`compare.log.1` past 512 KB:

```
2026-11-29T21:30:35-0800 kind=exec result=ok windows=12 fields=- slow=0 seq=345 age=4
```

`$FLEET_CONF_DIR/state/<fleet>/counters` — `comparisons` · `ok` · `settled` ·
`mismatches` · `slow_diffs` · `read_failures` · `starts` (service restarts) ·
`connects` (transports: a tmux restart is one) · `rollovers` (releases seen
change) · `first_compare` · `last_compare` · `last_mismatch` · `last_full` ·
`hours` (comparisons by hour of day) · `tick_max_ms` · `release`.

```sh
cat "${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}"/state/*/counters
```

### Release rollover and lifetime

The service is the spinner's: a release that touches `tmux-spinner.py`,
`fleet-render-watch.py` or `fleet_state_snapshot.py` restarts it
(`fleet-install-apply.sh` `spinner_changed` → `launchctl kickstart -k` /
`systemctl --user restart`; on a managed machine the node supervisor restarts
its account children with the core). A clean stop writes `status down`; a kill
leaves the heartbeat to age. Either way readers fall back for the gap (a few
seconds), and the new process counts one `starts` and — when the install
directory changed — one `rollovers`, keeping `seq` and the counters.

### One writer

`state/<fleet>/` has one writer by construction: the service takes
`state/<fleet>/writer.lock` (an `flock`, held for the life of the process)
before it touches anything in that directory — the leftover temp files, the
counters, the comparison log, the snapshot. A second spinner of the same login
(an orphan left by a daemon restart, running beside its successor) is refused
there: it subscribes to nothing and writes nothing for that fleet, says so once
in `logs/state-service.log`, and asks again every 5 s — so it takes over when
the writer is gone, however it went (the kernel drops the lock with the
process). Where a node daemon runs the spinner there is also only one spinner a
login: `logs/spinner.owner`, and an orphan gives way to the next start
(`bin/tmux-spinner.py` `Owner`; BREAK-IT `spinner-orphan-beside-new`,
`state-second-writer`).

### Switches

- `FLEET_STATE_SNAPSHOT=0` — no service: no subscription, no file.
- `FLEET_STATE_COMPARE=0` — no comparisons; the full read still repairs (and
  every switched reader then answers `unchecked` and reads tmux).
- `FLEET_STATE_READ_PANEL=1` · `FLEET_STATE_READ_WORKERS=1` — a reader may take
  its table from the snapshot («The readers»; default 0).
- `FLEET_STATE_READ_MISMATCH_SECS` — how long a reader distrusts the snapshot
  after a mismatch (600).

### The readers (step 2 — both switches OFF by default)

| reader | switch | who is answered from the snapshot |
|---|---|---|
| the task list: `tmux-dashboard-rows.sh --rows` | `FLEET_STATE_READ_PANEL=1` | the resident panel's worker (`fleet-panel-server.py`) only — a person's `fleet ls`, the hub list, the full-screen list read tmux |
| the hub report: `fleet-control-read.sh workers <fleet>` | `FLEET_STATE_READ_WORKERS=1` | the BEAT's whole-list read (`fleet_control.py` `workers(cache=True)` — the node agent's `fleet_status`, the park sample) only — every operation's read (start, stop, message, wake, reap, a start's one-window check), `id_presence`, the doctor and the hub refresh loop's own read (`fleet-hub-sessions.sh`) read tmux |

Set per login, in that login's `$FLEET_CONF_DIR/fleet.conf` (both scripts
source it); nothing restarts. Off — the default — is one `[ … = 1 ]` test and
the old read: the reader library is not sourced and no file is opened
(`fleet-state-snapshot-readers-selftest.sh` O).

**A reader is answered from the snapshot only when ALL hold — else it reads
tmux itself, in the same call, with nothing waited for.** The staleness rule
above (`missing` · `torn` · `schema` · `fleet` · `down` · `old` · `writer` ·
`clock`), and the reader's own (`fleet_state_read_open`, file reads and
builtins only):

- `hint` — the caller said what it needs. A caller that passes no
  `FLEET_STATE_READ_AFTER` is never answered from the snapshot (and is not
  counted): that is how an operation's read stays tmux's own.
- `behind` — **the snapshot learns of a change up to a second after tmux has
  it** (tmux checks a subscription about once a second; the service then reads
  at most once per 250 ms and writes at most once per 250 ms). A nudge
  (`global/hub-nudge`, written on every state change) and the panel's window
  probe say «something changed, read now» — and a read started for that must
  not be answered from before it. So the caller hands over the second of the
  last signal it heard (`FLEET_STATE_READ_AFTER`: the nudge's mtime + 20 ms,
  the second the probe last answered something new) and the snapshot is taken
  only when its header's `read` — the service's own last read of tmux — is a
  strictly later second. A list read taken after the change holds the change,
  however late tmux's push was. `read` is whole seconds, so a service read that
  falls in the SAME second as the signal does not count, and the reader stays
  on tmux until the service reads again (a later change, or the next
  comparison — 60 s — plus the heartbeat's 5 s).
- `unchecked` — the comparator's book (`counters`) cannot be read, or its last
  comparison is more than 900 s old: nobody is holding this snapshot against
  tmux (`FLEET_STATE_COMPARE=0` is this).
- `mismatch` — the comparator found the snapshot WRONG less than
  `FLEET_STATE_READ_MISMATCH_SECS` (600) ago. The snapshot was repaired by that
  very comparison; it is not believed again until the window has passed.
- `slow` — `pane_current_path` is as old as the service's last read, so the
  header's `read` must be at most 90 s old; and `workers` is never answered
  from the snapshot while a window's KEY would be cut from its pane's directory
  (a raw scratch with no `@worktree`).
- `field` — a field the reader needs is not a column (an older service's file).
- `value` — a value tmux would do arithmetic on (`#{e|-:100,#{@ctx_pct}}`) is
  not a plain whole number, or a row's session is not the fleet's.
- `locale` (panel) — the locale is not UTF-8: tmux prints `_` for a byte the
  snapshot holds.
- `learn` (workers) — how THIS tmux server prints the US byte in a format (the
  text `\037` up to 3.5, the byte after) is not known for the service's current
  transport: the busy and census lists are cut on it. A direct read learns it
  (`state/<fleet>/read-workers.tmux`, keyed by `connects`).

**What each reader takes from where.**

| field | panel | workers |
|---|---|---|
| every `@option` its format names; `window_id` · `window_index` · `window_name` · `session_name` · `window_created` · `pane_pid` | snapshot | snapshot |
| each `#{?…}` / `#{==:…}` / `#{e|-:…}` of the formats | spelled in bash beside the format (`rows_snap_v`, `workers_snap_v`); `fleet-state-snapshot-readers-selftest.sh` X reds on a field one side lacks | the same |
| `pane_current_path` (`slow`) | snapshot, from a read ≤ 90 s old — a row's cache key, an unstamped scratch's display key | snapshot, ≤ 90 s old, for the `worktree` column of a window that has no `@worktree` and is not a raw scratch; a raw scratch with no `@worktree` ⇒ the whole read is tmux's |
| does the session exist (`has-session`) | not asked | `status live` (the service holds a transport into it); «down» and every error are only ever tmux's own words |
| the attached clients (the park census: is a person watching) | not needed | **still direct: one `tmux list-clients`** inside the join — a client is not a window's fact and is not in the snapshot |
| `@repo` stamped from a worktree's git origin, `@fleet_id` minted, `@title_info` / `@wid` written | still direct (a write; once in a window's life) | still direct |

So a served panel render starts no tmux; a served `workers` read starts one
(`list-clients`) where it started two.

**How old can a served table be?**

- A change the caller was told of (a nudge; for the panel also what its window
  probe compares): never older than a direct read — `behind` sends that read to
  tmux. A change landing in the ~0.1–0.3 s between the caller reading its
  signals and the reader opening the file is in today's read and may not be in
  the snapshot; its own nudge starts the next read (the agent's extra beat
  within ~0.35 s, the panel's next read within `REFRESH`).
- A change nothing signals (a context reading, `@agent_status`, a window
  opened by hand — and, for the hub report, the tmux server dying): usually
  ≤ 1.5 s older than a direct read; at worst as old as the heartbeat bound,
  15 s, when the spinner is alive but not running (stopped, or stuck in its
  loop) — on top of the 15 s (`workers`) / 8 s (panel) these reads already
  wait for such a change today.
- A snapshot that is wrong and says live (a push lost): served to a reader
  that was told of nothing until the comparator's next look (≤ 60 s over the
  transport, ≤ 5 min by the full read), then `mismatch` — BREAK-IT
  `state-reader-wrong-live`.

Nothing on dispatch → wake → follow-up reads the snapshot: those are
operations, and an operation's read carries no hint.

**The counter.** `state/<fleet>/read-panel` and `read-workers`, rewritten in
place by each read that was offered the snapshot (builtins; no log line a
call): `served <n>` · `fallback <n>` · `why.<reason> <n>` · `last_served
<epoch>` · `last_fallback <epoch> <reason>`. Written only where the service's
directory exists. Two reads at once can lose a count; nothing is decided from it.

```sh
cat "${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}"/state/*/read-panel     # the task list
cat "${FLEET_CONF_DIR:-$HOME/.config/claude-fleet}"/state/*/read-workers   # the hub report
```

Written in the login's own settings file — `$FLEET_CONF_DIR/fleet.conf`
(`~/.config/claude-fleet/fleet.conf`; on a hosting machine inside its `[node]`
section), or `fleet.settings` beside it — one line, `FLEET_STATE_SNAPSHOT=0`.
The spinner's entry (`bin/tmux-spinner.sh`) reads the same chain as every
daemon — the install's `fleet.conf`, then those two, the last winning — so a
managed login, whose install is the root-owned runtime with no `fleet.conf` of
its own, sets them the same way; of the login's files only the names the
spinner's process tree reads from its environment are exported
(`spinner-conf-selftest.sh` holds the list). A file that is not shell to its
end is left out with one line on the spinner's stderr and the spinner starts on
defaults. **The values are read when the spinner starts**: nothing watches the
file, so a changed line takes effect when the spinner is started again — end
that login's `tmux-spinner.py` process (its pid is the snapshot's `writer`
line) and launchd / systemd / the node supervisor starts it again within
seconds, or wait for the next release switch.

### The shadow gate

A reader may move onto the snapshot only when, on the machine it will run on:

1. `comparisons` ≥ 500 with `mismatches` 0;
2. `rollovers` ≥ 1 (one release switch survived);
3. `hours` covers one working day's busy hours;
4. the fault drills are green — BREAK-IT `state-writer-killed`,
   `state-server-restarted`, `state-events-dropped`, and the readers' own
   `state-reader-wrong-live`, `state-reader-stale`.

## Holds inside a tick

A periodic tick that reaches the same verdict every minute from the same inputs
may remember the verdict and exactly the inputs it rested on, and skip the
expensive work while those inputs read the same — keyed on the tick's OWN read,
with a hard time cap, never on a signal from elsewhere that «something changed».
`bin/fleet-held-lib.sh` is the shared harness; each hold has one setting with
three positions, read from the login's own `$FLEET_CONF_DIR/fleet.conf`:

| position | meaning |
|---|---|
| `0` (default) | off: the tick is what it was. The kill switch |
| `report` | compute the skip, run the old path anyway, count whether the old path then changed anything the skip would have suppressed |
| `1` | skip for real |

| hold | setting · cap | skipped while unchanged |
|---|---|---|
| the reopen judge | `FLEET_CFG_RESTART_JUDGED` · `FLEET_CFG_RESTART_JUDGED_SECS` (3600) | `fleet_cfg_restart_why` for a finished session with no `@loop` that the tick cannot reopen whatever the judge says — the day ledger holds it, it was handed over within the idle span, or the tick's reopens are used up — task sessions included once their record's code is written down (`bin/fleet-cfg-restart.sh`, whose header lists every keyed input and every case it refuses) |
| a session whose work is over | `FLEET_CFG_RESTART_REAPED` · `FLEET_CFG_RESTART_REAPED_SECS` (3600) | `fleet_cfg_restart_why` for a finished session it answers `reap` for through `fleet_cfg_work_over` — its ID's result on this machine, or its task record closed — day ledger or not, Claude or Codex. One thing is not keyed: a record the hub re-opens with nothing local to say so, seen at the cap (`bin/fleet-cfg-restart.sh`'s header) |
| the ledger watch | `FLEET_LEDGER_WATCH_HELD` · `FLEET_LEDGER_WATCH_HELD_SECS` (600) | the per-window work of a pass whose window table, repo stamps and snapshot are what the last full pass read and wrote (`bin/fleet-ledger-watch.sh`) |

What a hold keeps, per login:

- `global/<tick>.held-report` — eight lines, rewritten by one rename at most once
  a tick: `would_skip` · `did_work` · `skipped` · `ran` · `first` · `last` ·
  `last_did_work <epoch> <window>` · `release <install dir name>`. The reopen
  tick's two files go on with `refused.<reason> <n>` lines: for every judgement
  that was not a skip, the first thing that stopped the hold (`open`, `task`,
  `no-prior`, `changed`, `verdict`, `transcript`, `cap`, … — the list is in the
  script's header), so «why is `would_skip` 0» is answered by the file. The totals
  are never reset, not by a release either (`<tick>` is `cfg-restart` /
  `cfg-restart-reaped` / `ledger-watch`).
- `logs/held-report.log` — one line only when a would-skip did work:
  `<epoch> tick=<name> window=<id> what=<names>`. Names only.
- `global/<tick>.held.<release>/` — the hold files, under the install
  directory's name: a new release's first tick finds none and runs in full. A
  hold file that is missing, unreadable or not exactly as written means «run in
  full».

A hold goes from `report` to `1` on a machine only when its counter there reads
`did_work 0` over at least 2000 `would_skip`, spanning one release rollover and
one working day. BREAK-IT `judge-hold-skips-changed`, `reap-hold-skips-changed`,
`ledger-hold-skips-changed`.

## Related

- **Context is the native agent's (the automatic layer is retired).** The `done`
  edge used to carry three automatic steps: a Stop-hook `block` steering a
  near-full session into `/fleet-handoff` (`FLEET_AUTO_HANDOFF_PCT` / `_TOKENS`,
  #330), an in-place `/compact` the fleet typed itself after asking for a recovery
  map (`FLEET_COMPACT_PREP_PCT`, capped by `FLEET_COMPACT_MAX`, resumed by
  `FLEET_COMPACT_RESUME`; #1269, #1316, #1441) and a warning for the hub pane
  (`FLEET_HUB_CTX_ACTION`, #1319). All three are gone: Claude Code and Codex
  compact their own context, and `/fleet-handoff` is run by a person or by the
  session itself. A conf that still sets one of those keys is not read —
  `fleet-conf.sh migrate` comments the line out and `fleet-doctor`'s `handoff`
  row names it. What `set-claude-state.sh`'s `done` branch still does for a
  context change is one stamp: `@agent_transfer_ready`, which releases a
  cross-agent transfer armed for that Stop.
- **Two rails stay (#571).** A **headless** `claude -p` child
  (`CLAUDE_CODE_ENTRYPOINT≠cli` — a worker's own helper) is not the pane's
  session, so `set-claude-state.sh` and `handoff-latch-reset-hook.sh` exit before
  touching any window option; and a manual handoff cycle's `/clear` is **held**
  while an attached client whose current window is this one has a keypress
  within `FLEET_HANDOFF_DEFER_SECS` (default 30 s). `SessionStart(source=clear)`
  also unsets `@ctx_pct`, the stale percentage of the session that just ended.
- **Before and after a compaction (#1321, #1266).** `PreCompact`
  (`bin/precompact-hook.sh`) writes a recovery map itself — facts only — to
  `fleet_recovery_map_path` (`<git-dir>/fleet-recovery-map.md`, or — a scratch
  with no git dir — `$FLEET_CONF_DIR/fleets/<sess>/recovery/w<window-id>.md`) and
  stamps `@compact_native`; `SessionStart(compact)` (`bin/refocus-hook.sh`)
  re-states a worker's charter with a "check the map" line — for a scratch, which
  has no charter, the map itself inline. `/fleet-compact-resume` prints the same
  map and git state on demand.
- **One ledger (#1320).** `logs/context-ladder.log` (beside
  `handoff-cycle.log`, same size cap — `FLEET_LADDER_LOG_MAX_BYTES`, default
  1 MiB) gets one tab-separated row per step, written by the script that performs
  it through `bin/fleet-ladder-log.sh`: `native-precompact`
  (`precompact-hook.sh`: reason `<trigger> saved` when the hook wrote the map,
  `no-map` on the hub), `restored` (`refocus-hook.sh`, reason `auto`),
  `handoff-complete` and `handoff-failed` (`fleet-handoff-cycle.sh`, with the
  context % from before its `/clear`). Columns — epoch, time, step, session,
  pane, window, ctx %, count, reason — are in the file's `#` header; an older
  file also holds the retired layer's rows (`prep`, `compacting`, `resumed`,
  `handoff-nudge`, `hub-warn`). `fleet-doctor`'s `context` row reads it: the last
  24h's compactions and handoffs, plus the live window with the fullest context.
- [ARCHITECTURE.md](ARCHITECTURE.md) — the shared-vs-per-fleet split and the
  many-fleets-on-one-machine model.
- [TERMS.md](TERMS.md) — definitions of collector / hub / task record.
