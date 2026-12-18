package store

import (
	"crypto/rand"
	"database/sql"
	"errors"
	"fmt"
	"strconv"
	"strings"
	"time"
)

// The task runner's queue (docs/dev/TASK-RUNNER.md): ONE row per conversation
// a person handed the shared runner over MCP — rt<id> — and one turn of it at
// a time. A follow-up re-queues the same row with the next turn, resuming the
// agent's thread from the archive the last turn handed in.
//
// States: queued → running → idle | failed; cancelled from any of them. A
// running row is held by one runner under a lease its heartbeat extends; a
// lapsed lease is the hub's sweep's to re-queue or fail. Every write that ends
// a turn is guarded on the row still running under that runner, so a late
// word from a runner that lost its lease changes nothing.
//
// runner_task_events is what session_read shows: one line per turn's input,
// progress note and answer. Times are svcTS text, as svc_runs'.
const runnerTasksSchema = `
CREATE TABLE IF NOT EXISTS runner_tasks (
  id           INTEGER PRIMARY KEY AUTOINCREMENT,
  principal    TEXT NOT NULL,
  agent        TEXT NOT NULL,
  model        TEXT NOT NULL DEFAULT '',
  title        TEXT NOT NULL DEFAULT '',
  idem_key     TEXT NOT NULL,
  state        TEXT NOT NULL DEFAULT 'queued',
  turn         INTEGER NOT NULL DEFAULT 1,
  prompt       TEXT NOT NULL DEFAULT '',
  attempt      INTEGER NOT NULL DEFAULT 0,
  cancel       INTEGER NOT NULL DEFAULT 0,
  lease_owner  TEXT NOT NULL DEFAULT '',
  lease_until  TEXT NOT NULL DEFAULT '',
  pass_id      TEXT NOT NULL DEFAULT '',
  deadline_at  TEXT NOT NULL DEFAULT '',
  thread_id    TEXT NOT NULL DEFAULT '',
  archive      TEXT NOT NULL DEFAULT '',
  archive_at   TEXT NOT NULL DEFAULT '',
  final        TEXT NOT NULL DEFAULT '',
  files_json   TEXT NOT NULL DEFAULT '',
  usage_json   TEXT NOT NULL DEFAULT '',
  error_code   TEXT NOT NULL DEFAULT '',
  error        TEXT NOT NULL DEFAULT '',
  created      TEXT NOT NULL,
  updated      TEXT NOT NULL,
  started      TEXT NOT NULL DEFAULT '',
  finished     TEXT NOT NULL DEFAULT '',
  UNIQUE (principal, idem_key)
);
CREATE INDEX IF NOT EXISTS runner_tasks_state ON runner_tasks(state, updated);
CREATE INDEX IF NOT EXISTS runner_tasks_principal ON runner_tasks(principal, id);
CREATE TABLE IF NOT EXISTS runner_task_events (
  id      INTEGER PRIMARY KEY AUTOINCREMENT,
  task_id INTEGER NOT NULL,
  turn    INTEGER NOT NULL,
  at      TEXT NOT NULL,
  role    TEXT NOT NULL,
  kind    TEXT NOT NULL,
  text    TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS runner_task_events_task ON runner_task_events(task_id, id);
CREATE TABLE IF NOT EXISTS runner_task_outputs (
  id       INTEGER PRIMARY KEY AUTOINCREMENT,
  task_id  INTEGER NOT NULL,
  turn     INTEGER NOT NULL,
  path     TEXT NOT NULL,
  size     INTEGER NOT NULL,
  s3_key   TEXT NOT NULL DEFAULT '',
  content  TEXT NOT NULL DEFAULT '',
  created  TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS runner_task_outputs_task ON runner_task_outputs(task_id, id);
CREATE INDEX IF NOT EXISTS runner_task_outputs_created ON runner_task_outputs(created);`

// Runner task states.
const (
	RunnerQueued    = "queued"
	RunnerRunning   = "running"
	RunnerIdle      = "idle"
	RunnerFailed    = "failed"
	RunnerCancelled = "cancelled"
)

