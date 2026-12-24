# claude-fleet

claude-fleet does two things: **subscription sharing** (one pool of Claude /
Codex subscriptions behind a credential proxy, metered per person) and a
**cloud runtime** for agent sessions (managed machines, one tmux window per
session, each in its own git worktree). A task is a hub record `T<n>` — it
belongs to a person, not a repo; GitHub only hosts the code, its branches, PRs
and CI (EPIC #4895). See `README.md` for the pitch and
`docs/dev/ARCHITECTURE.md` for the design.

## Installing / uninstalling this repo

**If the user asks you to "install", "set up", or "uninstall" claude-fleet:
Read [`docs/dev/INSTALL.md`](docs/dev/INSTALL.md) and follow it.** That playbook is the
full procedure — component table, install steps, daemon templating, uninstall.
Do not install from memory: read the doc and work from it.

## Where the docs live

`docs/README.md` is the index. `docs/public/{zh,en}/` is for people who USE fleet
(split by reader: self-host · hosted · member; `bin/docs-build.sh` renders it to
`tokenledger/hub/web/docs/` for `/docs/`, issue #3575); `docs/dev/` is for people who build it — design, protocols,
runbooks, BREAK-IT. A public page never links into `docs/dev/`. Research notes and
one-off drill / audit records do not go in the repo (issue #3576).
`bin/docs-links-selftest.sh` reads every link on every PR. Settings: every key is
`conf/fleet.conf.reference` (the one list, held by `bin/conf-surface-selftest.sh`); the root
`fleet.conf.example` is generated from it by `bin/fleet-conf-example.sh`.

## Conventions the code assumes

- **One fleet ≡ one tmux session ≡ one tmux server on its OWN named socket**
  (`tmux -L <session>`, issue #159). The socket LABEL is the session name (unique
  + sanitized per fleet). This is the **blast-radius rail**: a fatal signal from
  any worker — a stray `tmux kill-server`, an OOM-kill, resource exhaustion —
  takes down only *that* fleet's server, never the others sharing the machine.
  - Scripts run INSIDE a pane (Claude hooks, dash producers, the zoom/F9 binds,
    `commands/*.md`, every spawn) inherit the right socket via `$TMUX` — bare
    `tmux` is correct; new windows they open land on the same fleet's socket.
  - Scripts run OUTSIDE any session (the launchd/systemd daemons; `fleet-up`,
    `fleet-down`, `fleet-restore`) have no `$TMUX`, so they pass
    `-L "$(fleet_socket "$sess")"` on every call, and daemons fan out over
    `fleet_sockets`. See `bin/fleet-lib.sh`
    (`fleet_socket`/`fleet_sockets`/`fleet_list_windows_all`).
  - **No shared `tmux ls`.** Cross-fleet views iterate the sockets; the dash is
    per-fleet (scoped by `FLEET_SESSION`).
    **Ad-hoc sessions on the `default` socket are NOT fleets** — a fleet is created
    by `fleet-up` (which writes its conf + spins its socket).
  - **One fleet per login; there is no fleet switching** (EPIC #977, issue #980).
    Every repo a login works on lives in its one fleet, so moving between repos is
    the grouped `all` list; a heading picks where a new session goes (issue #1034
    removed the footer repo picker) — never a detach-and-reattach. Several fleets
    on one machine means several logins — the per-fleet sockets are what keeps
    them apart. Don't add a fleet picker, an other-fleet cue, or a spawn into
    another fleet: `dash-raw-session.sh` refuses one from a fleet pane.
- **The base checkout is edit-read-only** (hook-enforced): a worker edits inside
  its own `scratch-<N>` / `issue-<N>` git worktree and lands via PR; the operator
  dispatches from the hub and hands implementation to a worker. Never commit to
  the base checkout.
- **A task's agent owns its implementation and internal orchestration.** It may
  work inline or delegate research and code changes to native subagents,
  including native worktree isolation. Subagents remain part of that task;
  they do not require separate Hub tasks or Fleet worker windows. The task's
  agent integrates and validates their work. Coordinate edits when sharing a
  worktree; the base checkout remains read-only, and nested linked worktrees
  pass the existing Git identity checks in `hooks/base-readonly-guard.py`.
  `hooks/agent-guard.py` is a silent compatibility entry for older sessions;
  new hook tables do not register it. No subagent override is needed.
- **Any session may start independent tasks.** The `spawn` / `task` tools
  retain their session caps and claim dedup; they require no coordinator role.
  Internal orchestration belongs to the native agent and its subagents.
  Fleet Parent reporting, `await`, `children`, delegation and automatic question
  copies are retired. New tool lists omit them; old handlers remain for one
  version and answer explicitly without spawning, waiting or delivering.
  Explicit legacy `report` calls preserve only the caller's own result history
  and still verify merged PR evidence. Old `--win` hooks write nothing.
  Pending report payloads remain readable after retirement; they never become
  orphan reminders. Ordinary peer messages retain their existing transport.
  Historical Parent fields and message-address fallbacks remain migration work;
  do not introduce new Parent-dependent behavior or a replacement report bus.
- **A fleet hosts zero or more GitHub repos** (issue #788, switched on in #795),
  **every one put the same way** (issue #1937): `fleets/<sess>/repos/<slug>.conf`,
  ordered by `repos/.order` — `fleet-up.sh` and `bin/fleet-repo.sh add` both go
  through `fleet_repo_register`, `remove` is one road for any repo (the last too),
  and the fleet conf holds fleet-wide settings only. An old conf that still names
  `FLEET_REPO` (or only `FLEET_MAIN`) is not read (issue #4806) —
  `fleet_conf_repo_migrate` (`fleet-conf.sh migrate`, `fleet-up.sh`) moves it, and
  a selftest fixture writes `repos/<slug>.conf` + `.order`; a caller with no
  window reads the first repo. **There is no main repo.** A window's
  repo is `@repo` (`@norepo 1` = deliberately none), resolved ONLY through
  `fleet_repos` / `fleet_window_repo` / `fleet_load_repo_conf` — never an
  ad-hoc `git remote` parse — and every join is
  on (repo, issue) or (repo, branch), never a bare number or branch name. A
  window whose repo is unknown is skipped, never guessed. **An EPIC's parent is
  in one repo, its members may be in any hosted repo** (issue #1942): a member is
  (repo, issue) — `owner/name#N` in the charter's list, read through
  `fleet_member_ref` / `fleet_sub_issues`, never a sub-issue's `.number` alone. The
  hub opens in `$HOME`. **One repo is not a mode** (issue #1943, EPIC #1935): it
  is `fleet_repos` counting 1, so there is no "is this a multi-repo fleet?" test —
  the repo comes from `--repo`, else the window's own, else the fleet's only one,
  else the caller ASKS (`fleet_target_repo`, rc 4). **The rule that replaced the
  degenerate case: adding or removing a repo changes NOTHING for the sessions of
  the other repos** — their keys, dash rows, working directories, restore rows
  and ledgers stay byte for byte; any change here ships a selftest leg that adds
  a repo and asserts it. Code that still reads an old format carries
  `# compat-1v: 下一批删`. `bin/multirepo-e2e-selftest.sh` is the end-to-end check
  (`leaks: 0/9`, and its `(n)` leg is the rule).
- **Cross-session addressing has ONE resolver, and it refuses rather than
  guesses** (issue #1537, EPIC #1529 E8). A key (`issue-<N>` / `scratch-<N>` /
  `<slug>:issue-<N>`) becomes a window only through `fleet_win_for_key`
  (`bin/fleet-lib.sh`; `fleet_worker_locate` layers the cross-machine answer on
  it): rc 0 + the id, rc 1 NOTFOUND, rc 2 AMBIGUOUS with one stderr line — two
  windows answer, or a bare `issue-<N>` in a 2+ repo fleet (the key must carry
  the repo slug). A stamped `@worktree` is never second-guessed by the pane cwd. `fleet-await.sh`, `fleet-peer-send.sh`,
  `fleet-mcp.py`, the children digest, the hub relay and report-parent all
  go through it; never add a bare `@issue` / window-name scan beside it. A
  `<sess>:<idx>` position and a bare window NAME are not addresses:
  `fleet-peer-send.sh`, `fleet-answer.sh`, `fleet-permission.sh` refuse them
  (exit 2) — a closing window renumbers the index, tmux prefix-matches the name
  (`scratch-1` → `scratch-12`); ⌘P pins a row to its `@id` at the
  keypress. A pane reads ITS OWN binding through
  `fleet_pane_fmt`, never `-t "${TMUX_PANE:-}"`: an empty target is "the pane
  the operator is looking at", so inside tmux with no `TMUX_PANE` the read is
  nothing (and `fleet-brief.sh` sees no binding) — a popup has `$TMUX` but no
  `TMUX_PANE`, which is why `dash-popup.sh` hands it ours. An `@wid` handle no
  live window carries is refused by `fleet_wid_target` (nothing, rc 1) and every
  caller checks the rc. `bin/worker-locate-selftest.sh` F pins all of it.
- **A session's address is its lifelong IDENTITY, a key is only its name**
  (issue #1646, EPIC #1645 C1). Every spawned window carries `@fleet_id` (a UUID,
  minted once — `fleet_window_fid` mints lazily for an older window) and every
  road to another window carries it verbatim: fleet-restore (a `FID` row before
  the `WIN` row), fleet-migrate, fleet-move (the bundle's `<sid>.fleet-id`). A
  spawn stamps the parent's as `@origin_fid` beside `@origin`; resolve a parent
  through `fleet_origin_win` / `fleet_win_for_addr` (identity first, key second),
  never a bare `@origin` scan. `fleet_origin_heal` re-points `@origin` when a
  parent's key moves (dash rebind, the cleanup tick), so
  key-joined readers need no change. worker_id is `<fleet UUID>/<fleet_id>`
  (`fleet_worker_id`); `<fleet UUID>/<key>` stays a readable alias for one
  version (`fleet_worker_id_key` — a relay's `from`, a lease). `worker-identity-selftest.sh`
  pins it.
- **A session calls the fleet tools AS ITSELF: its credential** (issue #1809,
  EPIC #1813 C7). `fleet-session-wrap.sh` mints `FLEET_WORKER_CRED` per launch
  (`fleet-mcp.py --cred mint`, HMAC with `$FLEET_CONF_DIR/worker-cred/key`) and
  revokes it on exit; `fleet-mcp.py` verifies it on every call and refuses one that
  is expired, forged, revoked, from another fleet or from a pane that is not its
  session. It travels in the environment only — never an argv, file, config, log
  or tmux option; Codex forwards it by name (`env_vars`). No credential = the old
  marker path, logged `via=marker` in `logs/mcp-calls.log`. Spec:
  `docs/dev/FLEET-MCP.md` «Identity»; `fleet-mcp-selftest.sh` J pins it. **With the hub on**
  (issue #1810, C8), a credentialed `spawn`/`await`/`send` also hands its script a
  node-signed worker assertion (`FLEET_WORKER_ASSERT`, HMAC keyed with the node
  token's hash) that `ccquota place` / the relay carry; the hub verifies it (401),
  keeps it to that session (404) and writes `worker_id` into `fleet_audit` and the
  journal. No hub ⇒ nothing minted, no request (`fleet-mcp-selftest.sh` K).
  **The old road closes on the worker seat** (issue #1812, C10): `hooks/bash-guard.py`'s
  `_DIRECT_TOOLS` table maps each script a tool wraps to its tool, and a worker
  that runs one (or calls the mod's retired `mcp__fleet__fleet_*`) is logged to
  `logs/mcp-bypass.log` (`FLEET_DIRECT_SCRIPTS=log`, the default) or refused with
  the tool's name (`block`); `FLEET_ALLOW_DIRECT_SCRIPTS=1` is the hatch, the
  operator / scratch / a person's shell are never touched. **With the service
  mounted the mod registers no tool** (0.4.0); **a session launched without it**
  (`--plugin-dir` only, before #1828 — no `FLEET_MCP_SERVER=1`) keeps the mod's
  `fleet_status` / `fleet_spawn` / `fleet_await` as the FALLBACK (issue #2057,
  mod 0.4.1): registered from `fleet-mcp.py --spec`, every call forwarded to
  `fleet-mcp.py --call <tool> <json>` — the one implementation; the guard logs
  those `fallback`, never blocks them; a forward that cannot run answers «reopen
  the session (/fleet-handoff · claude --resume), or run the script by hand».
  Never write a second copy of a tool's schema or logic in the mod. Spec:
  `docs/dev/FLEET-MCP.md` «How a session gets it» / «The old road».
- **A spawn's parent is a LIVE session, or the spawn refuses** (issue #1355,
  EPIC #1645 C2). `fleet_origin_gate` (`bin/fleet-lib.sh`) runs in both spawners
  after `fleet_origin_canon`, before any window: a key no window answers to
  (`fleet_worker_locate` → `unknown`) or a caller inside tmux with no
  `$TMUX_PANE` and no `--origin` exits **4** with one stderr line, no window —
  an empty `@origin` there is "unknown", not "the hub". `--origin hub` is the
  operator; a backgrounded pass (`fleet_bg` / run-shell -b has no pane) states
  its origin explicitly. `fleet_epic_parent_key` has no EPIC-key fallback: no
  pane key ⇒ rc 1. `spawn-origin-gate-selftest.sh` pins it.
- **A recycled scratch number is a new GENERATION, not the old session** (issue
  #1538). `fleet_scratch_alloc <main> <base> <sess>` mints one per allocation
  (`children/.gen`, `fleet_key_gen`): the last holder's child ledger retires to
  `<key>.ndjson.<gen>` (no reader globs it), a child still running under the old
  holder has `@origin` moved to `@origin_retired <key>#<gen>`, a spawn stamps
  `@origin_gen`, and `fleet-report-parent.sh` files a report from an earlier
  generation to that retired book — never delivered, never relayed. Ledger rows
  carry `gen`/`child_gen`/`child_key` and `fleet_origin_map` skips a link filed
  by a previous holder. Issue keys are never minted; no `.gen` ⇒ byte for byte as
  before. The mod inbox is per server lifetime too (`fleet_mod_inbox_reset`).
  `fleet-children-selftest.sh` §3 and `origin-selftest.sh` D pin it.
- **Panel windows, not sessions.** Windows named `dash`, `plan`, `backlog`,
  `home` are treated as panels and excluded from the task list, the
  session counts, snapshots and restore. **The full-screen list retired**
  (issue #1533): by default no `plan` window is built — a fleet's resting window
  is `home`, a plain shell the task list draws beside (the ⌂ / F9 / prefix g keys
  that ended on it left the node with #1714; the old home/list scripts were deleted with #3732); adding a panel name means
  adding it everywhere `dash|plan|backlog` is spelled. **A window is told by its
  `@fleet_role` (home | panel | worker), never its name** (issue #1844): the
  person may rename any window, so home's heal, "is this a fleet" and the
  session caps read `FLEET_ROLE_FMT` + `FLEET_ROLE_AWK` / `fleet_win_role` (an
  unstamped window prints its name and falls back to the name rule), every opener stamps through
  `fleet_win_role_stamp`, restore reconciles by `@fleet_id` first, and a
  broken-out agent pane (`prefix !`) takes its window's `@` options along
  (`fleet-window-carry.sh`, the node conf's `window-linked[74]` hook). **The task list is the view's** (#3008): `fleet_view.py` draws
  the panel on the home machine; the thin client runs no local tmux or sidebar.
  **So are the bar, the popups and every key** (issue #1714): a node's
  `conf/tmux-attention.conf` binds tmux's stock keys only (its "stock restores"
  block re-spells the ones an older version overrode, so a conf reload converges)
  and its status line is one static `请用 fleet` hint (`conf/tmux-bar.conf`); the
  person's keys live in `conf/tmux-view.conf`. `dash-keymap-selftest.sh` leg 8
  pins both sides on isolated sockets — root and prefix on a node stay tmux's;
  **a key is added only in the 看台's own tables** (issue #3000, EPIC #2999 C2):
  `conf/tmux-view.conf` (loaded last, after the human layer) sets `user-keys[920..932]`
  and rebuilds `fleet-view` — a COPY of root first (tmux does not fall back to
  root for a key a session's key-table lacks, so the 看台's mouse is root's own
  bindings) — and `fleet-view-pfx` (⌃] + a letter: the phone's keys, `p` list ·
  `n`/`b` · `c` · `t` · `q`, off `dash-keymap.sh --panel switch view` — issue #3006)
  off `dash-keymap.sh`'s switch table (`fleet-quickopen.py view-keys`); over ssh
  plain `fleet` is the thin loop (a managed machine: `--local`, no ssh to itself),
  and narrower than 100 columns the list is full-screen; only a 看台 (`attach --thin`) wears
  that key-table, so a direct attach sees none of it. A 看台 changes session only
  through `bin/fleet-view-go.sh` (`fleet_view.go`, `logs/view-switch.ndjson`).
  C7's keys (issue #3004) are the same table's: ⌘N = a NEW session (issue #3119:
  `fleet_view.go_new` → `dash-raw-session.sh --no-repo`, then `go` onto it), ⌘T =
  `fleet-quick-dispatch.py --view` (the agent step, #1834), ⌘Q = OSC 7502 `quit`
  with the row's token on the client's tty + detach, ⌃\ (no ⌘ chord, bound by
  name) = the session's shell, a `@view_shell` window of the 看台. With no client
  tmux, `fleet ls / open / close / answer` and `fleet claude` run on the home over
  `fleet-thin.py --run` (`fleet-session-cli.py --home`); `fleet-view-c7-selftest.sh`.
  **Another machine's session is a window of the 看台 too** (issue #2751, C4): one
  per (machine, login) — `@fleet_role panel`, `@peer`, `@peer_view`, made at the
  attach (`view-peers`) or by the first go, its pane `fleet-peerlink.py pane` on
  C5's link into that machine's bare 看台 `<id>-via-<home>`; a go there is ONE
  channel (`fleet-remote-view.sh select`'s pre-lib fast path) + `select-window`,
  and the windows go with their 看台 (`rv_peer_sweep`). Never open a second ssh
  for it; `fleet-view-peer-selftest.sh`, BREAK-IT `peer-window-*`. Every peer
  window of every 看台 shares that ONE link, so one whose 看台 has no client (kept)
  closes its channel after `FLEET_PEER_IDLE_SECS` and reopens it when a client is
  back — a screen nobody watches never queues ahead of the watched one's keys
  (BREAK-IT `peer-window-idle-floods-link`).
  The one exception only TAKES AWAY (issue #1840): `conf/tmux-node-human.conf`
  (fleet-human), loaded at the end of the node conf and again AFTER the person's
  `~/.tmux.conf`, unbinds prefix x & $ < > and swaps the pane's right-click for a
  read-only menu (`fleet-human-menu.sh`) — no key on a node deletes or respawns a
  session. One deleted anyway (`:kill-window`) comes back on the next tick:
  `fleet-restore.sh --auto` reopens an unfinished `@fleet_id` that vanished
  unmarked, and every closer the fleet runs on purpose (reap, ⌃x, q, move, stop)
  marks it first with `fleet_win_retire` — a new one must too.
- **A view session shares the fleet's windows; never scan or name them bare**
  (issue #1489). A shell or proxy client of this machine (`fleet-remote-view.sh
  attach` with a view id) attaches to a GROUPED session of its own,
  `<fleet>@view-<id>` — same windows, its own current window — so two people
  looking at one machine each see the row they picked. tmux then holds every
  window under two session names: `list-windows -a` lists it twice, and a bare
  `#{session_name}` resolved from a window / pane / `$TMUX_PANE` names whichever
  session was active last — a shell typing on mac-a would make every hook in every
  worker pane resolve to its view. So every scan goes through `fleet_lw`
  (`bin/fleet-lib.sh`; `fleet_lw_fmt`/`fleet_lw_filter` for a command sequence,
  inline copies in `tmux-spinner.sh` and `fleet-alerts.sh` KEPT IN SYNC), and
  every window→session read uses `$FLEET_SESSION_FMT`
  (`#{?#{session_group},#{session_group},#{session_name}}` — a group is named
  after the fleet session it was grouped onto), in conf hooks too.
  `fleet-view-session-selftest.sh` lints both and pins the degenerate case: with
  no view session every output is byte for byte what it was. A view session is
  never a fleet (`fleet_is_view_session`): restore and the collector skip it, and
  `fleet-window-reap.sh --hook` ignores the unlinks its going fires.
- **"A client is attached" is not "a person is watching"** — a fleet server
  carries the fleet's own resident control-mode client (`Control` in
  `bin/fleet-render-watch.py`, one per fleet, held by `tmux-spinner.py`), attached
  all the time. Whose client is a person's has ONE rule, the render watch's own:
  internal = control mode AND named by a `<socket>.render-<pid>` marker (pid,
  created, the socket's dev/ino); every other client is a person's — an unmarked
  control-mode client too (iTerm2 `tmux -CC`) — and what cannot be read is a
  person. A reader that means a person asks `fleet_person_clients [-t <target>]
  <format> <tmux words…>` (`bin/fleet-lib.sh`: the people's rows in `_FLEET_PC`,
  rc 0/1/2) or `fleet_clients.fmt` + `fleet_clients.persons` (`bin/fleet_clients.py`)
  — each is the caller's one `list-clients`; never a bare `list-clients`,
  `#{session_attached}` or the socket's u+x. `bin/person-clients-selftest.sh` runs
  every moved reader on a real server in four states (none · person · internal ·
  both) and carries the census: a new reader of the attached clients reds until
  it is classified there. The detached-attention escalation keeps the old
  any-client test unless `FLEET_ESCALATE_PERSON_ONLY=1`. BREAK-IT
  `internal-client-read-as-person`.
- **Every session opens through `bin/fleet-session-wrap.sh`, and the fleet never
  stays down** (issue #1784). Spawners, restore, migrate, move, transfer and a
  sleeper's wake all launch the wrapper (never `fleet-claude.sh`
  directly — `session-wrap-selftest.sh` A lints it; `# wrap-ok: <why>` excepts a
  line). Claude's display name is the window name, passed as `--name` by
  `fleet-claude.sh` on every launch, including restore and fork, so the prompt-box
  footer keeps its name after a restart. An explicit `--name` / `-n` wins;
  empty or `resume-*` placeholder names are skipped, and Codex gets no name flag.
  When the agent exits the window stays on a recovery page
  (`@claude_state=exited`: ↵ resume the same id · r new · q recycle); a fleet-made
  exit stamps `@wrap_quiet` before its `/exit`. A node server runs `exit-empty off`
  with a resident `home` window, and the diskguard tick's `fleet-restore.sh --auto`
  rebuilds a fleet whose session vanished — admit-gated, unfinished sessions only,
  never one `fleet-down` took down (`restore.down`). claude / tmux are found off a
  bare PATH by `fleet_find_tool` / `fleet_path_fill`; `fleet-doctor`'s `tools` row.
- **A running EPIC batch does NOT hold the install — one mark PER BATCH, and a
  batch may span versions** (issues #953, #2062, #2934; EPIC #2074 C1).
  This is legacy compatibility: EPIC commands and the dedicated driver are retired.
  Older sessions used `bin/fleet-epic-heartbeat.sh` to stamp
  `$FLEET_CONF_DIR/global/epic-running.d/<repo slug>-<N>` (`_-T<n>` for hub tasks,
  issue #4957) every tick and at the end clear ONLY their own mark
  (`--clear <N>`; a bare `--clear` refuses while several batches are marked);
  `fleet_epic_running_fresh` / `fleet_epic_holding` (`bin/fleet-lib.sh`) are the
  readers. **The hold is off by default** (issue #2934, the 发起人's call): a
  switch moves `current/` and the daemons, never a running session, so
  `fleet-install-sync.sh` and `fleet-node-update.py` switch to a new stable even
  mid-batch (state `epic: off (不挡) …`, `status` `hold    off`). Batch
  version history from older drivers remains readable through
  `bin/fleet-epic-floor.sh show <EPIC>`; their reports printed 「本批跨了 K 个版本」 (`show`). `FLEET_EPIC_HOLD_CAP_SECS=<secs>` opts back
  into the old capped hold: a batch WITH WORK (#2247: `--live` / `--inflight`,
  `live 0` + `inflight 0` = idle) defers the tick BEFORE the switch, for at most
  that long on ONE clock per login / machine (#2843), then switches and notes it
  on each holding EPIC. Every install records when it first
  saw stable (install-sync `stable_since`, the updater's `target_seen`) and
  `fleet doctor --installs` prints 「落后 Nm」, WARN past 30 min. Pinned by
  `install-sync-selftest.sh` O/O2/O3, `fleet-node-update-selftest.py` F,
  `fleet-installs-selftest.sh` L, `fleet-epic-floor-selftest.sh` and BREAK-IT
  `epic-hold-default` (+ the opt-in drill `epic-hold-uncapped`).
- **A new way to break the fleet gets its row and its drill BEFORE its fix**
  (issue #1786). `docs/dev/BREAK-IT.md` lists every known way (方式 · 后果 · 自愈方式 ·
  演练); `bin/fleet-break-it-selftest.sh` (+ `-2-` for its second half, #2955) does each one for real on isolated
  sockets and a sandbox HOME and prints `PASS <id> <secs>s ≤<cap>s`. One row ⇔
  one `drill_<id>` (the test reds on either side missing); a way fixed in another
  repo is `登记：<ticket>`, listed, never drilled. Found a new one: add the row
  + drill, watch it go red, then fix.
- **A red CI check is SAID, never filed** (issue #4898, EPIC #4895). The automatic
  reporters — `fleet-train-quarantine.sh`, `fleet-durations-drift.sh` —
  run `bin/fleet-ci-say.sh` (a `FLEET_*_FILER` seam of the same argv): the title and
  body on the run's summary page and one `::warning::` under the key a filing used
  (never a sha: `flaky-<test>`, `selftest-quarantine.<test>`), no issue, no URL;
  `fleet-macos-watch.sh` raises one `breakage` alert per red run (plus macOS'
  once-per-streak held-back alert); a red nightly is its run's red. A fix is
  dispatched as a task (`task` tool) by whoever decides to. **Nothing patrols**
  (issue #4900); an orchestrator does not patrol.
- **Stable moves only past the old-session replay** (issue #2075, EPIC #2074 C2).
  A session launched before a release keeps what it read at its start — the hook
  table, the mod's tool list, the MCP servers' tool lists — and runs everything
  they name from the NEW `~/.claude/fleet`; a looping scheduler is never reopened.
  `bin/fleet-oldcfg-replay.py` replays `stable`'s three files against the target
  tree in a sandbox (every hook command once per event with a minimal event JSON,
  every mod tool through the new `tools.ts`'s `TOOL_RE` + `fleet-mcp.py --call`,
  `tools/list` of every server old against new), and `fleet-stable.sh move`
  refuses on a finding (reason `oldcfg:`; `--force` moves anyway and logs one line
  in `logs/stable-move.log`) — a replay that cannot run refuses too. So a change
  to any «fixed at start» part keeps #2068's four rules for at least one version
  (CONTRIBUTING «老会话兼容», the PR template's line): a deleted / renamed tool
  keeps a handler (forward it, or say how to reopen), a deleted / renamed hook
  script keeps a forwarding shell or exits 0 quietly, a new guard also works
  through an entry the old table already calls, an MCP change as a tool.
  `fleet-oldcfg-replay-selftest.sh` J replays the repo's own table against its
  live tree on every PR, so a hook that cannot run in the sandbox is red there,
  not at the operator's release; old == new is GREEN at once. docs/dev/BREAK-IT.md
  row `oldcfg-deleted-hook`.
- **An old session is either 会坏 or merely 旧, and the fleet can tell which**
  (issue #2076, EPIC #2074 C3). Every launch writes its START down — the hook
  table it was handed, the mod tools it registered, its MCP servers —
  content-addressed as `$FLEET_CONF_DIR/agentcfg/<sha>.json` (`@agent_cfg_manifest`,
  written by `fleet-agent-team.py session` beside the `@agent_cfg` fingerprint).
  `bin/fleet-oldcfg-check.sh <manifest>` judges it against the live install with
  the release gate's OWN functions (`fleet-oldcfg-replay.py --manifest`:
  `hook_paths_missing` / `tool_handler` / `mcp_scripts_missing`, static): gone ⇒
  `broken` (exit 2), merely new ⇒ `stale` (1), identical ⇒ `ok` (0); no manifest ⇒
  `stale`, never broken. `--sweep` (the collector's `agentcfg` phase, install-apply's
  `oldcfg:` step) writes `global/agent-cfg.broken`, the ONE list `fleet_cfg_state`
  consults (`fleet_cfg_broken_load`; a 4th/5th arg `<session> <window id>`): a
  stale/renew window on it reads `broken` — red 会坏·需重开 on the sidebar and the
  hub list, the doctor's `agentcfg` row counts it apart and WARNs, the idle reopen
  treats it as stale. Never compute broken anywhere else, and never from an `ok` /
  `unknown` window. The `oldcfg:` step NAMES the broken and the looping stale
  sessions (window · repo · issue · state) and reopens none (#2068 B). BREAK-IT
  row `oldcfg-broken-unmarked`; `fleet-oldcfg-check-selftest.sh`.
- **A person's task is a hub record, never an issue** (issue #3325, EPIC #3178;
  #4898). ⌘P's words go out as a task (`fleet-compose.py` →
  `fleet-client-place.sh --task --via ⌘P`): the hub writes `T<n>` in `fleet_tasks`
  (`hub/store/fleet_tasks.go`) BEFORE it places the start, then fills it from
  the answer (machine · login · worker_id · key · state). A task that chose a repo
  is a `new` start that opens on the record (`dash-raw-session.sh --repo --task`); a
  task with no repo is the record alone — a node that says `CapTask` is sent
  `task: T<n>` and stamps `@task`. There is no other place a task lives: no
  GitHub issue is opened for it (#4898) and the hub keeps no ticket layer (T477). The top bar shows `#N`, else `T<n>`; the
  hub's 任务 page (`/tasks`) lists them. No `task` asked, or a node without
  `CapTask`, or no hub ⇒ byte for byte as before (`TestTaskOffAddsNothing`).
  **Agents write the same task record from a machine** (issue #3330):
  `bin/fleet-task-record.sh` (`/v1/node/tasks`, the node token on curl's stdin) —
  the `task` tool opens the record FIRST, and a development task
  is that record alone (issue #4897, EPIC #4895 批 0): its session opens in a
  worktree of the repo bound to `T<n>` (`dash-raw-session.sh --repo --task`,
  `@task` + `@task_flow 1` before the agent starts, the worktree's git dir marked
  `fleet-task` — `fleet_worktree_task`), `fleet-worker-start-hook.sh` gives the
  person one grey line naming `T<n>` and the agent nothing (T1470), and every reaper
  reads «over» as the record closed (`fleet_task_closed`, `fleet_task_control.py
  closed`): fleet-cleanup-idle.py's task route (`merged` = record closed),
  fleet-cleanup.sh's completion gate and worktree-autoclean.sh for any session
  that carries a record. Sessions retain the issue-operation ban (#4898), held
  by a rail since T1470: `hooks/bash-guard.py` refuses a session's `gh issue`
  writes and the GitHub MCP issue writers (BREAK-IT `worker-issue-write`).
  The sole exception: in GuangZhouShanyouGame/24haowan-monorepo, a session may create a GitHub issue labeled release-fragment only through the repository tool `node tools/cd/fragments-migrate.js --new <file.md>`, then update that issue body according to `doc/release-ledger/fragment-schema.md`. Claiming issues, posting progress comments, closing issues, and creating ordinary issues remain forbidden; this exception does not apply to any other repository.
  Task dispatch files no issue (issue #4898, 批 1): no hub ⇒
  `fleet-task-record.sh dispatch` exits 3. A session's `ask` and park write
  「问过你」 / 「停放」 on its own record. Parent/report/await coordination and
  EPIC driver entry points are retired; existing relation fields remain readable
  until their writers are removed. **A session with no issue
  is parked and remembered by its record** (issue #3387): a park books it as `T<n>` (stop by `fid:`, no GitHub write, 「停放」 on the record alone, wait
  `task:T<n>`) and wakes it through
  `dash-raw-session.sh --resume <sid> --seed-file … --task T<n>` (its kept scratch
  worktree via `--worktree`, else `--no-repo`); the history ledger's col 15 is the
  `T<n>` (a Claude row fills 12–14 with `-`), its title the `@task_line` words, and
  `list` / `rows` mark the row `T<n>` — resume stays by the session key.
- **A session's first turn is the person's own words; no flow is injected**
  (issue #3331, EPIC #3178 ⑧; the claim left with #4898, the flow with T1470). `dash-issue-session.sh`
  seeds a Claude worker with `--words-file` (else the issue's title) — shown as typed —
  and stamps the window `@seed_words` before its agent starts: the words and the
  stamp go together or not at all. `bin/fleet-worker-start-hook.sh` (SessionStart,
  `startup` only) reads the stamp (or `@task_flow`) and answers one grey
  `systemMessage` line (「fleet-worker · <repo> · 单 #N」 / 「… · 任务 T<n>」) and NO
  `additionalContext`: Claude Code's default behaviour, with the repo's own
  CLAUDE.md, is the guidance (T1470). fleet-worker's body stays empty. What the
  fleet must hold is a rail, never a sentence: the base checkout
  (`base-readonly-guard.py`), the issue ban (`bash-guard.py`). How a repo lands
  work (PR, merge on green) is that repo's CLAUDE.md or the person's words. A no-repo task, a scratch, a Codex worker or
  `FLEET_SEED_WORDS=0` ⇒ no stamp: the flow rides the first turn as plain words.
  `seed-words-selftest.sh` + `dash-issue-session-prompt-selftest.sh` pin it.
- **A session says when it may be closed: `@reap_policy`** (issue #1902). Chosen
  at spawn (`--reap` on both spawners, the `spawn` tool, the client's new-session
  question 「什么时候回收？」 → hub `reap` → the node's `worker_start`), changed by
  `bin/fleet-reap-policy.sh` (the `set_reap` tool, the sidebar's 改回收方式…):
  `merged[:<dur>]` · `done[:<dur>]` · `idle[:<dur>]` · `loop-end` · `at:<time>` · `keep`.
  `bin/fleet_reap_policy.py` is the one grammar. New ordinary tasks share
  `idle:2h` and the existing safe park gate regardless of creator, agent or web
  origin (T970); explicit test probes retain `done:1m`. Legacy origin arguments
  remain accepted without role privileges. PIN only changes list order, never
  writes keep, and does not alter automatic retention. Existing policies,
  including a session-set or ambiguous old keep, remain effective until changed.
  No missing-result reminder or closing timer is created. Controlled tasks only
  park automatically, preserving their binding/history/worktree; acknowledged
  parking releases native processes and running capacity. Legacy merged policies
  still use ordinary history, native Loop/background and resumability checks,
  without a driver bypass. User stop is independent of these automatic rules.
  The restore map carries `REAP<TAB><fleet_id><TAB><policy>` and inventory carries
  `reap=`. No policy retains the legacy route for that session's kind.
  `fleet-task-retention-defaults-selftest.py`, `fleet-cleanup-idle-selftest.py`
  and `reap-origin-selftest.sh` pin these rules.
- **A custom session is ONE standard agent file** (issue #3122, EPIC #3111 C11).
  A spawn names it — `--as <name>` on `dash-issue-session.sh` / `dash-raw-session.sh`,
  the `spawn` tool's `agent` — and `bin/fleet-agent-def.py` (the one reader) finds
  it the way Claude Code does: the checkout's `.claude/agents` (nearest up to the
  repo root) > `~/.claude/agents` > an installed plugin's `agents/` (asked of
  `claude plugin list --json`, cached per change); the frontmatter `name` matches.
  `fleet-claude.sh` starts `claude --agent <name>` — Claude Code reads the model,
  tools and body itself (a body REPLACES its system prompt; an empty body keeps
  it), the file's `model` is the FLEET_MODEL default so the cap still applies — and
  stamps `@agent_def` · `@agent_def_sha` · `@agent_spawn`. Codex reads the same
  file: body → `-c model_instructions_file` (a content-addressed copy under
  `$FLEET_CONF_DIR/agents/`), `fleet.codex_model` → `-m`, no tool list. A Claude
  Code without `--agent` (`fleet_claude_has_agent_flag`, kept per binary) gets
  --tools / --disallowedTools / --append-system-prompt-file and the doctor's
  `agentdef` row. The fleet adds ONE frontmatter key, `fleet:` (reap · repo · agent
  · codex_model · codex_effort), filling what the spawn left open. Named but not
  found or unreadable ⇒ the spawn refuses before any window, naming the file
  (BREAK-IT `agent-file-broken`). No `--as` ⇒ the shipped `fleet-worker` when it
  is there, else a plain session given the task. The core ships
  `conf/agent-defaults/claude/agents/` (fleet-worker) into
  `~/.claude/agents` through
  install-apply's `agent files` step (`fleet-agent-def.py ship`): written once,
  following the release while still the fleet's bytes, never touched once edited
  (the person's override) or deleted (`agents-shipped.json` remembers); one the
  core stops shipping is retired while still the fleet's bytes. **The EPIC driver and plan/run/report entry points are retired.**
  Their one-version compatibility entries cannot start old automation; generic
  task planning remains available. Historical batch fields and lifecycle readers
  are being removed separately, not replaced with a coordinator. Every window may
  spawn (issues #4591, #4703) — a file's `spawn` grant (`@agent_spawn`, off
  `fleet-agent-def.py spawn-tools`) is recorded, never a gate; the old `--role`
  spelling and `@fleet_role_def` are read no more (#4790).
  `fleet-agent-as-selftest.sh`, `spawn-origin-gate-selftest.sh` F.
- **This repo is a plugin marketplace; the optional parts are its plugins**
  (issue #3112, EPIC #3111 C1).
  `.claude-plugin/marketplace.json` lists the core `fleet` (source `./`) and
  `plugins/fleet-browser` · `fleet-infra`, each a standard plugin (skills ·
  commands · agents · hooks/hooks.json · .mcp.json). **Nothing installs them but
  Claude Code's `/plugin`** (`claude plugin install|uninstall|enable|disable`);
  the fleet records nothing — `bin/fleet-plugins.py` is the one reader of `claude
  plugin list --json`. A hosting login's install-apply (`plugins` pass) only adds
  the marketplace from `~/.claude/fleet` as spelled (it follows every version
  switch; a managed link tree adds `<runtime>/current` instead — install copies
  no symlink leaving the marketplace), except carry-over: a part that moved into a plugin and is still
  installed on that login installs its plugin, so a fresh login has none. A
  plugin carries no script — its hooks / MCP commands run `~/.claude/fleet/bin/…`
  — pins a semver `version`, and bumps it whenever its files change (an installed
  copy updates on the version; the doctor's `plugins` row says 落后). Their parts
  never go back into `skills/`, `commands/` or the agent bundle.
  `fleet-plugins-selftest.sh`. **Codex reads the same plugins** (issue #3123,
  C12): it has no /plugin, so `bin/fleet-codex-plugins.py sync` (the Codex
  launcher before every launch, install-apply after the agents pass) follows what
  Claude has installed AND enabled — skills linked as `$CODEX_HOME/skills/fleet-plugin-*`
  (Codex lists them `<plugin>:<name>`), plugin commands as marked adapter skills,
  `.mcp.json` servers as ONE marker block at the end of `config.toml` (fill only,
  the rest byte for byte), hooks.json merged by `fleet-hooks-emit.sh --plugin-dir`
  through `hooks/codex-map.json` (PreCompact dropped). It only ever removes
  `fleet-plugin-*` it made; none installed ⇒ nothing written. What Codex cannot
  carry — mod modules, PreCompact, an agent file's `tools`, /plugin — ends the
  doctor's `plugins` row. `fleet-codex-plugins-selftest.sh`.
- **A remote session's browser is the person's, by opt-in: the `fleet-browser`
  plugin** (issue #3236). Off unless installed + enabled on the login that runs
  the sessions (`bin/fleet-browser.sh on|off|status` wraps `claude plugin`;
  Claude Code's `enabledPlugins` is the one record). On: the launchers export
  `BROWSER=bin/fleet-browser.sh` (a plugin cannot set its agent's env — the one
  exception), its SessionStart hook puts the same into `CLAUDE_ENV_FILE`, and
  `fleet-open.sh --browser` reads an OAuth page's loopback `redirect_uri` port
  (`cport`, fleet-open-addr.py) — a thin 看台 here gets OSC 7502 `open` with its
  token, a leased client the hub action's `cport`; either forwards THAT port as
  itself over its own ssh, says one line, logs `forwards.log` and closes when the
  callback server is gone or at `FLEET_OPEN_CALLBACK_SECS` (`bin/fleet_open_fwd.py`,
  the one bookkeeping). Off = no BROWSER, no cport, byte for byte.
  `fleet-browser-selftest.sh`.
- **A person talks to ONE conversation from a browser: `bin/fleet-webchat.sh`**
  (issue #3567, docs/dev/WEB-CHAT.md). `extras/web-chat/server.mjs` runs the Claude
  Agent SDK as the login — by default as the login's registered service
  (`enable` / `serve`, issue #3643) listening ONLY on `webchat/chat.sock` (0600,
  dir 0700; no TCP, no cookie, no admin.token — the node's relay is the way in;
  a budget 403 is one `{t:"error", code:"budget"}` line); the old road, on
  127.0.0.1 only (no option widens it), is OFF unless `FLEET_WEBCHAT_LOCAL=1`,
  behind a one-time link minted with a 0600 `admin.token` → an HttpOnly cookie; one
  conversation per person (`webchat/conversation.json`), compacted between turns
  or relayed to a new session (`chain`), never a list. On demand (issue #3647): the
  node opens it with the daemon's `service ensure --name webchat --wait 3` (register ·
  start · wait for `/healthz`); 2 h with nothing to do it exits 75, which the daemon
  keeps `idle` (never restarted, never `down`) until the entry is rewritten; every
  session's transcript is copied into `webchat/transcripts/` so `service move` carries
  the conversation and a server under a new home puts it back (BREAK-IT
  `chat-home-moved`). Each turn's `claude` gets a
  `fleet-session-cred.sh mint` session credential in its environment only — the
  pool's proxy picks and meters, as for `fleet-claude.sh`. The model allowlist is
  `lib.mjs`'s `MODELS`, enforced by the server. The page (issue #3637) is
  `extras/web-chat/ui` — React + shadcn/ui + assistant-ui, stock components only,
  the look `@import`ed from the ONE theme package `extras/fleet-theme/`
  (issue #3924: site, chat and console share it; `fleet-theme-selftest.sh` reds on a
  colour / font family / logo defined elsewhere); its build `ui/dist` is committed
  and served as is (CSP self, no CDN), and CI `web-chat-ui` rebuilds it from the
  lockfile and reds on a stale dist. `fleet-webchat-selftest.sh`.
  **A person reaches it as the console's front page, `/app`, and the hub never
  runs it** (EPIC #3642, docs/dev/WEB-CHAT.md «经官网»; `/chat/` is only a 301 to
  `/app` since the old console went, issue #3939): `/v1/chat/*` sits behind
  `viewerOnly` (an account only, each person only their own — an admin too, D5);
  the hub finds the person's home (`EntryHomeOf`; none ⇒ 409 `no_home`, down ⇒
  503 `home_down`, never another machine — D2) and sends `chat_relay_open
  {relay_id, secret, login}` to that login's agent only (`CapChat`), which dials
  back, verifies the first frame's `X-Fleet-Person` (signed with the login's node
  token hash) and only then connects THAT login's socket — the target is fixed.
  The page is the console's (`extras/web-console`, packed by
  `bin/web-console-pack.sh`); its budget bar reads the person's own `/v1/me/usage`.
  BREAK-IT `chat-relay-wrong-person` · `chat-socket-other-login` ·
  `chat-budget-bypass` · `chat-home-moved`.
- **The web talks to SESSIONS through ONE gate: `bin/fleet_session_gate.py`** (task
  HHV0, 会话合一 ①). A sentence from the page (`/api/say` on the home's chat
  service, by the window's `@fleet_id`) is written to disk with its own delivery id
  BEFORE it is handed over, and becomes the session's next turn — Claude through the
  mod's conditional accept `idle.v2` (no turn running, no draft, no /clear since,
  checked again at the engine's entry; mod ≥ 0.7.0, `@mod_accept idle.v2`), Codex
  through its own queue; refused ⇒ queued and retried, unanswered ⇒ settled by its
  receipt, never posted twice. Every origin uses the same idle parker (C1), only
  on wrappers stamped `@park_wrap_ver=1` (`FLEET_SESSION_PARK_IDLE`, 5 min;
  unattended also 5 min after the cache probe, 1 min opt-in): its agent
  exits in its own window, the window / ID / conversation / session credential stay
  and it reads idle; `fleet-session-wrap.sh` `park_hold` resumes the same
  conversation on a wake (the sentence the start's first turn, a seed claimed by
  rename) or when a person looks at the window. Never parked while answering,
  asking, holding a job, with words waiting or watched. Native `park.v1` proves
  the prompt empty; the 7501 relay refuses /exit if keyboard bytes arrived after
  that proof. `fleet_park_wake <fid> --why ... [--seed-file ...]` is the one wake
  road. `logs/park.ndjson` records actions only. Inventory col 36
  `cantalk=`, col 5 `parked`. `fleet-session-gate-selftest.py`, BREAK-IT
  `park-while-watched` · `wake-timeout`, docs/dev/WEB-CHAT.md «会话合一 ①».
  **A parked window is three processes and no fork while it waits**: the pane's
  shell, the wrapper, the hold page. `park_hold` stops the wrapper's Ctrl+Z guard
  (`nostop_stop`, back with the agent: `nostop_start`), and the page asks tmux for
  `@park_wake` only when its fid directory's mtime moved — so whatever stamps
  `@park_wake` calls `fleet_session_gate.wake_poke(fid)` AFTER the stamp (the
  page's own poll, `FLEET_PARK_WAKE_POLL_SECS`, is a 5-minute safety net). BREAK-IT
  `park-holds-procs` · `park-wake-unseen`. A tmux server that lost its socket to
  a second server is out of every tool's reach, parker and cooler included:
  `bin/fleet-tmux-orphans.py list` (read-only) / `release` (a person's call),
  BREAK-IT `tmux-server-orphaned`.
- **Orchestrator / EPIC driver platform entrypoints are retired.** The core
  installs only fleet-worker. `fleet-agent-def.py check-role` / `launch` refuse
  old platform role names with `ROLE_RETIRED` (exit 3); callers must not fall back
  to a plain session that executes an old driver seed. Old EPIC commands have
  no entry point: the whole `fleet-epic` plugin (its commands, the
  `/fleet-task-plan` design page, the epic-page skill) is gone (T1689), and
  install-apply's `plugins` pass uninstalls a copy a login still has. Ordinary
  Task agents use native Subagents or inline work. User
  edits to old agent files are retained, and existing session history is not
  removed. Historical addressing remains during D/E migration:
  **The shared parts know no role**: a session with no
  key of its own (a template opened bare, a person's no-repo session) answers to
  its IDENTITY — `fleet_origin_key` / `fleet_window_okey` print its `@fleet_id`
  (home and the panels: nothing), so its children report to it;
  `agent:<name>` (`fleet_win_for_agent`, by `@agent_def`) addresses the session
  started from that agent file, and `fleet-peer-send.sh` gives a message to
  nobody-runs-it to the sender's parent, else the person's reminder — never exit
  0 unheld. `keyless-parent-selftest.sh`. `plugin.json`'s `"agents": []` only
  keeps the repo root from registering agent files as plugin subagents. A
  stalled dialog is answered only through `bin/fleet-dialog-answer.sh` (`--by
  session`; its trail is the 代答记录 `fleets/<sess>/answers/answers-<day>.md`).
  `dialog-wait-selftest.sh`.
- **New code never forks on an agent's name — it asks the adapter table**
  (EPIC T580). What really differs between Claude and Codex is one row per agent
  in `bin/fleet_agent_adapter.py` (`ADAPTERS`; shell readers source the generated
  `bin/fleet-agent-adapter.sh`): never write `[ "$AGENT" = codex ]` — a step one
  agent lacks is a value saying so, a new difference is a new column. Every column
  and why it differs, plus what only Codex has (app-server, TOML, rollout, usage):
  `docs/dev/AGENT-ADAPTER.md`.
- **Navigate by name, not index.** The home window is placed at the lowest
  index once, at spawn; numbers still shift when a window closes
  (`renumber-windows on`).
- **The 看台's keys have ONE table, `bin/dash-keymap.sh`** (`--panel switch`):
  each ⌘ chord's private code and the ⌃] letters; `conf/tmux-view.conf`,
  `fleet_view.py`'s key tables and the iTerm2 profile (`fleet-iterm-profile.py`)
  are built from it, `dash-keymap-selftest.sh` holds them together.
- **Never run destructive tmux on the live server**, and test tmux tooling on an
  **isolated socket** — `tmux -L scratch …`, or the `-S <sock>` PATH-shim pattern
  the selftests use (`bin/hub-session-selftest.sh`). A delete aimed at a FLEET's
  server (kill-server / kill-session / a session's kill-window, on `-L <fleet>`
  or the ambient one) is refused by ONE rule, `bin/tmux-shim/tmux` (issue #1841):
  `fleet-session-wrap.sh` puts it first on every agent's PATH, and
  `hooks/bash-guard.py` asks it
  (`FLEET_TMUX_SHIM_CHECK=1`) before a Bash statement runs — a login shell's
  path_helper reorders PATH. A test server and the fleet's own scripts pass;
  `FLEET_ALLOW_TMUX_DESTROY=1` passes a deliberate destroy through.
- **Load experiments go through `bin/fleet-loadgen.sh` — never a hand-written
  `trap`** (issue #697). Putting the box under CPU pressure is legitimate work
  (#691/#693 exist to ask whether a real-time assertion survives a busy machine);
  the hand-written `(while :; do :; done) & … trap 'kill $BURN' EXIT` form is
  what is not. On 2026-09-15 that snippet leaked 8 spinning zsh processes — the
  trap never fired, the trailing `kill` was never reached, and they lived 3h20m
  at ~70% CPU each as `PPID=1` orphans, took the machine to load 108 until `ps`
  itself timed out, wedged both daemons, and poisoned the evidence in an
  unrelated issue (#682). A trap lives in the PARENT, so anything that kills the
  parent outright takes the cleanup with it. `fleet-loadgen.sh` moves the
  deadline into each BURNER instead — a kernel `alarm(2)` armed before the exec
  (preserved across `execve`), with a `$SECONDS` bound under it — so a SIGKILLed
  parent or a closed pane still cannot leak one. `fleet-loadgen.sh 4 120 -- <cmd>`
  runs the experiment under the load and stops it when `<cmd>` exits;
  `--status`/`--stop` manage a detached batch. It also **refuses (exit 3) on a
  host already above 1 load/core and clamps to half the cores** unless `--force`
  (issue #922): a bounded `8 900` beside three fleets still took load to 152 and
  stalled every fleet daemon — the burners' deadlines bound a leak, not a size.
  The backstop is the **orphaned-runaway watchdog** on the diskguard tick
  (`--watch`, 60s): `PPID=1` + sustained CPU + a Claude/fleet argv fingerprint,
  **ON by default and report-only**. It is the only defense here that is NOT keyed
  on a worktree or a pane — which is exactly why it is the only one that saw the
  leak. `bin/fleet-diskguard.sh --orphans` on demand; `fleet-doctor`'s `machine`
  line carries load-per-core + any live orphan.
- **An array that can be empty is NEVER expanded bare** (issue #703). macOS ships
  bash 3.2, where `"${a[@]}"` / `"${a[*]}"` on an EMPTY array is a fatal `unbound
  variable` under `set -u`; bash 4+ expands it to nothing, so CI (bash 5) and every
  `bash -n` see a clean script and the mine goes off only on the operator's machine,
  only on the path where the array happens to be empty. Write `${a[@]+"${a[@]}"}`,
  or `"${a[*]-}"` inside a string — both are exact no-ops when populated, and both
  were already the idiom here. `bin/portability-selftest.sh` (row `bare-array`)
  enforces it across `bin/`, with NO credit for a nearby `[ "${#a[@]}" -gt 0 ]` guard (a guard is a
  non-local invariant the next edit can break without touching the expansion);
  a deliberate exception marks its line `# bash32-ok: <why>`. Where a bash 3.x
  exists it also `bash -n`s every script, which nets the SYNTAX half of the same
  family — a `case` inside `$(…)` must write its pattern `(pat)`, or 3.2's
  command-substitution scanner dies on the `;;`. Same family, same test (issue #2727, row `utf8-name`): a `$name`
  glued to a non-ASCII byte (`$x，` `$x）` `$x→`) — bash 3.2 in a UTF-8 locale reads
  the bytes into the NAME, so `set -u` dies on `x\357: unbound variable` and without
  it the value is silently empty. Write `${x}，`; the lint reds on any such `$name`
  in `bin/` (comments and `\$x` skipped, `# bash32-ok:` excepts).
- **A `local` never takes a zsh special parameter's name** (issue #1633). Claude
  Code's Bash tool runs the login shell — zsh on the operator's Mac — so a skill's
  `source fleet-lib.sh` runs every function IN ZSH, where `path` is tied to
  `$PATH`: `local … path …` emptied PATH, `tmux` vanished, and `fleet_origin_key`
  came back empty. Same for `argv`, `status`, `pipestatus`, `options`, `fpath`,
  `commands`, `aliases`, …: write `pth` / `cmdline` / `stfile`.
  `bin/portability-selftest.sh` (row `zsh-special`) lints every `local`/`typeset`/`declare`
  in `bin/` (`# zsh-ok: <why>` excepts a line);
  origin-selftest A runs the key under zsh.
- **The selftest gate isolates at the ROOT, not per test** (issue #660).
  `bin/run-selftests.sh` re-runs the suite from a throwaway **shadow install
  root** (`bin/selftest-shadow-root.sh`): `bin/` mirrored file-by-file as
  symlinks inside a REAL dir so `$BIN/..` stays inside the shadow, no
  `fleet.conf` beside it, the root and `bin/` READ-ONLY with an empty
  `FLEET_CONF_DIR` the one writable place, and every `FLEET_*`/`CCQUOTA_*`
  variable stripped from the environment. **The install is read-only** (issue
  #4668): every record a login writes — logs, heartbeats, ledgers — is
  `$FLEET_CONF_DIR/logs`, never `$BIN/../logs`; `portability-selftest.sh` (rows
  `install-logs` · `install-write`) reds on a write into the install (`# install-write-ok: <why>` excepts a line). So a new selftest
  needs no "unset the operator's config" preamble of its own — and must not add
  one; and a test that builds its OWN sandbox `bin/` + `fleet.conf` keeps working,
  because the isolation is a root swap, not an env override.
  `bin/selftest-isolation-selftest.sh` pins all of it. Run one test through the
  same prelude with `run-selftests.sh <name>` (globs work). ⚠️ The shadow's `bin/`
  is symlinks to the LIVE files, so **don't edit `bin/` while the gate is
  running** — a test (or the runner itself) re-reads a half-written script and
  dies on a syntax error that has nothing to do with your change.
- **CI runs only the RELATED tests, once per commit — and the worker's box runs
  none** (issue #1374). `run-selftests.sh --changed <base>` selects the tests
  whose source names a changed file's basename, or — for a `bin/*lib.sh` — a
  function (or top-level variable) the diff touched, plus a lint group that
  always runs (`SELFTEST_ALWAYS` in the runner); each pick prints as
  `select: <test> ← <reason>`. A change to the harness (`run-selftests.sh`,
  `selftest-shadow-root.sh`, `.github/workflows/selftests*.yml`, the PR plan
  `ci-plan.sh` + `ci.yml`, the drill selector `fleet-break-it-select.py` and
  `fleet-break-it-part.py`) or an unresolvable base falls back to the full suite.
  **The PR gate takes the main BREAK-IT selftest by drill** (`--by-drill`: ci.yml's plan,
  record and shards): a changed file reaches the drills whose body, doc comment,
  helper or header-table entry names it, a BREAK-IT row or durations row its drill,
  and each drill its one part (`fleet-break-it-selftest.sh#K`, 36 parts); top-level
  code ⇒ every part; checked against the file's own `BREAK_LIST=1` slices — a
  disagreement is a red planner (BREAK-IT `breakit-drill-unselected`). The lockstep
  lint is its own test, `fleet-break-it-lint-selftest.sh`, in the lint group; the
  release train and the nightly never pass `--by-drill`. `selftests.yml` runs it on
  `pull_request` only — no `push` run at all (issue #4663: the branch push
  duplicated the PR run, master's re-ran a subset of the train's; the same for
  every PR check — shellcheck, tokenledger, fleet-hub-mcp, client-e2e,
  task-acceptance, browser-attachment, web-*), and shellcheck lints only the
  `*.sh` a PR touches (`bin/ci-shellcheck.sh --changed`, the whole tree nightly).
  **The PR gate is as wide as its selection, and the train reuses it** (issue
  #4794): ci.yml's `plan` job sizes the shards by `fleet-train-plan.sh`
  (1..18, ~3 min a shard) and uploads `selftests-selection` (the merge tree, base,
  head, the tests selected); the train's `bin/fleet-train-reuse.sh` skips
  (`run-selftests.sh --proven`, `REUSED …`) a test a merged PR's green run tested
  on a tree the selector (`--changed <tree> --exact`) says is untouched since;
  all of them reused (`plan`'s `linux_tests` 0) ⇒ no Linux shard is started at
  all and `train` reads the skip green (issue #4818, BREAK-IT `train-all-proven-skips`).
  **Every PR check is called from ONE gate, `.github/workflows/ci.yml`** (issue
  #4815, docs/dev/CI.md): `bin/ci-plan.sh all` decides per check (its old
  `paths:`, the selector `--among` entry files for task-acceptance · client-e2e ·
  fleet-hub-mcp, Go by block — shared ⇒ all four, agent ⇒ agent + e2e, hub ⇒ hub
  + e2e, narrowed by `go list -test`), each workflow is `workflow_call` only, and
  `CI 结论` (selected ⇒ success, unselected ⇒ skipped) is the one required check,
  read first by `fleet-pr-verdict.sh`; unsure ⇒ run; nightly they run whole. **The BSD half is not on the PR** (issue #2286): since #3141 it
  rides the release train (`release-train.yml`: ONE concurrency lane, a push never
  cancels a running train; each train boards origin/master's head as `TRAIN_SHA`
  via `bin/fleet-train-board.sh` and runs the shared matrix `selftests-shards.yml`
  `--changed <stable>` on Linux only (macOS follows the release — below), then `fleet-stable.sh move --precheck`;
with the repo variable `FLEET_TRAIN_RUNNER=fleet-ack` its Linux half runs in the
Shenzhen cluster (issue #3864: `bin/fleet-train-runner.sh pick`, an online fleet-ack
runner else ubuntu-24.04; TRAIN_SHA from the in-cluster git mirror; a shard whose
spot node was reclaimed is rerun on ubuntu-24.04 — BREAK-IT `train-ack-down` /
`train-ack-reclaimed`, deploy/k8s/runners/README.md); empty = ubuntu-24.04, byte for byte;
  then ONE commit goes out (#3142) — the hub via `hub-deploy.yml`'s own job called
  with `sha=TRAIN_SHA` (built BESIDE the tests since #3867: `hub plan` right after board, `hub build` = phase build on the train's Linux runner — fleet-ack's buildkitd + the registry's layer cache — pushing `prod-<sha7>` labelled TRAIN_SHA; `hub / deploy` = phase deploy, no build, refuses a tag whose digest / revision is not that build's — `bin/fleet-train-prebuild.sh`, BREAK-IT `train-prebuild-wrong-sha`; a train whose hub keeps TRAIN_SHA's node source (no redeploy, or a hub-only one — `hub plan`'s `node=same`, #4818) stages its release meanwhile, `fleet-release-publish.sh --stage`, and `release` only `--commit`s it: check · sign · one POST, a stage lives 30 min; skipped when `bin/fleet-train-hub.sh` finds the hub already
  TRAIN_SHA's Go source and `deploy/k8s/`, and never backwards: a hub on a later or forked commit is left as `hub superseded`, an unreadable `/version` is red — #3319, BREAK-IT `train-hub-backwards`), `fleet-release-publish.sh TRAIN_SHA`,
  `fleet-stable.sh move TRAIN_SHA --train <run>` (gate 3 reads the run's jobs; the node image and the hub's ACR copy are
  NOT in the train: `next` dispatches `release-images.yml`, its own latest-wins, forward-only lane — BREAK-IT `train-image-holds-lane`) —
  so the hub and stable never come from two commits — precisely: the hub runs
  stable's commit or an ANCESTOR of it whose hub source (`fleet-src-digest.py
  --hub` once the hub takes the train's ccquota, else `--image`), `deploy/k8s/`
  and site/docs/console are stable's (`fleet-train-hub.sh --same`, the one rule;
  `fleet-hub-image.sh` reads it as `SAMESRC`, INFO). **The train builds the release's
  ccquota itself** (`node dist`: `bin/fleet-node-dist.sh` beside the tests; the
  publish uploads it `--dist`, the hub holds each binary to the commit, `check --dist`
  before signing and gate 8 `move --dist` hold the manifest to those bytes), so with
  `hub plan --node-dist` against a hub saying `dist_upload` a change to `agent/` alone
  redeploys no hub — `hub/` or `shared/` still do, first (BREAK-IT
  `node-only-change-skips-hub`, `release-ccquota-from-train`; an older hub or no
  `--node-dist` ⇒ the image's dist, `# compat-1v`); the doctor's `hub-image` row
  WARNs 不同源 when a hand rollback splits them, BREAK-IT `train-hub-stable-split`;
  a red stage cancels the whole train at once, `bin/fleet-train-failfast.sh`, BREAK-IT
  `train-red-holds-lane`). **The train is the ONLY road that releases by itself**
  (issue #3143, C4): `hub-deploy.yml` has no push trigger (the train's call + a
  person's `workflow_dispatch`, `tag` = rollback), `stable-auto.yml` is gone,
  `stable-publish.yml` is dispatch only (repair), and a release workflow's own red
  run on a commit (a failed publish / move / train / hub-deploy) is not counted by
  `fleet-stable.sh`'s CI gate (`FLEET_STABLE_DERIVED_RE`, matched through the run's
  check suite; `--ignore-check` repeats) — BREAK-IT `train-superseded-red`;
  a train that stable overtook mid-run (moved by hand, or by a later train) ends
  green saying `superseded: stable is at X, already ahead` — asked before the
  publish and again on a 409 / a refused move, `bin/fleet-train-superseded.sh`,
  BREAK-IT `train-superseded-red`;
  and `selftests-macos.yml` stays FULL nightly / on dispatch; the merge gate is the ubuntu checks alone (`fleet-pr-verdict.sh` drops
  any `macOS shard *` an older PR still carries). **There is ONE release line**
  (issue #4671, after #3868 / #4663): every machine, login install and client —
  a Mac too — follows `refs/tags/stable` and the hub's `/version` `stable`;
  `refs/tags/stable-macos`, the Mac lane readers, `fleet-stable.sh` gate 5 and the
  hub's `client_version_macos` / `?platform=darwin` are gone, and so are the Mac
  lane's flags and the publish's `ref=stable-macos` (#4790). **No check holds a release
  on a Mac**: each Mac verifies its own install (the updater's machine doctor after
  the switch, rolled back to `.prev` on a new FAIL), and **a machine only moves
  forward** — `fleet-node-update.py` refuses a target whose manifest `seq` is lower
  than the running release's (`refused`, BREAK-IT `train-hub-backwards`;
  `FLEET_NODE_UPDATE_BACKWARD=1` is the hatch). `mac-follow.yml` is a dispatch only
  (it leaves `mac follow: macOS` on the commit, moves nothing). The
  BSD half is the nightly full `selftests-macos.yml`: a red one (its macOS shard
  jobs) is raised as one `breakage` alert per red run by `bin/fleet-macos-watch.sh`
  (diskguard tick; nothing filed), plus one more when the red streak is older than `FLEET_MACOS_STALE_SECS` (2 h) — no fixer
  is spawned (issue #3120). Gate 9 (the China path) is retired with its probe
  (#4904). A problem that ships is taken back by ONE command,
  `bin/fleet-release-rollback.sh <PR|sha> [--hub-tag prod-<sha7>]` (a revert PR
  merged at once in a clone of its own, the train ships it; `--hub-tag` puts the
  hub back on that image now). **The selection's backstop is a nightly full run**
  (issue #3871): `selftests-nightly.yml` runs the whole Linux suite on stable at
  06:17 Beijing (GitHub's ubuntu-24.04 — never the train's pool, whose job gate
  refuses it, T517 — `fleet-train-plan.sh --full`, no rerun, no quarantine; a shard
  that never ran is said 拒收 by `bin/fleet-nightly-report.py`, and the night's
  numbers are the artifact `selftests-baseline`); a red there is its run's red (the miss tracer left with #4900 —
  `run-selftests.sh --changed <M^> --list-only` still says whether a merge selected
  a test; the fix is to name the file in the test). So **don't run the
  suite locally**: push, open the PR, read the gate. Locally run only the one
  test that reproduces a CI failure (`run-selftests.sh <name>`), never the full
  gate or `--changed`. A new selftest is selected when its own file changes or
  a file it NAMES does — name the scripts you drive. **A test is an ID, never a
  file per part** (T525, EPIC T516 C3): an entry is a `*-selftest.sh` or a
  `*-selftest.py` carrying `# selftest-entry` (run by its shebang, no `.sh` around
  it); a test cut into parts declares `# selftest-parts: N [VAR]` (or
  `# selftest-part: K <words>`) in its own header and runs as `<entry>#1..#N`, each
  with `VAR=K/N`. Shards, `--changed`, `--proven`, the quarantine and the durations
  tables count ids; `run-selftests.sh foo` runs every part, `foo#2` one. A test that
  slices itself by default but declares nothing is refused (BREAK-IT
  `selftest-part-id-mismatch`).
- **CI SHARDS the gate; the tests themselves still run one at a time**
  (issue #681). `run-selftests.sh --shard K/N` packs the N slices by each
  test's recorded cost — `bin/selftest-durations.txt`, longest first into the
  lightest slice (issue #1390: a stride once stacked the six slowest tests into
  one shard); no row ⇒ the table's median, no table ⇒ exactly the old stride —
  and `.github/workflows/selftests.yml` fans that over an 18-job matrix (8 until #2659, 12 until #3243, 14 until #3864), each
  shard printing its predicted load (WARN past 400s of the 480s step bound).
  Refresh the table with `bin/selftest-durations.sh --run <run id>`. Edit the `shard:` list to change the PR gate's width and nothing else:
  the split reads `strategy.job-total`. The release train's width is not a list — its `plan` job computes it
  (`bin/fleet-train-plan.sh`); in the Shenzhen pool (issue #3865) N = ⌈selected seconds ÷ 75⌉ capped by the
  pool's free slots (14 a node, ≤ 44 — `fleet-train-runner.sh pick`'s `linux_slots`), a test over 75 s alone in
  its shard (`run-selftests.sh --solo`), 150 s an attempt; on GitHub's runners the old 12..20 (BREAK-IT
  `train-shards-over-slots`). The width is set by measured runner
  VARIANCE, not suite size — at 4 the same shard ran 2m36s and 4m2s on the same
  commit in sibling runs. In-runner concurrency was built, measured
  (196s vs 1428s of summed test time, 8-wide) and **rejected** — ~9 tests carry a
  real-time budget that only holds on an idle box (needs-reconcile drove the
  spinner at `FLEET_NEEDS_RECONCILE_SECS=1`, whose strike table went stale after
  3× that — fixed in #691 by making the TTL its own knob, but the other ~8 keep
  their window), and two went red under load while passing alone. Widening those
  windows would loosen the assertions worth having, to buy speed a second runner
  gives away.
- **Every run prints each test's duration and the slowest few.** Same reasoning
  as `over=` in #653: without the number, the next approach to the ceiling is a
  manual hunt across the whole suite. `FLEET_SELFTEST_SLOWEST` sets how many
  (default 10). The matrix jobs each append theirs to the run's summary page, so
  a test getting slower surfaces on the run that made it slower — not on the run
  that went red.
- **The gate has a BSD half now — CI is no longer ubuntu-only** (issue #696).
  Every workflow used to be `runs-on: ubuntu-24.04`, while every place the
  operator actually runs the gate (a worker pane, the live install) is macOS, so
  a GNU-only idiom was green in CI and broken on the only machine that matters.
  #689 was that: a GNU-only `\|` alternation in a sed BRE, which BSD sed matches
  LITERALLY and says nothing about — so `run-selftests.sh`'s env scrub was a
  SILENT no-op on a Mac from #660 to #681. Two defenses, because they catch
  different halves:
  - `bin/portability-selftest.sh` — ONE scan, ONE rule table (T533: every writing
    rule here is a row with its own red samples; `--table` prints it), always run.
    Flags `sed`'s GNU-only BRE metachars (`\|` `\+` `\?` `\d`), a `sed -i` with
    no ATTACHED suffix, and `readlink -f` / `date -d` / `stat -c` / `base64 -w` /
    `mktemp -p`. ⚠️ It is COMMAND-SCOPED, not line-scoped, and that is the whole
    craft of it: BSD **grep** *does* support `\|`, and awk's `/^\|---\|/` and a
    `\|` inside `grep -E` are escaped literal pipes — all 18 of this repo's `\|`
    sites are correct, so a naive `grep -rn '\\|'` would red on every one and get
    muted in a week. A GNU-only option is exempt inside a both-ways fallback
    (`stat -f … || stat -c …`) — but only when spelled on ONE logical line, so the
    exemption stays local; a fallback split across two lines marks itself
    `# portable-ok: <why>` (see `fleet_epoch_from_iso`).
  - `.github/workflows/selftests-macos.yml` — the full 10-shard suite on
    `macos-latest`, nightly (18:17 UTC = 02:17 CST), plus `workflow_dispatch`
    (input `sha`: the full suite on that commit, named `… @ <sha>`); the per-merge
    `--changed` run moved into the release train (#3141, BREAK-IT
    `train-push-cancels` — the next push used to cancel it, 17 of 20 one night),
    and out of it again into `mac-follow.yml` after the release (#3869), now a
    dispatch that only leaves `mac follow: macOS` on the commit. **Since
    #2286 it runs AFTER the merge, not on the PR**: the queue for 5 macOS slots
    had made the merge gate wait a median 21 minutes (worst 56) on a check that
    guards releasing, not merging — master reaches a machine only when `stable`
    moves. Since #4663 / #4671 it gates no release either: its verdict lands in
    `bin/fleet-macos-watch.sh` (a red run ⇒ one `breakage` alert, nothing filed,
    never a spawned fixer — #3120, #4898; it reads mac-follow.yml's `macOS / shard *`
    jobs since #3869, `FLEET_MACOS_WORKFLOW`; on the diskguard
    tick, only for a repo carrying that workflow and `bin/fleet-stable.sh`). BREAK-IT row `macos-red-to-stable`.
    This is the half a lint structurally cannot do: **behaviour** differences.
    #703 (a bare `${a[@]}` on an empty array is fatal on bash 3.2, a no-op on
    bash 5) is not an enumerable idiom, only an observable outcome. The lint nets
    the next #689; only a real BSD run nets the next #703. It asserts `sed` on
    PATH is genuinely BSD before running anything — if a runner image ever puts
    GNU coreutils first, the job fails loudly rather than testing nothing.
    ⚠️ It runs on the FULL matrix because GitHub-hosted runners are **free for
    public repos**; the 10× macOS multiplier applies to private ones. **Make this
    repo private and this workflow starts billing ~150 min/night** — cut `shard:`
    to one entry or drop the schedule.
- **Heavy jobs queue machine-wide** (issue #1295). `bin/fleet-heavy.sh -- <cmd>`
  is a counting semaphore shared by EVERY login on the box (`FLEET_HEAVY_SLOTS`,
  default 3): slots are `fcntl.flock`s on `/Users/Shared/claude-fleet/heavy/slot-K`
  (1777 dir, never under a `$HOME`; each login writes only its OWN 0644 files —
  slots opened read-only, `hold.` / `wait.<login>.<pid>`, `events.<login>.log` —
  and root's `shared-dirs` supervisor task, `bin/fleet-shared-dirs.py`, owns the
  dirs and slots and sweeps a file planted under another login's name, issue
  #2299; `sessions/` likewise), held by a python3 parent that
  runs the command as its child — so a SIGKILLed holder frees its slot at once
  and a daemon the command leaves behind cannot keep it. `hooks/bash-guard.py`
  PREFIXES the wrapper onto any Bash statement whose command matches
  `FLEET_HEAVY_RE` (git push, pytest, npm test, run-selftests.sh, …) — a pure
  prefix, quotes and heredocs untouched; business repos change nothing. A queue
  never blocks forever (`FLEET_HEAVY_WAIT`, and a foreground call caps at half its
  tool timeout); `FLEET_HEAVY=0` turns the rewrite off; `fleet-heavy.sh --status`
  lists holders, waiters and the last 24h's wait median/max. **Light runs never
  queue** (issue #1313): `FLEET_HEAVY_LIGHT_RE` is matched first — a pytest aimed
  at a file / `::` node / `-k` (no xdist `-n`), `npm test -- <file|-t>`,
  `run-selftests.sh <name>` (no glob, no option) pass through untouched.
- **HOME is not a sandbox: a teardown's signals and service actions go through
  `bin/fleet_sidefx.py`** (issue #4213). `HOME=$d … --apply` isolates files only —
  on 2026-10-14 an uninstaller «tested» that way SIGTERMed the real login's fleet
  tmux server (argv `~/.claude/fleet/…`) and booted out `gui/<real uid>`. The rule
  keys on a NAMED target login (never `os.getuid()`): a home that is not that
  login's passwd home ⇒ nothing runs, every kill / launchctl / systemctl is
  recorded in `$FLEET_SIDEFX_LOG`; a caller that is neither the login nor root ⇒
  refused; a process is a target only when its argv names a fleet path UNDER the
  target home; a caller running inside the fleet it would stop ⇒ refused.
  `fleet-node-leave.sh`'s `dom` uses it; a new uninstaller / reset imports it
  (`Actor`, `stop`). A real run against another login is a real separate login,
  never a swapped HOME. BREAK-IT `sandbox-home-real-uid`.
- **A fleet temp server binds `127.0.0.1`, never `*`** (issue #1154). An agent's
  `python3 -m http.server` / dev server defaults to every interface and outlives
  its window as a `PPID=1` orphan — the 2026-09-24 audit found one serving the
  whole scratchpad root (`/private/tmp/claude-<uid>`) to the LAN. Three rails,
  all in `bin/fleet-lib.sh` (`fleet_listen_rows` / `fleet_orphan_listeners`):
  teardown kills a kept worktree's listeners (`fleet_reap_worktree_listeners`),
  the diskguard tick reaps orphaned fleet-anchored listeners older than
  `FLEET_ORPHAN_LISTEN_SECS` (6h; kill by default), and `fleet-doctor`'s `listen`
  line WARNs on any fleet process on the LAN. "Fleet-anchored" = cwd in a Claude
  scratchpad root, a `*-issue-N`/`*-scratch-N` worktree (even a removed one) or
  `~/.claude` — never a machine-wide hunt. Claude Code names a session dir by
  turning EVERY non-alphanumeric into `-` (`fleet_mangle_path`), not just `/`.
  **The ONE deliberate exception is the entry port** (issue #3070, EPIC #3067
  C3): with `FLEET_ENTRY=1` a managed machine's daemon runs a second sshd on
  `FLEET_ENTRY_PORT` (22022) on every interface — keys only, AllowUsers only the
  taken-over non-admin logins whose home it is, keys files root's and written only
  from the hub's list (`fleet-node-supervisor.py entry`, docs/dev/MANAGED-NODE.md §16,
  BREAK-IT `entry-*`). Its `ForceCommand` is `bin/fleet-entry.sh` (issue #3071, C5) —
  a dispatch as the login, never a limit: no command on a terminal is the 看台, a
  command runs as on port 22. Nothing else may widen a bind.
- **A closed window takes its process trees with it** (issue #1298). tmux's
  `window-unlinked` / `pane-exited` / `after-kill-pane` hooks run
  `bin/fleet-window-reap.sh --hook`, which kills every PPID=1 tree of ours whose
  top's cwd is a worktree / session-scratchpad anchor that NO live pane or
  `claude` still works in (`fleet_orphan_trees`) — a disowned job, a Bash-tool
  `&`, an MCP server's headless browser die seconds after the close, not days
  later. tmux cannot say which worktree the closed window had and macOS has no
  session id, so the liveness of the anchor is the whole rail: another window in
  the same worktree spares everything there. Exempt argv (a tunnel, the
  fleet's own detached scripts) anywhere in the tree spares it; a rotation lease
  spares the worktree; `FLEET_WINDOW_REAP=0` turns it off; reaps are logged in
  `diskguard/window-reap.log`. **A ghost pane goes too**: a pane id that resolves on a fleet
  socket with no session (a closed window tmux never freed — on 3.7 any stuck
  global queue does it; a managed Mac 2026-12-23, 78 of them) is hung up by every sweep
  (`fleet_reap_ghost_panes`: SIGHUP to its group, then TERM/KILL, only a child of
  that server); the tick is what finds them, since a stuck queue runs no hook. A
  conf-time foreground `run-shell` that calls tmux back is bounded
  (`fleet-human-menu.sh` sweep) — BREAK-IT `tmux-ghost-window`.
- **The operator's screen is THEIR computer, not this one** (issues #1367, #1379).
  They SSH in from iTerm2, so `open <url|file>` here shows it to nobody.
  `bin/fleet-open.sh <url | :port[/path] | file>` (skill `skills/fleet-open/`)
  writes an `OSC 1337 ; Custom=id=<secret>:<base64 JSON>` escape to the client
  they are using — a page on this machine travels as `kind=forward` + its
  loopback port, which their side (#1380) port-forwards over its ssh; the secret
  is `~/.config/claude-fleet/open.secret` (0600). Files go through
  `bin/fleet-show.sh`. Both share ONE client picker + `lock-client` writer,
  `bin/fleet-client-lib.sh` — never a second copy. No iTerm2 → `open-url.sh`
  (2226 tunnel, else popup + OSC 52).
- **There are no SPOT execution nodes** (issue #4797 removed #1428's): the hub
  starts no pod of its own, a join code is only ever `fixed`, and migration 3
  (`remove-spot-nodes`) dropped `fleet_spot_nodes` and the `fleet.spot*`
  settings. Moving idle sessions off a machine about to go down is
  `bin/fleet-evacuate.sh` (`fleet-move.sh --rebalance --max all` per fleet,
  after `fleet-node-maintenance.sh enter` — docs/dev/MULTI-MACHINE-OPS.md).
- **A managed machine has ONE root daemon for its machine-level work** (issue
  #2331, EPIC #2329 C3). `bin/fleet-node-supervisor.py` (`com.claude-fleet.node`,
  root, KeepAlive, written by its own `install` — never a `launchd/*.tmpl`, which
  every login would install) keeps its children up (the shared credential proxy,
  C5's node program; backoff 1 s doubling to 60 s) and runs the machine task table
  once — each task one copy, under `locks/<task>.lock`; account tasks are the
  account half below. It runs only root-owned code from the root runtime, moves
  fleet plist leftovers to `/var/db/fleet-node/attic/` (7 days, `attic restore`),
  only REPORTS an unexpected live plist, and adopts a live child after a restart
  (`state.json`). A child whose old LaunchDaemon is still installed stays
  launchd's (`legacy`). `status` is one line per item; the doctor's `node` row
  reads `status --check` (not installed ⇒ no row). BREAK-IT `node-supervisor-dead`.
  **The account half is the same daemon** (issue #2332, C4): ONE account table —
  every `launchd/*.plist.tmpl` of the runtime but the machine's (memguard), each
  with its own interval / environment / log paths, a KeepAlive one (spinner,
  cred-proxy) as a child — run for every login `account adopt <login>`
  took over, DEMOTED to it (initgroups/setgid/setuid, its HOME / USER / PATH /
  `FLEET_CONF_DIR` / TMPDIR; the log opened by the demoted process, never root).
  adopt boots the login's own LaunchAgents / LaunchDaemons out into the attic
  (kept, never purged) and puts every one back if one will not unload;
  `account release <login>` is the one-command way back. `accounts.json` is the
  one list: `fleet_node_manages` (`fleet-daemon-lib.sh`) reads it, and a managed
  login's `fleet-install-apply.sh` renders no plist, its probe asks the daemon.
  expected.json's `accounts` narrows who runs. No accounts.json ⇒ byte for byte
  as before. BREAK-IT `account-adopt-stuck`. **A taken-over login is a tenant: no
  admin, no sudo** (issue #2842) — what a session may destroy is its login's
  ability, never a rule in its prompt: adopt refuses an admin (5), the doctor's
  `tenants` row FAILs on a tenant that can sudo, and a script that needs root asks
  `sudo -n` («需要管理员登录（有 sudo）»), never «am I a worker»
  (docs/dev/MANAGED-NODE.md §15, BREAK-IT `tenant-admin-adopted`).
- **A managed machine has ONE node program, `ccquota agent --machine`** (issue
  #2333, EPIC #2329 C5). Root, started by the supervisor's `node-agent` child once
  `/var/db/fleet-node/machine.env` + `logins/<login>.env` exist; one control link
  with the machine's token, each login a tenant that says its own hello on it
  (`Message.login`, its own token in `Hello.login_token`) and stays its own
  endpoint. A login is proven ONLY by `loginEndpoint` (`hub/api/node_machine.go`)
  — anything else is `WRONG_LOGIN`, on both halves — and every command a tenant
  starts goes through `prepCmd` (`agent/runas.go`): dropped to the login,
  refused rather than run as root. `docs/dev/MANAGED-NODE.md` §6; BREAK-IT
  `machine-agent-wrong-login`.
- **A managed machine has ONE updater, and every part moves with the release or
  none does** (issue #2334, EPIC #2329 C6). `bin/fleet-node-update.py` is the
  supervisor's `update` task (root): `release.json` (repo root, signed with the
  tree by C7) pins ccquota · Claude Code · Codex · tmux by artifact; each lands
  under ONE link — `<root>/current` → `<sha>/` (runtime, `bin/ccquota`,
  `tools/bin/<tool>` → the content-addressed root cache) — so a switch is one
  rename and `.prev` the way back. The bootstrap cache's Claude and every managed
  account's `~/.local/bin/{claude,codex}` follow (linked demoted, never over a
  regular file — save what Codex's own updater left there, `codex_self_update`, put
  back; the launchers turn that updater off per home, `fleet-codex-posture.py
  no-self-update`); the shared credential proxy's root code copy follows too
  (`<current>/bin/fleet-credsep.py machine refresh` on switch, rollback, before the
  verify and every tick; the proxy restarts on new bytes — launchd's, or the
  daemon's child by its `reload` on the copy's dir; the doctor's `credsep` row FAILs
  on a stale copy or a proxy still on old code — issue #2435); an admin login's own agent
  (never taken over, the one that opens logins) follows as well — its credsep `meta.json`
  `agent_argv[0]` → `<current>/bin/ccquota`, kickstarted once per release; the doctor's
  `admin-agent` row WARNs on an older one (issue #3034, BREAK-IT `admin-agent-stale`); the daemon restarts
  last (`update-restart.json`). The machine
  doctor (`fleet doctor --machine`) after the switch: a FAIL the old version did
  not have rolls EVERYTHING back and skips that sha. `update.json`'s phase makes
  a killed tick resume or roll back. A managed login's `~/.claude/fleet` IS the
  runtime (issue #4669, EPIC #4667 C2; #2774 before it): ONE link straight to
  `<root>/current` — nothing built or kept per login, so it moves with the
  machine's own switch / rollback; the updater's `point` (demoted) puts it there
  and runs that version's `fleet-install-apply.sh --tree-from <root>/<old>
  --tree-to <root>/<new>` (no git); `fleet_mod_dir` hands Claude the release's
  PHYSICAL mod dir (BREAK-IT `managed-login-mod-escapes`); a copy moved into
  `fleet.versions/` goes after its 7-day keep;
  its own install-sync answers `off · managed · 跟随 <root>/current`, the
  doctor's `install` row PASSes only when it links to `current`, `account release`
  makes it an own copy again (BREAK-IT `managed-login-own-copy`,
  `managed-login-install-stale`). A NEW login's first install takes the same
  road — `bin/fleet-login-install.sh` (bootstrap's install step and
  `fleet-login-new.sh` step 7): the runtime (a link to current; step 8 is `account adopt`,
  no per-login plist), else the hub's signed stable, else a git clone (a
  developer's machine); the cache's claude-fleet mirror is retired, the timing in
  `global/bootstrap.timing` (issue #2775, BREAK-IT `bootstrap-reaches-github`); `fleet doctor --installs`
  (`bin/fleet-installs.sh`, issue #2692) lists the runtime, every login install
  and every client shell against stable. `fleet-stable.sh move` refuses an updater tree without a valid
  release.json (`release:`), or one pinning an artifact the hub's
  `/v1/fleet/release/artifacts` lacks (`artifacts:`; the hub never builds such a
  release either — issue #2631, BREAK-IT `release-artifact-missing`). A release's
  ccquota is its COMMIT's Go (issue #2930): the image builds it from the node's
  module (`tokenledger/agent/cmd/ccquota`, #4813) and stamps each binary with the
  NODE source's digest (`release.SourceDigest`: shared/ + agent/; `ccquota
  version`'s `src` line), the hub refuses a build whose commit's node source
  digests otherwise (422 `ccquota:`) and signs `ccquota_src` in — the whole
  tree's digest (`ImageSourceDigest`, `fleet-src-digest.py --image`) is what
  `fleet-train-hub.sh` redeploys the hub on (BREAK-IT `module-split-digest`); the
  train's own build of it uploaded with the publish replaces the image's dist (each
  binary held to the commit, `/v1/node/dist` follows the stable release) and then
  the hub's own digest (`--hub`, no `agent/`) decides; `fleet-stable.sh move` refuses first (`ccquota:` —
  the target's own release on the hub, else the hub image), the node doctor's `ccquota` row FAILs on a mismatch
  (BREAK-IT `release-ccquota-stale`). The pinned
  Claude Code is the hub's to fetch (npm, sha512 integrity), never a person's upload. `docs/dev/MANAGED-NODE.md` §7; BREAK-IT `node-update-half`,
  `credsep-stale-after-switch`.
- **A person's pod may follow stable in place — from a container that is not
  the login** (render.py `--runtime-owner sidecar`, template `user_pod.runtime_owner`;
  off by default). The `pod-update` native sidecar (uid 497, no capability, no
  token, read-only root) runs the IMAGE's `bin/fleet-pod-update.py` and alone
  writes the runtime volume; `fleet` / `sshd` mount it read-only at
  `/var/lib/fleet-runtime` — both guards (`fleet-provisioner.py off_template`, the
  admission policy) refuse anything else. Trust is the image's anchor + the
  manifest's chain, forward-only by signed `seq` and a high-water mark;
  `current` is checked at start / hourly — by digest only when its stat print
  (`verified.json`) moved or the weekly full read is due (#5813). `fleet`'s daemon restarts when
  `current` moves (`restart_requested`), `pod-follow` / `pod-report` are its two
  tasks; verify/rollback on the login's health report (one step at most). A pod
  roll is needed only for `conf/pod-image-inputs.list` (`image.behind` in the
  beat; the train's `NODE_IMAGE_KEY=pod`); a roll of a pod laid out for the other
  owner is the provisioner's relayout. docs/dev/MANAGED-LINUX.md «The runtime
  moved in place»; BREAK-IT `pod-*`.
- **Root is ONE small core with a fixed table** (issue #3555, EPIC #3500 C13).
  `bin/fleet-node-core.py` (`com.claude-fleet.node-core` / `fleet-node-core.service`,
  root) opens no port and reads nothing from the hub: one socket,
  `/var/run/fleet-node-core.sock` 0660, the peer's uid checked by the kernel
  (only the node daemon's: `_fleetnode` once it exists — re-read per connection —
  else root), one line `{op, args}` with no extra key, and only `run-as` · `stop-as`
  · `exec-as` · `kill` · `memguard` · `power` · `switch` · `rollback` · `machine` ·
  `sweep` · `entry` · `report` · `trial` (`bin/fleet_node_core.py` is the wire + client).
  A job is a NAME of the account task table, never an argv; exec-as's argv[0] lives
  under `<current>/bin/`; `switch` re-checks the release with the core's own key
  (`bin/fleet_ed25519.py`, plain Python) and every digest. Off the table ⇒
  `{"refused"}`, nothing runs, one line in `/var/log/fleet-node-core.log`, one alert
  past 10 a minute. With it answering, the supervisor's account jobs and the
  core-held tasks are asked of it (`fleet-node-core.py call … --follow`), the updater's
  switch / rollback / `as_login` too — and a seated updater runs as `_fleetnode`
  (#3670): it stages into `<state>/staging`, the core copies, fills the tools cache,
  signs ccquota and switches, its root half is `update {step}`; no core (or `FLEET_NODE_CORE=0`) ⇒ the old road,
  byte for byte. A new privileged op is a BREAK-IT row first (`root-core-*`), then a
  line in the table. docs/dev/MANAGED-NODE.md §20. **The daemon itself runs as
  `_fleetnode`** (issue #3668, C14): `FLEET_NODE_SEAT=1 fleet node install` →
  `install --seat` makes the account and moves the daemon onto it in ONE step (the
  root daemon hands its children over — `seat-handover.json` — and the seat adopts
  them); seated, everything root's is a core op (`machine {job, action}` by a name
  in the core's own `machine_table`, `sweep`, `entry`, `report table|fda|tenants|lanes`),
  it writes only `<state>/node` (state.json's link target), `<state>/locks`,
  `<log>/node` and the register's run/runs/alerts (`seat_layout` / `seat_share`).
  No seat ⇒ the root daemon, byte for byte. §22, BREAK-IT `fleetnode-compromised`.
  **The node program can follow it** (issue #3669, C14·b): `FLEET_NODE_SEAT_AGENT=1
  fleet node install` → `install --seat --agent` writes root's `<state>/seat-agent` and
  hands machine.env / logins/*.env / agent/ to the seat, which runs `ccquota agent
  --machine --core <sock>` itself (a `"seat_agent"` job: the core only stops its root copy);
  `--core` turns every login command into `ccquota core-exec` — exec-as on the
  caller's own stdio (SCM_RIGHTS, 3 fds, stopped when the caller goes). Off until the
  agent's in-process home I/O moves (#3691); no marker / no `--core` ⇒ byte
  for byte. BREAK-IT `node-program-seat`.
- **The release signing key lives only in the release train; machines pin an
  offline ROOT** (issue #3559, EPIC #3500 C17). `release-train.yml`'s `release`
  job holds it (the `release-sign` environment's `RELEASE_SIGN_KEY`); a hub with
  `CCQUOTA_FLEET_RELEASE_ROOT` and no `CCQUOTA_FLEET_RELEASE_KEY` builds a release
  UNSIGNED (202), the train checks it against its checkout and signs it
  (`bin/fleet-release-sign.py check|manifest`, from `fleet-release-publish.sh`).
  Every manifest carries the commit's `conf/release-keys/chain.json` (root-signed
  certs) and `revoked.json` (root-signed list); ONE trust rule, written twice —
  `tokenledger/shared/release/trust.go` and `bin/fleet-release-verify.py`
  (`TestTrustPythonInterop` holds them to one format): a signer the pin vouches
  for, never a revoked one (the machine keeps every id it saw, `release.pub.revoked`);
  a pin that vouches for a root re-pins to it. The root never touches a machine;
  `fleet-release-key.sh scan` / the doctor's `releasekey` row FAIL on a signing
  private key found anywhere else. Neither variable ⇒ the hub signs, byte for byte
  as before. docs/dev/FLEET-HUB.md «发布签名»; BREAK-IT `release-key-outside-train`,
  `release-key-revoked`.
- **A Mac becomes a managed machine by ONE command, and the same command repairs
  it** (issue #2330, EPIC #2329 C1). `sudo fleet node install --join <码>`
  (`bin/fleet-node-install.sh`; a 托管 join code's line pipes the copy the hub serves
  at `/install/bin/fleet-node-install.sh`) converges 检查 · 加入 · 发布公钥 · 期望状态 ·
  ccquota · 运行时 · 角色用户 · ssh CA · 守护, each looked at before it is done
  (`跳过` when it already holds — a token the hub still accepts spends no code),
  each file by one rename, a failing step putting back what it replaced. The
  runtime is the updater's own tick (C6), the daemon the supervisor's `install`
  (`install --check` = nothing to do), the role account `fleet-credsep.py role` —
  never a second copy of any of them. `docs/dev/MANAGED-NODE.md` §8; BREAK-IT
  `node-install-half`; `fleet-node-install-selftest.sh`. **One machine belongs to
  ONE hub, every login on it follows**: a login joining a hub other than the
  machine's is refused (exit 3) by ONE guard, `fleet-node-join.sh`'s
  `machine_hub_guard` (against `<state>/hub-url`, which the installer and the
  daemon's `tend_hub_url` keep), and changing hubs is this command with the new
  hub's code + `account adopt` — never a single login moved (BREAK-IT
  `login-hub-split`).
- **A machine has three words — online, 维护中, lost — and only the middle one is
  the operator's** (issue #1427). `maintenance` is the fleet setting
  `fleet.node_maintenance.<machine>` on the hub (`bin/fleet-node-maintenance.sh
  enter|leave|status` from the machine with its node token; the `/nodes` card's
  button or `PUT /v1/fleet/settings` for any machine), read wherever a status is
  surfaced — roster, `fleet_sessions` (sidebar `◐`), placement (excluded, auto
  AND named), `move plan`, `fleet connect` home — and never computed from a
  heartbeat; lost still wins, so leases lapse on the 30-minute TTL as always.
  `docs/dev/MULTI-MACHINE-OPS.md` is the runbook (planned outage = flag, evacuate,
  wait, power off BY HAND; unexpected = nothing is re-dispatched). **No step
  that takes a machine down or restarts an agent is ever automated**, and the
  drill runs only at a time the operator confirmed. No setting ⇒ two words,
  byte for byte: `TestMaintenanceOffAddsNothing`, `fleet-node-maintenance-selftest.sh`
  leg A, `dash-remote-rows-selftest.sh` pin it.
- **Only a managed node runs tasks; a client only connects, looks and opens
  windows** (issue #4886, docs/dev/TERMS.md). The hub types each node
  `endpoints.role` = `managed` | `client` at its join (托管 code / hub-opened
  login: managed; device `fleet login`: client; plain code: as minted) and the operator
  changes it (`bin/fleet-node-role.sh`, `/v1/fleet/nodes/role`). A client is out
  of placement, skipped by the repo-authority check (`client_hosts`), and refuses
  `fleet-repo.sh add` / `fleet host on` / opening a session here through ONE
  reader, `fleet_client_refuse` (`fleet-client-core.sh`). Untyped (a row before
  the backfill), no hub or no token ⇒ unknown ⇒ byte for byte as before.
  `fleet-node-role-selftest.sh`.
- **The measurement bus has ONE writer, `conf/statusline.sh`, and its feeders**
  (issues #1452, #1459, #2431). Every `@ctx_pct/@ctx_limit/@ctx_band/@model/@effort/@rl*`
  stamp goes through that script — Claude Code's `statusLine` feeds it the JSON on
  stdin; the fleet mod (`mod/fleet/hooks/usage.ts`) feeds it `--from mod key=value …`
  from inside the session (context + rate limits off `session.measure`, model +
  effort off `turn.step`, a `/model` off a 2 s poll) and marks `@ctx_src mod`.
  A third feeder carries QUOTA only (issue #1978): with `FLEET_CRED_PROXY=1` the
  credential proxy keeps each session's last rate-limit headers (Claude and
  Codex alike) and `bin/fleet-proxy-quota.sh` hands them to `--from proxy` on
  the window whose `@cred_sid` it is (`@rl_src proxy`, `@rl_ts` = the reading's
  time); while that stamp is fresh (`FLEET_RL_PROXY_FRESH`, 300 s) the other two
  leave `@rl*` alone. No proxy ⇒ no such stamp ⇒ byte for byte as before.
  A Codex session feeds it too (issue #2431): `bin/fleet-codex-session.py`'s hook
  runs `--from codex pct= limit= model= effort=` (effort off the rollout's
  `turn_context`, else `config.toml`) and stamps nothing itself (`@ctx_src codex`).
  The script also stamps `@ctx_left` (% left) and `@ctx_ts` (the reading's time,
  re-stamped at most once a minute when nothing changed) — the node
  inventory's columns 24-28 and `fleet ls` read those stamps, and the CLIENT's
  top line (`bin/fleet-topbar.py`, the sidebar's field 19) is the one place that
  draws `剩余 62% · Opus 5.5 · high` (grey past 5 minutes) — the node's pane
  header no longer does (issue #2717).
  Never add a second place that computes a band or rounds a percent. Claude Code
  keeps one blank bottom row for ANY `statusLine`, so the key is removable once
  every Claude window on the login runs mod ≥ 0.2.0: `bin/fleet-statusline.sh
  off` is the only thing that removes it, it refuses while a window would go
  blind, and `/fleet-sync-install` never touches the key.
- **The agent says its own state: OSC 7501, read by a relay** (issue #2536, EPIC
  #2535 C1). Claude Code ≥ 2.1.295 reports working / blocked (permission ·
  question · auth + its words) / done / idle / error as `ESC ] 7501 ; state=…:kind=…:msg=<b64>`,
  but only to a terminal that answers its `OSC 7501 ; ?` probe before the DA1
  reply — no env or setting forces it, and inside tmux nobody answers (tmux answers
  DA1 itself, so a `pipe-pane -IO` responder is always late). So `fleet-claude.sh`
  runs the agent under `bin/fleet-status-7501.py relay` in a tmux pane with a
  terminal: a pty that answers the probe IN the stream, passes every byte through
  untouched, keeps the wrapper's Ctrl+Z rule (a guard in the agent's process group)
  and stamps `@agent_status` (JSON: state, kind, msg ≤200, app, ts) +
  `@agent_status_ts`, and `@claude_state` through `set-claude-state.sh --via 7501`
  (working→working · blocked→needs perm|ask + `@claude_needs_detail` · done/idle→done ·
  error→exited · clear and a sub-task's `id=` entry keep it; no bell, no Stop
  logic). The inventory's column 29 `agentstatus=` carries it to the hub as the
  worker's `status_kind` / `status_msg`. `FLEET_STATUS_7501=0` (or no tty, no tmux)
  runs the agent bare, byte for byte as before. `fleet-status-7501-selftest.sh`.
  **And on the person's own terminal** (issue #2539, C4): tmux drops an OSC it does
  not know, so the relay splices each report back in as tmux passthrough right after
  the agent's own, once per depth 1..`FLEET_STATUS_REPLAY_DEPTH` (3: shell → stage →
  node; exactly one copy arrives bare — nothing on the node can see how deep its
  client is), and the node's `session-window-changed` / `client-session-changed`
  [75] hooks run `fleet-status-7501.py replay` — each terminal client's current
  window's state, or `state=clear`, onto its tty (never a control-mode client),
  only once a relay set `@agent_replay`. All three confs say `allow-passthrough on`
  (only a pane on screen passes). Ghostty shows it on the tab; iTerm2 has no OSC
  7501 and ignores it. `0` keeps it on the machine. `fleet-status-replay-selftest.sh`.
  **It is the PRIMARY source** (issue #2537, C2): every `@claude_state` write labels
  `@claude_state_src` (7501 · hook · classifier · carried · wrapper), and while
  `@agent_status_ts` is fresh (`fleet_primary_fresh`, `FLEET_STATE_PRIMARY_SECS` 120;
  the relay re-stamps a repeated report every 30 s) a hook leaves the state alone —
  except a worker's `blocked` and the prompt that clears it — and the classifier, the
  spinner's demotes and the native reconcile stay out. A carried state (migrate /
  move / restore) goes through `fleet_state_carry`, only before the agent's first
  report; the wrapper clears `@agent_status` before each launch. The reconcile writes
  each window's source to `reconcile.sources` and `primary=a/b` to its heartbeat
  (doctor `state` row: 主来源覆盖率). `state-primary-selftest.sh`; BREAK-IT `status-*`.
  **The reapers judge by it too** (issue #2540, C5): `fleet_reap_state` (one reader,
  `fleet-reap-live.py --state`) — the agent's last 7501 word (done/idle → done,
  error → exited, working/blocked kept), else `@claude_state`; no word and no stamp,
  or a working/blocked word, with no agent process under the pane → exited.
  `fleet-reap-live.py`, dash-reap's no-repo row and `fleet-cleanup.sh` read it; a 7501 done/error waives the young-agent gate
  (`idle` does not — a fresh agent says it before its seed lands).
  **What it asks travels with it** (issue #2538, C3): `kind=auth` is its own
  `@claude_needs` subtype; a needs row carries its kind + words (≤200, the current
  question only) as the sidebar's fields 17-18 (the row shows the start, the bar
  all of it), the hub cache's fields 27-28, `fleet ls`'s 在问 column / `fleet show`
  / `fleet answer`'s 题干, and the hub page's row + drawer — the agent's own
  status_kind / status_msg first, else the hooks' subtype + `@claude_needs_detail`
  (`inventory_row` fills the pair). Nothing asked ⇒ byte for byte as before.
  `ask-words-selftest.sh`.
- **The hub ships the `fleet` client, and `bin/` + `conf/` stay canonical**
  (issues #1470, #1486). `curl -fsSL <hub>/install | sh` serves
  `bin/fleet-install.sh` (hub URL filled in), which fetches `/install/manifest`
  and then `/install/<path>` for every file on it — `bin/fleet`, what it
  dispatches to, and the thin client plus its shared helpers — into
  `~/.local/share/claude-fleet/<path>` (the repo's own layout, so `$BIN/../conf`
  resolves), with a two-line `~/.local/bin/fleet` that runs the real one (a
  script, not a symlink: `fleet` finds its siblings in its own `$0` directory,
  which every dir-of-symlinks shadow relies on). **The repo keeps ONE copy of
  each client file** (issue #1803): `//go:embed` cannot reach `..`, so a hub
  build first runs `bin/fleet-client-pack.sh`, which copies the manifest's files
  into the gitignored `tokenledger/hub/api/fleetclient/pack/` (only
  `pack/doc.go` is committed) — `bin/fleet-client-pack.sh && docker build -t
  ccquota tokenledger/`; the Dockerfile refuses an empty pack, and a plain `go
  build` without one serves no client (`fleetclient.Packed`, 503 on `/install`).
  **The list is `fleetclient/manifest`, maintained there only**: `embed.go`
  parses it, the installer walks the served copy, and a node-only script
  (spawning, reaping, gh) stays off it. **A client installs only what a client
  uses** (issue #4826, EPIC #4823 C3): a file stays when `conf/client-runtime.list`
  names it (`bin/fleet-client-runtime.sh --check` holds the two lists together
  both ways, and every `bin/` file an installed script names is installed,
  served, or excused in its NOT_HERE); what only a hosting machine, a managed Mac
  or an admin runs is a `served` line — on the hub at `/install/<path>` (the
  one-line join / install curl it), never installed, fetched on first use by
  `fc_served` (`bin/fleet-client-lib.sh`) from where the client came from:
  `fleet users|hub|drill|release stats`, `fleet node join|install`, `fleet host
  on|trust-release-key` (BREAK-IT `client-pack-file-missing`). Never commit a
  copy back under `fleetclient/`; `bin/fleet-client-mirror.sh --check` reds a
  path missing from the repo, an unknown tag, an agent bundle block or a
  committed copy, and
  `TestFleetClientMatchesBin` (Go) + `bin/fleet-install-selftest.sh` leg A
  (shell, a sandbox pack) pin it from both sides. **The client follows
  STABLE, not the hub image** (issue #1805): the hub's `/version` names
  `refs/tags/stable`'s commit as `client_version` (+ `client_url`, its files
  proxied at `/install/stable/<sha>/` — only once they are on the hub, #4847;
  stable from the pushed release store, else `CCQUOTA_FLEET_UPSTREAM_HUB`'s signed
  releases, else GitHub ONLY when `CCQUOTA_FLEET_STABLE_REPO` is set; none = the
  image's pack, byte for byte), `/install` serves stable's
  own installer when it carries `fleet-install: stable-aware`, and a client with
  no hub asks GitHub (`FLEET_STABLE_API` / `FLEET_STABLE_RAW`). So moving stable
  is the whole release for both layers — `fleet-client-update.sh` (基础) and
  `fleet-install-sync.sh` (承载), dispatched by `bin/fleet-update.sh`
  (`fleet update`) — and the hub image is redeployed only for the hub's own
  changes. `fleet-update-selftest.sh` pins it. **A connected 看台 follows too** (issue #4916): `fleet-thin.py`
  runs `fleet-client-update.sh poll` every `FLEET_THIN_POLL_SECS` (120) while the
  line is up and, once a newer client is staged and the person idle
  (`FLEET_THIN_UPDATE_IDLE`, 30 s), ends the line, switches and execs it onto the
  same view; `fleet doctor --installs` lists the hub, every machine / pod the hub
  hears and each connected 看台 (`cv=` on its registry row) against stable, WARN
  past 10 min (BREAK-IT `client-stays-old`). **A client script reads
  `bin/fleet-client-core.sh`, never `fleet-lib.sh`** (issue #4825): the core
  holds what the client roads call (`$FLEET_C`, the fleet confs and sockets,
  node.env reads, the tool search) and is their ONLY definition — `fleet-lib.sh`
  sources it first; a machine-only branch loads the rest with `fleet_host_lib`
  (rc 1 on a client-only install). `client-core-selftest.sh` lints the client
  runtime list and runs the client's actions with and without `fleet-lib.sh`.
- **The node token never enters a pane's environment** (issue #1491).
  `ccquota lease|place|move` act as this machine's agent and need its token;
  `fleet_hub_lease` / `fleet_hub_place` / `fleet_hub_move` (`bin/fleet-lib.sh`)
  read it from `$FLEET_CONF_DIR/node.env` **inside the subshell that runs the
  command** (`_fleet_hub_env`) — never `export` it in a conf, a hook or a
  launcher, or every worker spawned from that pane inherits a node credential.
  No token anywhere → the default command is not run and the note says
  「no node token (… node.env missing)」, not 「hub unreachable」; a
  `FLEET_HUB_*_CMD` seam is never held to the token. A login whose agent predates
  `node.env` writes it once with `bin/fleet-hub-node.sh env --write` (from its
  launchd plist); `fleet-sync-logins.sh` does that for the other logins, and
  `fleet-doctor`'s `node` line WARNs on a login without one. **A worker_id's
  fleet UUID is the FLEET's**: `fleet_uuid` loads the conf with `TMUX` unset so
  the window's repo overlay (#788) never enters the hash — the hub only knows
  the UUID the inventory minted from the fleet conf's own repo + checkout.
- **A managed login's default agent configuration has ONE source each, and the
  sync only FILLS it** (issues #1558, #1559). `conf/claude-settings.default.json`
  is the default Claude Code settings (`fleet-hooks-merge.py defaults`);
  `conf/agent-defaults/` is the default package for BOTH agents — the user-scope
  MCP servers `context7` / `playwright` / `github` / `fetch`, Codex's
  `approval_policy` / `sandbox_mode` / `model_reasoning_effort`, one marker block
  for `~/.claude/CLAUDE.md` / `$CODEX_HOME/AGENTS.md` (`fleet-agent-defaults.py
  apply`), the repo's `skills/` for both homes. Fill only: a key / server the
  login already has — whatever its value — is never rewritten, `model` is never
  shipped, and the login's `config.toml` is edited as TEXT (its lines stay byte
  for byte; macOS python 3.9 has no tomllib, so never re-serialize it).
  `~/.claude/settings.fleet-override.json` / `~/.config/claude-fleet/agent-overrides.json`
  name what is never written. **Credentials never enter a config**: the `github`
  server's token is read by `bin/mcp-github.sh` from `gh auth token` at start;
  `fleet-agent-defaults-selftest.sh` leg 11 greps every shipped and merged file
  for one. Both run on every `fleet-install-apply.sh` move (`settings`, `agents`
  passes) — never add a second place that writes these files; `fleet-doctor`'s
  `settings` / `agents` rows count what a login still lacks. **A client-only
  computer gets none of it** (issue #4826, EPIC #4823 decision 1; #1725 shipped
  it there before): `conf/agent-bundle.manifest` (hooks · skills · commands ·
  MCP · the mod, and what applies them) is 承载's — `fleet host on` installs it
  with the whole tree. The client manifest carries no generated block
  (`fleet-client-mirror.sh --check` reds one), and the install line — which a
  client's update runs — takes out what an earlier client wired into the login
  (hooks through its `bin/fleet-hook-run.sh`, github / fetch MCP at its
  `bin/mcp-*.sh`, Claude's and Codex's), the person's own entries byte for byte,
  never on a full install or with `FLEET_HOST=1`. `fleet-install-apply.sh
  --bundle` stays until it is deleted; `fleet-agent-bundle-selftest.sh` pins
  both. **The hub hands ONE team layer on
  top, and local still wins** (issue #1726): `GET/PUT /v1/fleet/team-bundle`
  (PUT is the operator's; every PUT a version, a rollback a PUT of an older
  body — `fleet-agent-team.py put|restore|history`) holds an allow-listed
  bundle (mcp · hooks · skills · claude_settings · codex_config) that the hub
  AND the computer refuse when it carries anything credential-shaped.
  `bin/fleet-agent-team.py sync` composes fleet default < team < local after the
  agents pass, on install-sync's tick and at the client shell's start: an item
  is the team's only while it still holds what the team wrote, so a hand edit
  wins and a rollback undoes exactly the team's writes; `"team": "off"` in
  agent-overrides.json leaves the layer. Every item's source lands in
  `$FLEET_CONF_DIR/agent-effective.json`; the doctor's `agents` row prints the
  version. No hub ⇒ nothing fetched, nothing written (`fleet-agent-team-selftest.sh` A).
  **A new team version is pushed, not waited for** (issue #1899): the hub sends
  `team` {team_version} to every node whose hello listed `CapTeam` — on a PUT, and
  on each connection's first beat — and the agent runs `fleet-agent-team.py sync
  --hub-version N` (retried every beat until it succeeds; `team-push.json` feeds
  the doctor's `team` row 入口 vN · 本机 vM · 拉到 …). No team layer ⇒ nothing sent.
- **A machine has ONE fleet config file, `$FLEET_CONF_DIR/fleet.conf`** (issue
  #1623). `FLEET_HOST=1` (承载: this computer runs sessions — issue #1806; the old
  `FLEET_ROLE` is rewritten by `migrate` and read one more version) and
  `FLEET_HUB_URL` (the hub's address — written nowhere else) sit in `[common]`; `[client]` (only the shell,
  `FLEET_SHELL=1`) and `[node]` (everything but the shell) are `if` guards, so
  every reader that sources the file gets its own sections with no mirror and no
  parser. Credentials never enter it: `bin/fleet-conf.sh migrate` (run by
  `fleet-install-apply.sh`'s `conf` pass and by the client's start, `fleet`) moves any
  `*TOKEN/*SECRET/*PASSWORD` line to `secrets.env` (0600, sourced from
  `[common]`), and node.env / hub.json's token / `~/.ssh/fleet-cert` stay apart.
  It folds the install `fleet.conf`, `fleet.settings`, the one fleet's conf (down
  to its identity), `shell.conf` and hub.json's url, keeping each as `.bak`; every
  reader still reads the old paths for ONE version (EPIC #1615 decision 11) — the
  next batch deletes them, and the shell's conf-free mirror with them. The legacy
  flat-conf scans skip `fleet.conf` / `shell.conf` (not fleets). `fleet-doctor`'s
  `能力` row (the `role` row before #1806); `bin/fleet-conf-selftest.sh` pins all
  three kinds of computer + the degenerate. **A person reads two words, fleet and
  承载** (issue #1806): `fleet host on|off|status` is the switch, the doctor's first
  rows are `fleet` / `能力` / `承载`, and the hub's protocol keeps `node`
  (docs/dev/TERMS.md).
- **Machine-to-machine ssh rides a five-minute hub certificate, never a
  standing key** (issue #1626). `fleet-remote-view.sh`, `fleet-node-upgrade.sh
  --host` and `fleet-move.sh` get their ssh options from `bin/fleet-peer-cert.sh
  <machine> view|upgrade|move` (the node token asks `POST /v1/node/peer-cert`; the
  hub checks the target login is the same owner's, signs `~/.ssh/fleet-peer` for
  `sshca.PeerTTL`, audits it in `fleet_peer_certs`). Exit 1 = the hub said no or is
  down: pause and say so — never fall back to authorized_keys; exit 3 = no hub
  here: plain ssh, byte for byte. The answer carries the target's host keys too
  (issue #3050): written to `peer/known_hosts` under `fleet-<alias>`, the options
  add `HostKeyAlias` + `UserKnownHostsFile` — the hub's word, never TOFU (BREAK-IT
  `peerlink-hostkey-unknown`). Any new cross-machine ssh goes through it
  (`fleet-peer-cert-selftest.sh` I lints it).
- Claude Code re-reads `settings.json` hooks per turn, so running sessions pick
  up hook changes without a restart.
