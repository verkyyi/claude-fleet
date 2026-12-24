package mcp

// The console's session tools (task T4DN): what a person's own agent uses to
// manage their sessions — listed only when the hub runs the fleet module, served
// by api.CallSessionTool through the same roads the console takes.

// sessionCaveat rides every session tool: whose, and what it never does.
const sessionCaveat = " Only ever the caller's own sessions (a person's — the operator's shared " +
	"door has no conversation to talk to). Built from what the person's machines last reported to " +
	"the hub, so a state can be a few seconds old; a machine that went quiet is said (machine_lost), " +
	"never shown as idle."

// sessionWriteCaveat rides the tools that change something.
const sessionWriteCaveat = " A WRITE through the same road as the console's page; checked against " +
	"the scope this agent was granted. Never types into a terminal: the session's own gate takes, " +
	"queues or refuses the line, and the answer says which."

var sessionIDProp = map[string]any{"type": "string",
	"description": "A session's id from sessions_list (its worker id; the list's own id, fid:<id> or its task's T<n> also work)."}

func sessionToolSpecs() []toolSpec {
	return append(runtimeToolSpecs(), []toolSpec{
		{
			Name:  "sessions_list",
			Title: "My sessions",
			Description: "The caller's own Claude Code / Codex sessions on their machines — the console's 会话 list. " +
				"view: needs_you (default: asking a question or a permission, failed, stopped on an error, parked " +
				"waiting on you), live (everything not ended), ended (ended in the last 7 days), all. Each row: " +
				"id, title, task (T<n>), repo, agent, machine, status (needs_you · working · idle · ended), state " +
				"(the list's word), asking {kind, text} when it asks, can_talk, updated, url (its console page). " +
				"Plus counts and a one-line summary. There is no read/unread mark: a session whose turn ended is " +
				"idle (state turn_done)." + sessionCaveat,
			InputSchema: obj(map[string]any{
				"view": map[string]any{"type": "string", "enum": []string{"needs_you", "live", "ended", "all"}},
				"repo": map[string]any{"type": "string", "description": "Only sessions in this repo (owner/name or name)."},
			}),
		},
		{
			Name:  "session_get",
			Title: "One session",
			Description: "One of the caller's sessions: its row (as sessions_list), tokens_today, and — when it asks " +
				"something — pending: {pending_id (the fingerprint session_answer takes), kind (question · permission), " +
				"questions with their options, tool, summary}, read from the session's own gate (a few seconds at most). " +
				"pending_error says why it could not be read." + sessionCaveat,
			InputSchema: obj(map[string]any{"id": sessionIDProp}, "id"),
		},
		{
			Name:  "session_read",
			Title: "A session's last turns",
			Description: "The last turns of one session's conversation, oldest first: [{role (user · assistant · system), " +
				"kind (message · tool · note · error · stopped · image · page), text}]. A reply's pieces are one turn; a " +
				"tool step is its one-line summary, never its output; each text is clipped to 2000 characters. Read live " +
				"from the session's machine (source=live), else the copy the hub keeps beside the entry " +
				"(source=copy, copy_at). An ended session reads its history." + sessionCaveat,
			InputSchema: obj(map[string]any{"id": sessionIDProp,
				"limit": map[string]any{"type": "integer", "minimum": 1, "maximum": 50, "description": "Turns to return (default 20)."}}, "id"),
		},
		{
			Name:  "session_say",
			Title: "Say something to a session",
			Description: "Give a live session a line as its next turn — the console's composer (POST /v1/chat/say). " +
				"Answers state: sent (it took the line; a parked session is woken), queued (a turn is running or " +
				"someone is typing in its terminal — it goes in after), refused (nothing sent; reason). The same " +
				"idempotency_key never sends twice (for a day), and the session's door dedups the line too. " +
				"Cloud agent sessions keep their pinned profile and require runtime:use. Needs worker:message." + sessionWriteCaveat + sessionCaveat,
			InputSchema: obj(map[string]any{"id": sessionIDProp,
				"text":            map[string]any{"type": "string", "description": "The line, up to 20000 characters."},
				"engine":          engineProp,
				"idempotency_key": idemProp}, "id", "text", "idempotency_key"),
		},
		{
			Name:  "session_answer",
			Title: "Answer what a session asks",
			Description: "Answer the question or permission a session is asking — the console's answer buttons. " +
				"Give pending_id from session_get (omitted: the one it asks now), and one of: decision allow|deny (a " +
				"permission), option (an option's label, or its number in the first question), answers " +
				"{<question>: <label>} (several questions), or text (your own words). A pending_id that is no longer " +
				"the one it asks is refused, never applied to the new one. Needs worker:answer." + sessionWriteCaveat + sessionCaveat,
			InputSchema: obj(map[string]any{"id": sessionIDProp,
				"pending_id": map[string]any{"type": "string", "description": "The 16-hex fingerprint from session_get's pending."},
				"decision":   map[string]any{"type": "string", "enum": []string{"allow", "deny"}},
				"option":     map[string]any{"description": "An option's label (string) or its 1-based number (integer)."},
				"answers":    map[string]any{"type": "object", "description": "{<question text>: <option label>} for an ask of several questions."},
				"text":       map[string]any{"type": "string"}}, "id"),
		},
		{
			Name:  "session_stop",
			Title: "Stop a session's turn",
			Description: "Stop the session's current turn (Esc) — the console's stop button. The session stays open " +
				"and can be talked to again; nothing is closed or deleted. Needs worker:stop." + sessionWriteCaveat + sessionCaveat,
			InputSchema: obj(map[string]any{"id": sessionIDProp}, "id"),
		},
		{
			Name:  "session_new",
			Title: "Start new sessions",
			Description: "在云端新开 Agent 会话跑长任务，电脑关机也照跑（Start cloud agent sessions for long tasks）. " +
				"Start 1–8 new sessions, each with its first line as its first turn — the console's 新会话 " +
				"(POST /v1/chat/open): on the caller's home machine, with no repo. A repo or machine given is not " +
				"used and the item's note says so (worker_start opens an issue in a repo). An item's model (optional) is the " +
				"model its Claude session runs; the item echoes it once applied, else its notice says it ran on the " +
				"machine's default. Returns per item {id, url, state opened | failed, model?, notice?, error}; one item failing never fails the others. The same " +
				"idempotency_key opens each item at most once. For a saved cloud agent send only text and profile (daily@1) per item. Needs worker:start and, for a profile, runtime:use." + sessionWriteCaveat,
			InputSchema: obj(map[string]any{
				"items": map[string]any{"type": "array", "minItems": 1, "maxItems": 8, "items": map[string]any{
					"type": "object", "required": []string{"text"}, "properties": map[string]any{
						"text":    map[string]any{"type": "string", "description": "The first line."},
						"agent":   map[string]any{"type": "string", "enum": []string{"claude", "codex"}, "description": "Default claude."},
						"model":   modelProp,
						"repo":    map[string]any{"type": "string", "description": "Not used yet (see above)."},
						"machine": map[string]any{"type": "string", "description": "auto (default); another is not used yet."},
						"site":    siteProp,
						"engine":  engineProp, "profile": runtimeProfileProp,
					}}},
				"idempotency_key": idemProp}, "items", "idempotency_key"),
		},
		{
			Name:  "task_list",
			Title: "My task records",
			Description: "The caller's task records (T<n>), newest first, each with its session's live word off the " +
				"inventory — the console's 任务 list." + sessionCaveat,
			InputSchema: obj(map[string]any{"limit": map[string]any{"type": "integer", "minimum": 1, "maximum": 500, "description": "Default 50."}}),
		},
		{
			Name:        "task_get",
			Title:       "One task record",
			Description: "One of the caller's task records by T<n>, its code or its ID." + sessionCaveat,
			InputSchema: obj(map[string]any{"ref": map[string]any{"type": "string"}}, "ref"),
		},
		{
			Name:  "wait",
			Title: "Wait for sessions to change",
			Description: "Hold until one of the caller's sessions changes: until needs_you (default: a session starts " +
				"asking / fails / parks waiting on you — with no cursor, those already waiting are returned at once), " +
				"done (a working session stops working) or any (any change of state). ids narrows it to some sessions. " +
				"Returns {events: [{id, title, from, to, state, asking?, at, url}], cursor, timed_out}; pass cursor back " +
				"to wait from where this answer left off, nothing missed or repeated. timeout_s ≤300 (default 60; one call is held at most 110 s, then answers timed_out — wait again with the cursor). Reads " +
				"the hub's cached list (never a machine); at most 3 waits per person at once." + sessionCaveat,
			InputSchema: obj(map[string]any{
				"ids":       map[string]any{"type": "array", "items": map[string]any{"type": "string"}},
				"until":     map[string]any{"type": "string", "enum": []string{"needs_you", "done", "any"}},
				"cursor":    map[string]any{"type": "string"},
				"timeout_s": map[string]any{"type": "integer", "minimum": 1, "maximum": 300},
			}),
		},
		{
			Name:  "schedules_list",
			Title: "My scheduled tasks",
			Description: "我的云端定时任务列表与用量（My scheduled tasks and usage）. " +
				"The caller's scheduled tasks — the console's 定时任务 page: each schedule {spec {id, revision, " +
				"name, prompt, agent, model, cron | at, timezone, enabled, delivery {wechat, livepage}}, sync_state, observed (its " +
				"last run as the machine reported it)}, plus used and limits (tasks · daily_slots · daily_starts · " +
				"concurrent) and unread. A scheduled task runs in the cloud on the person's own Tokenman machine, so " +
				"it keeps running when their computer is off." + scheduleCaveat,
			InputSchema: obj(map[string]any{}),
		},
		{
			Name:        "schedule_get",
			Title:       "One scheduled task and its runs",
			Description: "One scheduled task by id: its definition (with the revision schedule_update needs) and its recent runs, each with its state, its session and how its result was delivered: delivery.wechat sent (on WeChat, delivery.wechat_channel says which road) · sent_by_email (WeChat could not be reached; it went by mail) · pending · undelivered; delivery.livepage likewise." + scheduleCaveat,
			InputSchema: obj(map[string]any{"id": scheduleIDProp}, "id"),
		},
		{
			Name:  "schedule_create",
			Title: "Set up a scheduled task",
			Description: "云端定时任务：每天/每周定时自动跑，电脑关机也照跑，结果推送到微信（Cloud scheduled task, results to WeChat）. " +
				"Set up a task that runs on a schedule in the cloud — every day at 08:00, every Monday, once at a " +
				"time — on the person's own Tokenman machine, so it keeps running when their computer is off. Each run " +
				"is a fresh Claude Code / Codex session given prompt as its first turn (up to an hour); its result " +
				"reaches the person on WeChat (default unless start_paused); where result pages are on, each run also updates the task's own private result page and the WeChat card opens it. Give cron " +
				"(five fields, minute hour day month weekday, at most hourly) OR at (HH:MM, once a day); timezone " +
				"defaults to Asia/Shanghai. Write prompt as a complete instruction a new session can follow alone. " +
				"Refused past the person's limits (schedules_list shows them). The same idempotency_key never creates " +
				"twice. Needs worker:start." + scheduleCaveat,
			InputSchema: obj(map[string]any{
				"name":         map[string]any{"type": "string", "description": "A short name, 1–120 characters."},
				"prompt":       map[string]any{"type": "string", "description": "What each run does, as its first turn (1–16000 characters)."},
				"agent":        map[string]any{"type": "string", "enum": []string{"claude", "codex"}, "description": "Default: the hub's default agent."},
				"model":        modelProp,
				"mcp":          scheduleMCPProp,
				"cron":         map[string]any{"type": "string", "description": "e.g. \"0 8 * * *\" (08:00 every day), \"30 9 * * 1\" (Mondays 09:30)."},
				"at":           map[string]any{"type": "string", "description": "HH:MM, once a day (instead of cron)."},
				"start_paused": map[string]any{"type": "boolean", "description": "Only with profile. Save without automatic runs. Use schedule_run_now to try it and schedule_update with resume to enable the schedule. Defaults to in-app delivery when true."},
				"timezone":     map[string]any{"type": "string", "description": "IANA name, default Asia/Shanghai."},
				"delivery":     scheduleDeliveryProp,
				"site":         siteProp,
				"engine":       engineProp, "profile": runtimeProfileProp,
				"push":            pushProp,
				"idempotency_key": idemProp}, "name", "prompt", "idempotency_key"),
		},
		{
			Name:  "schedule_update",
			Title: "Change, pause, resume or delete a scheduled task",
			Description: "action update (with the fields to change), pause, resume or delete one scheduled task. revision " +
				"is its current revision from schedule_get; an older one is refused (someone changed it since) — read " +
				"again and retry. Needs worker:start." + scheduleCaveat,
			InputSchema: obj(map[string]any{
				"id":              scheduleIDProp,
				"revision":        map[string]any{"type": "integer", "minimum": 1},
				"action":          map[string]any{"type": "string", "enum": []string{"update", "pause", "resume", "delete"}},
				"name":            map[string]any{"type": "string"},
				"prompt":          map[string]any{"type": "string"},
				"agent":           map[string]any{"type": "string", "enum": []string{"claude", "codex"}},
				"model":           map[string]any{"type": "string", "description": "As schedule_create's; \"\" goes back to the machine's default."},
				"mcp":             scheduleMCPProp,
				"cron":            map[string]any{"type": "string"},
				"at":              map[string]any{"type": "string"},
				"timezone":        map[string]any{"type": "string"},
				"delivery":        scheduleDeliveryProp,
				"site":            siteProp,
				"engine":          engineProp,
				"profile":         runtimeProfileProp,
				"push":            pushProp,
				"idempotency_key": idemProp}, "id", "revision", "action", "idempotency_key"),
		},
		{
			Name:  "schedule_run_now",
			Title: "Run a scheduled task now",
			Description: "Start one run of a scheduled task now, outside its schedule (counts toward the day's starts). " +
				"Answers with the run; follow it with schedule_get or the session tools. Needs worker:start." + scheduleCaveat,
			InputSchema: obj(map[string]any{"id": scheduleIDProp, "idempotency_key": idemProp}, "id", "idempotency_key"),
		},
	}...)
}