// RunnerTask is one conversation on the shared runner.
type RunnerTask struct {
	ID         int64
	Principal  string
	Agent      string
	Model      string
	Title      string
	IdemKey    string
	State      string
	Turn       int
	Prompt     string
	Attempt    int
	Cancel     bool
	LeaseOwner string
	LeaseUntil *time.Time
	PassID     string
	DeadlineAt *time.Time
	ThreadID   string
	Archive    string
	ArchiveAt  *time.Time
	Final      string
	FilesJSON  string
	UsageJSON  string
	ErrorCode  string
	Error      string
	Created    time.Time
	Updated    time.Time
	Started    *time.Time
	Finished   *time.Time
	// Site is where the person asked it to run: auto · cn · global ("" =
	// auto, a row from before sites). Placed is the pool whose runners may
	// take its queued turn: aws ("" too) or ack — never ack for a Claude task
	// (docs/dev/TASK-RUNNER.md «Sites»). PlacedAt is when it was put there.
	Site     string
	Placed   string
	PlacedAt *time.Time
	// Engine is how its queued turn runs (docs/dev/TASK-RUNNER.md «Engines»):
	// full ("" too — a shell in a sandbox, today's road) or light (the agent's
	// SDK in-process: web search, fetch, write, no shell). Escalations counts
	// the light runs that handed this turn to full (at most one a turn).
	Engine      string
	Escalations int
	ToolLease   string `json:"-"`
	Runtime     string // immutable profile ID and version, empty for classic turns
}

// Runner engines.
const (
	RunnerEngineFull  = "full"
	RunnerEngineLight = "light"
)

// EngineOf is a row's engine: "" reads as full.
func (t RunnerTask) EngineOf() string {
	if t.Engine == RunnerEngineLight {
		return RunnerEngineLight
	}
	return RunnerEngineFull
}

// Runner pools: where a runner runs (it says so when it claims).
const (
	RunnerSiteAWS = "aws"
	RunnerSiteACK = "ack"
)

// RunnerPool is a row's pool: "" reads as aws.
func (t RunnerTask) Pool() string {
	if t.Placed == RunnerSiteACK {
		return RunnerSiteACK
	}
	return RunnerSiteAWS
}

// RunnerTaskRef is a runner task's id as the MCP tools show it: rt42.
func RunnerTaskRef(id int64) string { return "rt" + strconv.FormatInt(id, 10) }

// ParseRunnerTaskRef reads rt42 back; 0 when it is not one.
func ParseRunnerTaskRef(ref string) int64 {
	rest, ok := strings.CutPrefix(strings.TrimSpace(ref), "rt")
	if !ok {
		return 0
	}
	n, err := strconv.ParseInt(rest, 10, 64)
	if err != nil || n <= 0 || strconv.FormatInt(n, 10) != rest {
		return 0
	}
	return n
}

// Ref is the task's rt<id>.
func (t RunnerTask) Ref() string { return RunnerTaskRef(t.ID) }

// RunnerEvent is one line of a conversation.
type RunnerEvent struct {
	ID     int64
	TaskID int64
	Turn   int
	At     time.Time
	Role   string // user · assistant · system
	Kind   string // message · tool · note · error · file
	Text   string
}

const runnerTaskCols = `id, principal, agent, model, title, idem_key, state, turn, prompt, attempt, cancel, lease_owner,
	lease_until, pass_id, deadline_at, thread_id, archive, archive_at, final, files_json, usage_json, error_code, error,
	created, updated, started, finished, site, placed, placed_at, engine, escalations, runtime_ref, tool_lease`

func scanRunnerTask(sc interface{ Scan(...any) error }) (RunnerTask, error) {
	var t RunnerTask
	var cancel int
	var lease, deadline, archiveAt, created, updated, started, finished, placedAt string
	if err := sc.Scan(&t.ID, &t.Principal, &t.Agent, &t.Model, &t.Title, &t.IdemKey, &t.State, &t.Turn, &t.Prompt,
		&t.Attempt, &cancel, &t.LeaseOwner, &lease, &t.PassID, &deadline, &t.ThreadID, &t.Archive, &archiveAt,
		&t.Final, &t.FilesJSON, &t.UsageJSON, &t.ErrorCode, &t.Error, &created, &updated, &started, &finished,
		&t.Site, &t.Placed, &placedAt, &t.Engine, &t.Escalations, &t.Runtime, &t.ToolLease); err != nil {
		return t, err
	}
	t.PlacedAt = svcTimeRead(placedAt)
	t.Cancel = cancel != 0
	t.LeaseUntil, t.DeadlineAt, t.ArchiveAt = svcTimeRead(lease), svcTimeRead(deadline), svcTimeRead(archiveAt)
	t.Started, t.Finished = svcTimeRead(started), svcTimeRead(finished)
	if c := svcTimeRead(created); c != nil {
		t.Created = *c
	}
	if u := svcTimeRead(updated); u != nil {
		t.Updated = *u
	}
	return t, nil
}

// EnsureRunnerTasks creates the runner's tables (idempotent).
func (s *Store) EnsureRunnerTasks() error {
	if _, err := s.write.Exec(s.d.ddl(runnerTasksSchema + runnerSitesSchema + runtimeSchema)); err != nil {
		return fmt.Errorf("create runner tables: %w", err)
	}
	for _, c := range [][2]string{{"site", "TEXT NOT NULL DEFAULT ''"}, {"placed", "TEXT NOT NULL DEFAULT ''"},
		{"placed_at", "TEXT NOT NULL DEFAULT ''"}, {"engine", "TEXT NOT NULL DEFAULT ''"},
		{"escalations", "INTEGER NOT NULL DEFAULT 0"}, {"runtime_ref", "TEXT NOT NULL DEFAULT ''"}, {"tool_lease", "TEXT NOT NULL DEFAULT ''"}} {
		if err := s.addColumn("runner_tasks", c[0], c[1]); err != nil {
			return err
		}
	}
	if err := s.addColumn("runner_sites", "engines", "TEXT NOT NULL DEFAULT ''"); err != nil {
		return err
	}
	return nil
}

// ErrRunnerState is a write the row's state does not allow.
var ErrRunnerState = errors.New("the task is not in a state that allows this")

// CreateRunnerTask queues t's first turn unless its person already used its
// idempotency key: then that row comes back and created is false.
func (s *Store) CreateRunnerTask(t RunnerTask, now time.Time) (task RunnerTask, created bool, err error) {
	if t.Principal == "" || t.Agent == "" || t.IdemKey == "" || t.Prompt == "" {
		return RunnerTask{}, false, errors.New("a runner task needs a principal, an agent, a key and its first words")
	}
	if err := runnerPoolAllows(t.Placed, t.Agent); err != nil {
		return RunnerTask{}, false, err
	}
	tx, err := s.write.Begin()
	if err != nil {
		return RunnerTask{}, false, err
	}
	defer tx.Rollback()
	res, err := tx.Exec(s.d.insertIgnore(`INSERT OR IGNORE INTO runner_tasks (principal, agent, model, title, idem_key,
		state, turn, prompt, created, updated, site, placed, placed_at, engine, runtime_ref) VALUES (?, ?, ?, ?, ?, 'queued', 1, ?, ?, ?, ?, ?, ?, ?, ?)`),
		t.Principal, t.Agent, t.Model, t.Title, t.IdemKey, t.Prompt, svcTime(now), svcTime(now), t.Site, t.Placed, svcTime(now), t.Engine, t.Runtime)
	if err != nil {
		return RunnerTask{}, false, err
	}
	n, _ := res.RowsAffected()
	task, err = scanRunnerTask(tx.QueryRow(`SELECT `+runnerTaskCols+` FROM runner_tasks WHERE principal = ? AND idem_key = ?`,
		t.Principal, t.IdemKey))
	if err != nil {
		return RunnerTask{}, false, err
	}
	if n == 1 {
		if err := addRunnerEvent(tx, task.ID, 1, "user", "message", t.Prompt, now); err != nil {
			return RunnerTask{}, false, err
		}
	}
	return task, n == 1, tx.Commit()
}