// scheduleCaveat rides every schedule tool.
const scheduleCaveat = " Only ever the caller's own schedules, through the console's own road: the same limits, " +
	"checks and install onto their machine."

var scheduleIDProp = map[string]any{"type": "string", "description": "A schedule's id from schedules_list (schedule-…)."}

// modelProp is the optional model a session (or each run of a schedule) runs:
// the hub's allowlist decides (fleet.mcp_models).
var modelProp = map[string]any{"type": "string",
	"description": "Optional model for a Claude session: opus, sonnet or haiku — the allowed values come from the hub's " +
		"allowlist (a value it does not list is refused, naming the allowed ones). Default: the machine's default model. " +
		"Not choosable for codex."}

// scheduleMCPProp is the MCP servers each run of a schedule starts.
var scheduleMCPProp = map[string]any{"type": "array", "items": map[string]any{"type": "string"}, "maxItems": 32,
	"description": "The MCP servers each run starts, by the names they have on the person's machine (e.g. [\"space\", \"github\"]); " +
		"the fleet's own are always there. [] starts only those; [\"*\"] or leaving it out on create starts every server " +
		"configured there. A name the machine does not have is skipped and said in the run's log. Fewer servers = less memory per run. " +
		"Not for a schedule on a cloud profile or the shared task runner."}