// RunnerTask reads one row; sql.ErrNoRows when there is none.
func (s *Store) RunnerTask(id int64) (RunnerTask, error) {
	return scanRunnerTask(s.write.QueryRow(`SELECT `+runnerTaskCols+` FROM runner_tasks WHERE id = ?`, id))
}

// RunnerTasksOf is principal's rows touched since since, newest first (the
// archive left out: a list never carries it).
func (s *Store) RunnerTasksOf(principal string, since time.Time) ([]RunnerTask, error) {
	return s.runnerTasksWhere(`principal = ? AND updated >= ? ORDER BY id DESC LIMIT 200`, principal, svcTime(since))
}

// RunnerTasksIn lists every row in state, oldest first.
func (s *Store) RunnerTasksIn(state string) ([]RunnerTask, error) {
	return s.runnerTasksWhere(`state = ? ORDER BY id`, state)
}

func (s *Store) runnerTasksWhere(where string, args ...any) ([]RunnerTask, error) {
	cols := strings.Replace(runnerTaskCols, "archive,", "'' AS archive,", 1)
	rows, err := s.write.Query(`SELECT `+cols+` FROM runner_tasks WHERE `+where, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []RunnerTask
	for rows.Next() {
		t, err := scanRunnerTask(rows)
		if err != nil {
			return nil, err
		}
		out = append(out, t)
	}
	return out, rows.Err()
}

// RunnerDemand is how many turns wait and how many run in the aws pool (the
// one the hub scales; a turn placed on ack is the mainland runners').
func (s *Store) RunnerDemand() (queued, running int, err error) {
	err = s.write.QueryRow(`SELECT
		COALESCE(SUM(CASE WHEN state = 'queued' THEN 1 ELSE 0 END), 0),
		COALESCE(SUM(CASE WHEN state = 'running' THEN 1 ELSE 0 END), 0)
		FROM runner_tasks WHERE state IN ('queued', 'running') AND placed <> 'ack'`).Scan(&queued, &running)
	return queued, running, err
}

// RunnerClaim is what one claim may take.
type RunnerClaim struct {
	Runtime   bool // understands the leased tool bridge
	Owner     string
	Max       int
	GlobalMax int
	// PerPerson is a person's running limit (≤ 0: GlobalMax holds alone).
	PerPerson func(principal string) int
	Lease     time.Duration
	Turn      time.Duration
	// Site is the claiming runner's pool ("" = aws); it takes only rows
	// placed there. Agents is what it can run (empty = claude and codex).
	// An ack runner is never handed a Claude task, whatever it says.
	Site   string
	Agents []string
	// Engines is what it runs (empty = full only: a runner from before
	// engines); MaxFull caps the full turns of this claim (0 = Max alone).
	Engines []string
	MaxFull int
	// Hold says a queued turn is not to be claimed yet (nil: none held) —
	// a turn put back because the credential core could not be asked waits
	// out its back-off (api runnerReturnBook).
	Hold func(id int64) bool
}

// runs says whether c runs engine.
func (c RunnerClaim) runs(engine string) bool {
	if len(c.Engines) == 0 {
		return engine == RunnerEngineFull
	}
	for _, e := range c.Engines {
		if e == engine {
			return true
		}
	}
	return false
}

// takes says whether a runner of c may run t.
func (c RunnerClaim) takes(t RunnerTask) bool {
	site := c.Site
	if site != RunnerSiteACK {
		site = RunnerSiteAWS
	}
	if (t.Runtime != "" && !c.Runtime) || t.Pool() != site || runnerPoolAllows(site, t.Agent) != nil || !c.runs(t.EngineOf()) {
		return false
	}
	if len(c.Agents) == 0 {
		return true
	}
	for _, a := range c.Agents {
		if a == t.Agent {
			return true
		}
	}
	return false
}

// ClaimRunnerTasks moves queued turns to running for c.Owner, oldest first,
// while no person passes their limit and all of them stay under GlobalMax —
// one writer at a time, so two hub replicas never pass either.
func (s *Store) ClaimRunnerTasks(c RunnerClaim, now time.Time) ([]RunnerTask, error) {
	if c.Owner == "" || c.Max <= 0 {
		return nil, nil
	}
	// each waiting person's limit, read BEFORE the claim's transaction: the
	// limit reads the database itself, and the claim holds its one writer
	limits := map[string]int{}
	if c.PerPerson != nil {
		who, err := scanStrings(s.write, `SELECT DISTINCT principal FROM runner_tasks WHERE state = 'queued'`)
		if err != nil {
			return nil, err
		}
		for _, p := range who {
			limits[p] = c.PerPerson(p)
		}
	}
	tx, err := s.write.Begin()
	if err != nil {
		return nil, err
	}
	defer tx.Rollback()
	if err := s.d.claimWrites(tx, "runner_tasks"); err != nil {
		return nil, err
	}
	rows, err := tx.Query(`SELECT ` + runnerTaskCols + ` FROM runner_tasks WHERE state IN ('queued', 'running')
		ORDER BY updated, id` + s.d.forUpdate())
	if err != nil {
		return nil, err
	}
	var live []RunnerTask
	for rows.Next() {
		t, err := scanRunnerTask(rows)
		if err != nil {
			rows.Close()
			return nil, err
		}
		live = append(live, t)
	}
	rows.Close()
	if err := rows.Err(); err != nil {
		return nil, err
	}
	running, per, full := 0, map[string]int{}, 0
	for _, t := range live {
		if t.State == RunnerRunning {
			running++
			per[t.Principal]++
		}
	}
	var out []RunnerTask
	for _, t := range live {
		if len(out) >= c.Max || (c.GlobalMax > 0 && running >= c.GlobalMax) {
			break
		}
		if t.State != RunnerQueued || t.Cancel || !c.takes(t) {
			continue
		}
		if c.Hold != nil && c.Hold(t.ID) {
			continue
		}
		if lim := limits[t.Principal]; lim > 0 && per[t.Principal] >= lim {
			continue
		}
		if c.MaxFull > 0 && t.EngineOf() == RunnerEngineFull && full >= c.MaxFull {
			continue
		}
		lease, deadline := now.Add(c.Lease), now.Add(c.Turn)
		if t.Runtime != "" {
			t.ToolLease = rand.Text()
		}
		// the pool's rule once more in the write itself: an ack claim moves a Codex row only
		res, err := tx.Exec(`UPDATE runner_tasks SET state = 'running', attempt = attempt + 1, lease_owner = ?,tool_lease=?,
			lease_until = ?, deadline_at = ?, started = ?, updated = ? WHERE id = ? AND state = 'queued'
			AND (? <> 'ack' OR (agent = 'codex' AND placed = 'ack'))`,
			c.Owner, t.ToolLease, svcTime(lease), svcTime(deadline), svcTime(now), svcTime(now), t.ID, c.Site)
		if err != nil {
			return nil, err
		}
		if n, _ := res.RowsAffected(); n != 1 {
			continue
		}
		if t.EngineOf() == RunnerEngineFull {
			full++
		}
		t.State, t.Attempt, t.LeaseOwner = RunnerRunning, t.Attempt+1, c.Owner
		t.LeaseUntil, t.DeadlineAt = &lease, &deadline
		st := now.UTC()
		t.Started = &st
		per[t.Principal]++
		running++
		out = append(out, t)
	}
	return out, tx.Commit()
}

// SetRunnerPass records the model pass a claimed turn was handed.
func (s *Store) SetRunnerPass(id int64, owner, passID string) error {
	_, err := s.write.Exec(`UPDATE runner_tasks SET pass_id = ? WHERE id = ? AND state = 'running' AND lease_owner = ?`,
		passID, id, owner)
	return err
}

// HeartbeatRunnerTask extends a running turn's lease for its runner; ok is
// false when the row is no longer running under owner.
func (s *Store) HeartbeatRunnerTask(id int64, owner string, until, now time.Time) (RunnerTask, bool, error) {
	res, err := s.write.Exec(`UPDATE runner_tasks SET lease_until = ?, updated = ? WHERE id = ? AND state = 'running'
		AND lease_owner = ?`, svcTime(until), svcTime(now), id, owner)
	if err != nil {
		return RunnerTask{}, false, err
	}
	n, _ := res.RowsAffected()
	t, err := s.RunnerTask(id)
	return t, n == 1 && err == nil, err
}

// RunnerTurnEnd is how a runner ends a turn.
type RunnerTurnEnd struct {
	State     string // idle · failed · cancelled
	Final     string
	ThreadID  string
	Archive   string // "" keeps the one held
	FilesJSON string
	UsageJSON string
	ErrorCode string
	Error     string
}

// FinishRunnerTurn ends the running turn of id. owner "" is the hub's own
// sweep (any lease); else only that runner's. changed is false when it was
// not running (under owner).
func (s *Store) FinishRunnerTurn(id int64, owner string, e RunnerTurnEnd, now time.Time) (RunnerTask, bool, error) {
	if e.State != RunnerIdle && e.State != RunnerFailed && e.State != RunnerCancelled {
		return RunnerTask{}, false, fmt.Errorf("a turn ends idle, failed or cancelled, not %q", e.State)
	}
	q := `UPDATE runner_tasks SET state = ?, final = ?, files_json = ?, usage_json = ?, error_code = ?, error = ?,
		thread_id = CASE WHEN ? <> '' THEN ? ELSE thread_id END,
		archive = CASE WHEN ? <> '' THEN ? ELSE archive END,
		archive_at = CASE WHEN ? <> '' THEN ? ELSE archive_at END,
		lease_owner = '', lease_until = '', finished = ?, updated = ? WHERE id = ? AND state = 'running'`
	args := []any{e.State, e.Final, e.FilesJSON, e.UsageJSON, e.ErrorCode, e.Error, e.ThreadID, e.ThreadID,
		e.Archive, e.Archive, e.Archive, svcTime(now), svcTime(now), svcTime(now), id}
	if owner != "" {
		q += ` AND lease_owner = ?`
		args = append(args, owner)
	}
	res, err := s.write.Exec(q, args...)
	if err != nil {
		return RunnerTask{}, false, err
	}
	n, _ := res.RowsAffected()
	t, err := s.RunnerTask(id)
	return t, n == 1, err
}

// RequeueRunnerTask puts a running turn whose runner went silent back in the
// queue (the same turn, the same words).
func (s *Store) RequeueRunnerTask(id int64, now time.Time) (bool, error) {
	res, err := s.write.Exec(`UPDATE runner_tasks SET state = 'queued', lease_owner = '', lease_until = '', pass_id = '',
		deadline_at = '', updated = ? WHERE id = ? AND state = 'running'`, svcTime(now), id)
	if err != nil {
		return false, err
	}
	n, _ := res.RowsAffected()
	return n == 1, nil
}

// ReturnRunnerTask puts owner's running turn whose pass could not be minted
// back in the queue unspent (the remote core did not answer): its attempt
// goes back to what it was before the claim, so it is not one of the turn's
// tries. ok is false when it is no longer running under owner.
func (s *Store) ReturnRunnerTask(id int64, owner string, now time.Time) (bool, error) {
	res, err := s.write.Exec(`UPDATE runner_tasks SET state = 'queued', attempt = CASE WHEN attempt > 0 THEN attempt - 1 ELSE 0 END,
		lease_owner = '', lease_until = '', pass_id = '', deadline_at = '', started = '', updated = ?
		WHERE id = ? AND state = 'running' AND lease_owner = ?`, svcTime(now), id, owner)
	if err != nil {
		return false, err
	}
	n, _ := res.RowsAffected()
	return n == 1, nil
}

// RunnerEscalateMax is how many times one turn may be handed from the light
// engine to the full one.
const RunnerEscalateMax = 1

// EscalateRunnerTask puts owner's running LIGHT turn back in the queue on the
// full engine — the same turn, the same words, the same pool (a Codex turn on
// ack stays there; a Claude turn is never on ack) — once a turn at most; ok
// is false when it is not running light under owner or already escalated.
func (s *Store) EscalateRunnerTask(id int64, owner string, now time.Time) (bool, error) {
	res, err := s.write.Exec(`UPDATE runner_tasks SET state = 'queued', engine = 'full', escalations = escalations + 1,
		attempt = 0, lease_owner = '', lease_until = '', pass_id = '', deadline_at = '', updated = ?
		WHERE id = ? AND state = 'running' AND lease_owner = ? AND engine = 'light' AND escalations < ?`,
		svcTime(now), id, owner, RunnerEscalateMax)
	if err != nil {
		return false, err
	}
	n, _ := res.RowsAffected()
	return n == 1, nil
}

// SetRunnerEngine moves a queued turn from one engine to the other; ok is
// false when it is no longer queued on from.
func (s *Store) SetRunnerEngine(id int64, from, to string, now time.Time) (bool, error) {
	if to != RunnerEngineFull && to != RunnerEngineLight {
		return false, errors.New("an engine is full or light")
	}
	cond := `engine <> 'light'`
	if from == RunnerEngineLight {
		cond = `engine = 'light'`
	}
	res, err := s.write.Exec(`UPDATE runner_tasks SET engine = ?, updated = ? WHERE id = ? AND state = 'queued' AND `+cond,
		to, svcTime(now), id)
	if err != nil {
		return false, err
	}
	n, _ := res.RowsAffected()
	return n == 1, nil
}

// FollowUpRunnerTask queues the next turn of an idle or failed conversation.
// placed is the pool the new turn waits in (aws · ack; "" keeps the row's);
// engine is how it runs (full · light; "" keeps the row's).
func (s *Store) FollowUpRunnerTask(id int64, principal, prompt, placed, engine string, now time.Time) (RunnerTask, error) {
	if placed == RunnerSiteACK {
		cur, err := s.RunnerTask(id)
		if err != nil {
			return RunnerTask{}, err
		}
		if err := runnerPoolAllows(placed, cur.Agent); err != nil {
			return RunnerTask{}, err
		}
	}
	tx, err := s.write.Begin()
	if err != nil {
		return RunnerTask{}, err
	}
	defer tx.Rollback()
	res, err := tx.Exec(`UPDATE runner_tasks SET state = 'queued', turn = turn + 1, prompt = ?, attempt = 0, cancel = 0,
		final = '', error_code = '', error = '', pass_id = '', deadline_at = '', started = '',
		finished = '', updated = ?,
		placed = CASE WHEN ? <> '' THEN ? ELSE placed END, placed_at = CASE WHEN ? <> '' THEN ? ELSE placed_at END,
		engine = CASE WHEN ? <> '' THEN ? ELSE engine END, escalations = 0
		WHERE id = ? AND principal = ? AND state IN ('idle', 'failed') AND (? <> 'ack' OR agent = 'codex')`,
		prompt, svcTime(now), placed, placed, placed, svcTime(now), engine, engine, id, principal, placed)
	if err != nil {
		return RunnerTask{}, err
	}
	if n, _ := res.RowsAffected(); n != 1 {
		return RunnerTask{}, ErrRunnerState
	}
	t, err := scanRunnerTask(tx.QueryRow(`SELECT `+runnerTaskCols+` FROM runner_tasks WHERE id = ?`, id))
	if err != nil {
		return RunnerTask{}, err
	}
	if err := addRunnerEvent(tx, id, t.Turn, "user", "message", prompt, now); err != nil {
		return RunnerTask{}, err
	}
	return t, tx.Commit()
}

// StopRunnerTask stops principal's conversation's current turn, as a pod's
// stop does (the conversation stays open): a running turn by flag (its runner
// hears it at its next heartbeat; the sweep ends it if it never does), a
// queued follow-up at once (back to idle, «stopped»), a first turn that never
// ran by cancelling the conversation. An idle or failed one is left as it is.
// The row as it is after comes back.
func (s *Store) StopRunnerTask(id int64, principal string, now time.Time) (RunnerTask, error) {
	if _, err := s.write.Exec(`UPDATE runner_tasks SET state = 'cancelled', finished = ?, updated = ?
		WHERE id = ? AND principal = ? AND state = 'queued' AND turn = 1`, svcTime(now), svcTime(now), id, principal); err != nil {
		return RunnerTask{}, err
	}
	if _, err := s.write.Exec(`UPDATE runner_tasks SET state = 'idle', error_code = 'stopped', finished = ?, updated = ?
		WHERE id = ? AND principal = ? AND state = 'queued' AND turn > 1`, svcTime(now), svcTime(now), id, principal); err != nil {
		return RunnerTask{}, err
	}
	if _, err := s.write.Exec(`UPDATE runner_tasks SET cancel = 1, updated = ? WHERE id = ? AND principal = ?
		AND state = 'running'`, svcTime(now), id, principal); err != nil {
		return RunnerTask{}, err
	}
	return s.RunnerTask(id)
}

// ExpireRunnerTask fails a queued turn no runner took (the hub's sweep).
func (s *Store) ExpireRunnerTask(id int64, now time.Time) (bool, error) {
	res, err := s.write.Exec(`UPDATE runner_tasks SET state = 'failed', error_code = 'queue_timeout',
		error = 'no runner took the turn', finished = ?, updated = ? WHERE id = ? AND state = 'queued'`,
		svcTime(now), svcTime(now), id)
	if err != nil {
		return false, err
	}
	n, _ := res.RowsAffected()
	return n == 1, nil
}

// DropRunnerArchives forgets every thread archive handed in before before
// (a follow-up after that starts a fresh thread). It returns how many.
func (s *Store) DropRunnerArchives(before time.Time) (int64, error) {
	res, err := s.write.Exec(`UPDATE runner_tasks SET archive = '', archive_at = '' WHERE archive <> '' AND archive_at < ?`,
		svcTime(before))
	if err != nil {
		return 0, err
	}
	return res.RowsAffected()
}

type execer interface {
	Exec(query string, args ...any) (sql.Result, error)
}

func addRunnerEvent(x execer, taskID int64, turn int, role, kind, text string, now time.Time) error {
	_, err := x.Exec(`INSERT INTO runner_task_events (task_id, turn, at, role, kind, text) VALUES (?, ?, ?, ?, ?, ?)`,
		taskID, turn, svcTime(now), role, kind, text)
	return err
}

// AddRunnerEvents appends lines to a conversation.
func (s *Store) AddRunnerEvents(evs []RunnerEvent, now time.Time) error {
	if len(evs) == 0 {
		return nil
	}
	tx, err := s.write.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	for _, e := range evs {
		if err := addRunnerEvent(tx, e.TaskID, e.Turn, e.Role, e.Kind, e.Text, now); err != nil {
			return err
		}
	}
	return tx.Commit()
}

// RunnerEvents is a conversation's last limit lines, oldest first, and
// whether there are more before them.
func (s *Store) RunnerEvents(taskID int64, limit int) ([]RunnerEvent, bool, error) {
	if limit <= 0 {
		limit = 50
	}
	rows, err := s.write.Query(`SELECT id, task_id, turn, at, role, kind, text FROM runner_task_events WHERE task_id = ?
		ORDER BY id DESC LIMIT `+strconv.Itoa(limit+1), taskID)
	if err != nil {
		return nil, false, err
	}
	defer rows.Close()
	var out []RunnerEvent
	for rows.Next() {
		var e RunnerEvent
		var at string
		if err := rows.Scan(&e.ID, &e.TaskID, &e.Turn, &at, &e.Role, &e.Kind, &e.Text); err != nil {
			return nil, false, err
		}
		if t := svcTimeRead(at); t != nil {
			e.At = *t
		}
		out = append(out, e)
	}
	if err := rows.Err(); err != nil {
		return nil, false, err
	}
	more := len(out) > limit
	if more {
		out = out[:limit]
	}
	for i, j := 0, len(out)-1; i < j; i, j = i+1, j-1 {
		out[i], out[j] = out[j], out[i]
	}
	return out, more, nil
}