var scheduleDeliveryProp = map[string]any{"type": "object", "description": "Where each run's result goes. Default on create: {wechat: true}.",
	"properties": map[string]any{"wechat": map[string]any{"type": "boolean"}, "livepage": map[string]any{"type": "boolean", "description": "Only for a task on a cloud profile whose LivePage tools include save_private_page; leave it unset otherwise."}}}

// siteProp is where a task runs on the shared task runner: auto (default:
// Codex on the mainland runners when one is up, else global; Claude always
// global) · cn (the mainland runners; Codex only — falls back to global
// after a short wait when none answers, and says so) · global.
// pushProp is when a run's WeChat card goes (the result page is written every run).
var pushProp = map[string]any{"type": "string", "enum": []string{"every", "change", "never"},
	"description": "When each run's WeChat card goes: every (each run) · change (only when the result changed since the last run — the agent judges; " +
		"a run that cannot tell sends it) · never (no card). The task's result page is updated every run either way. Default on create: change for " +
		"monitoring, price and alert tasks (read from the prompt), else every. Sets delivery.wechat; give one or the other."}

var engineProp = map[string]any{"type": "string", "enum": []string{"auto", "light", "full"},
	"description": "How it runs on the shared task runner: auto (default — read from the words: code, files, repos, data processing need full) · light (web search, fetch and writing only: no shell, no files; it hands itself to full when it finds it needs one) · full (a shell in a sandbox). Ignored where the light engine is off and on a machine session."}

var siteProp = map[string]any{"type": "string", "enum": []string{"auto", "cn", "global"},
	"description": "Where it runs on the shared task runner: auto (default) · cn (mainland, Codex only; falls back to global after a short wait if no mainland runner answers, said in the task) · global. Claude always runs global."}
