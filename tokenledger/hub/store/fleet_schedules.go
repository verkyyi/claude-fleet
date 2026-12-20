package store

import (
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"strconv"
	"time"

	"github.com/google/uuid"

	"github.com/verkyyi/claude-fleet/tokenledger/shared/schedule"
)

var ErrScheduleConflict = errors.New("schedule changed; reload before editing")
var ErrScheduleLimit = errors.New("schedule limit reached")

// The reasons admission refuses a run with ErrScheduleLimit. All four once
// answered the same words, so a deferred run could not say which held it.
const (
	ScheduleLimitRunning  = "running"  // this schedule already has a run going
	ScheduleLimitParallel = "parallel" // the owner's runs at once are all taken
	ScheduleLimitDaily    = "daily"    // the owner's starts for the day are spent
	ScheduleLimitInterval = "interval" // less than an hour since the last scheduled slot
	ScheduleLimitAttempts = "attempts" // an attempt past the retries a slot has
	ScheduleLimitTasks    = "tasks"    // registering it would pass the task / daily-slot limit
)

// ScheduleLimitError is ErrScheduleLimit with the reason: errors.Is(e,
// ErrScheduleLimit) still holds and Error() is still the same words, so a caller
// that only knows the old error reads it as before.
type ScheduleLimitError struct{ Reason string }

func (e *ScheduleLimitError) Error() string        { return ErrScheduleLimit.Error() }
func (e *ScheduleLimitError) Is(target error) bool { return target == ErrScheduleLimit }

func scheduleLimit(reason string) error { return &ScheduleLimitError{Reason: reason} }

// ScheduleLimitReason is the reason e carries, "" when it carries none.
func ScheduleLimitReason(e error) string {
	var le *ScheduleLimitError
	if errors.As(e, &le) {
		return le.Reason
	}
	return ""
}

type Schedule struct {
	Spec      schedule.Spec   `json:"spec"`
	Owner     string          `json:"-"`
	Endpoint  string          `json:"-"`
	Hostname  string          `json:"machine"`
	Login     string          `json:"login"`
	SyncState string          `json:"sync_state"`
	SyncNote  string          `json:"sync_note"`
	Observed  json.RawMessage `json:"observed"`
	Updated   int64           `json:"updated"`
	Created   int64           `json:"created"`
	// Slots is the daily slots this row holds toward its owner's limit, as
	// stored (0 when paused or deleted).
	Slots int `json:"-"`
}

const scheduleCols = `owner, endpoint, hostname, login, spec, sync_state, sync_note, observed, updated, created, slots`

func scanSchedule(row interface{ Scan(...any) error }) (Schedule, error) {
	var s Schedule
	var raw, observed string
	err := row.Scan(&s.Owner, &s.Endpoint, &s.Hostname, &s.Login, &raw, &s.SyncState, &s.SyncNote, &observed, &s.Updated, &s.Created, &s.Slots)
	if err == nil {
		err = json.Unmarshal([]byte(raw), &s.Spec)
		s.Observed = json.RawMessage(observed)
	}
	return s, err
}
func (s *Store) Schedule(owner, id string) (Schedule, error) {
	return scanSchedule(s.read.QueryRow(`SELECT `+scheduleCols+` FROM fleet_schedules WHERE owner=? AND id=?`, owner, id))
}
func (s *Store) Schedules(owner string) ([]Schedule, error) {
	rows, e := s.read.Query(`SELECT `+scheduleCols+` FROM fleet_schedules WHERE owner=? AND deleted=0 ORDER BY created,id`, owner)
	if e != nil {
		return nil, e
	}
	defer rows.Close()
	out := []Schedule{}
	for rows.Next() {
		r, e := scanSchedule(rows)
		if e != nil {
			return nil, e
		}
		out = append(out, r)
	}
	return out, rows.Err()
}

// Lock one principal in the transaction: SQLite and PostgreSQL both serialize
// concurrent registrations and admissions across all that person's machines.
func scheduleLock(tx *sql.Tx, owner string) error {
	if _, e := tx.Exec(`INSERT INTO fleet_schedule_owners(owner,revision) VALUES (?,0) ON CONFLICT(owner) DO NOTHING`, owner); e != nil {
		return e
	}
	_, e := tx.Exec(`UPDATE fleet_schedule_owners SET revision=revision+1 WHERE owner=?`, owner)
	return e
}

// SaveSchedule checks the owner against the default limits.
func (s *Store) SaveSchedule(owner, key, request string, next Schedule, expected int64, now time.Time) (Schedule, error) {
	return s.SaveScheduleWithin(DefaultScheduleLimits, owner, key, request, next, expected, now)
}

// SaveScheduleWithin is SaveSchedule against lim, the owner's limits
// (ScheduleOverrides.For): task count and daily slots across all their logins.
func (s *Store) SaveScheduleWithin(lim ScheduleLimits, owner, key, request string, next Schedule, expected int64, now time.Time) (Schedule, error) {
	slots, e := schedule.Validate(next.Spec)
	if e != nil {
		return Schedule{}, e
	}
	tx, e := s.write.Begin()
	if e != nil {
		return Schedule{}, e
	}
	defer tx.Rollback()
	if e = scheduleLock(tx, owner); e != nil {
		return Schedule{}, e
	}
	var previous, id string
	e = tx.QueryRow(`SELECT request,schedule_id FROM fleet_schedule_changes WHERE owner=? AND idem=?`, owner, key).Scan(&previous, &id)
	if e == nil {
		if request != previous {
			return Schedule{}, ErrScheduleConflict
		}
		out, e := scanSchedule(tx.QueryRow(`SELECT `+scheduleCols+` FROM fleet_schedules WHERE owner=? AND id=?`, owner, id))
		return out, e
	}
	if !errors.Is(e, sql.ErrNoRows) {
		return Schedule{}, e
	}
	old, e := scanSchedule(tx.QueryRow(`SELECT `+scheduleCols+` FROM fleet_schedules WHERE owner=? AND id=?`, owner, next.Spec.ID))
	if expected == 0 {
		if e == nil {
			return Schedule{}, ErrScheduleConflict
		}
		if !errors.Is(e, sql.ErrNoRows) {
			return Schedule{}, e
		}
		next.Created = now.Unix()
	} else {
		if e != nil {
			return Schedule{}, e
		}
		if old.Spec.Revision != expected || old.Spec.Deleted {
			return Schedule{}, ErrScheduleConflict
		}
		next.Endpoint, next.Hostname, next.Login, next.Created = old.Endpoint, old.Hostname, old.Login, old.Created
	}
	if next.Spec.Revision != expected+1 {
		return Schedule{}, ErrScheduleConflict
	}
	var count, total int
	e = tx.QueryRow(`SELECT COUNT(*),COALESCE(SUM(slots),0) FROM fleet_schedules WHERE owner=? AND deleted=0 AND id<>?`, owner, next.Spec.ID).Scan(&count, &total)
	if e != nil {
		return Schedule{}, e
	}
	if !next.Spec.Enabled || next.Spec.Deleted {
		slots = 0
	}
	if !next.Spec.Deleted && (count >= lim.Tasks || total+slots > lim.DailySlots) {
		return Schedule{}, scheduleLimit(ScheduleLimitTasks)
	}
	raw, _ := json.Marshal(next.Spec)
	deleted := 0
	if next.Spec.Deleted {
		deleted = 1
	}
	_, e = tx.Exec(`INSERT INTO fleet_schedules(id,owner,endpoint,hostname,login,revision,spec,slots,deleted,sync_state,sync_note,observed,updated,created)
 VALUES (?,?,?,?,?,?,?,?,?,'pending','','{}',?,?) ON CONFLICT(id) DO UPDATE SET revision=excluded.revision,spec=excluded.spec,slots=excluded.slots,deleted=excluded.deleted,sync_state='pending',sync_note='',updated=excluded.updated`,
		next.Spec.ID, owner, next.Endpoint, next.Hostname, next.Login, next.Spec.Revision, string(raw), slots, deleted, now.Unix(), next.Created)
	if e != nil {
		return Schedule{}, e
	}
	_, e = tx.Exec(`INSERT INTO fleet_schedule_changes(owner,idem,request,schedule_id) VALUES (?,?,?,?)`, owner, key, request, next.Spec.ID)
	if e != nil {
		return Schedule{}, e
	}
	if e = tx.Commit(); e != nil {
		return Schedule{}, e
	}
	return s.Schedule(owner, next.Spec.ID)
}
func (s *Store) PendingSchedules() ([]Schedule, error) {
	rows, e := s.read.Query(`SELECT ` + scheduleCols + ` FROM fleet_schedules WHERE sync_state='pending' ORDER BY last_install,id LIMIT 50`)
	if e != nil {
		return nil, e
	}
	defer rows.Close()
	out := []Schedule{}
	for rows.Next() {
		r, e := scanSchedule(rows)
		if e != nil {
			return nil, e
		}
		out = append(out, r)
	}
	return out, rows.Err()
}
func (s *Store) BindSchedule(r Schedule, endpoint, host, login string) error {
	_, e := s.write.Exec(`UPDATE fleet_schedules SET endpoint=?,hostname=?,login=? WHERE id=? AND owner=? AND endpoint='' AND revision=?`, endpoint, host, login, r.Spec.ID, r.Owner, r.Spec.Revision)
	return e
}

// RebindSchedule moves a schedule from one link of its (host, login) to
// another — only from the link it is on now, never to another machine or login.
func (s *Store) RebindSchedule(r Schedule, from, to string) error {
	res, e := s.write.Exec(`UPDATE fleet_schedules SET endpoint=? WHERE id=? AND owner=? AND endpoint=? AND hostname=? AND login=? AND revision=?`,
		to, r.Spec.ID, r.Owner, from, r.Hostname, r.Login, r.Spec.Revision)
	if e != nil {
		return e
	}
	if n, _ := res.RowsAffected(); n != 1 {
		return sql.ErrNoRows
	}
	return nil
}
func (s *Store) ScheduleSynced(r Schedule, state, note, observed string) error {
	if observed == "" {
		observed = "{}"
	}
	_, e := s.write.Exec(`UPDATE fleet_schedules SET sync_state=?,sync_note=?,observed=?,last_install=? WHERE owner=? AND id=? AND revision=?`, state, note, observed, time.Now().Unix(), r.Owner, r.Spec.ID, r.Spec.Revision)
	return e
}

type ScheduleRun struct {
	ID         string          `json:"id"`
	ScheduleID string          `json:"schedule_id"`
	Owner      string          `json:"-"`
	Endpoint   string          `json:"-"`
	Revision   int64           `json:"revision"`
	Slot       string          `json:"slot"`
	Attempt    int             `json:"attempt"`
	Day        string          `json:"day"`
	State      string          `json:"state"`
	Started    int64           `json:"started"`
	Ended      int64           `json:"ended"`
	Summary    string          `json:"summary"`
	Error      string          `json:"error"`
	SessionID  string          `json:"session_id"`
	Delivery   json.RawMessage `json:"delivery"`
}

const scheduleRunCols = `id,schedule_id,owner,endpoint,revision,slot,attempt,day,state,started,ended,summary,error,session_id,delivery`

func scanScheduleRun(row interface{ Scan(...any) error }) (ScheduleRun, error) {
	var r ScheduleRun
	var d string
	e := row.Scan(&r.ID, &r.ScheduleID, &r.Owner, &r.Endpoint, &r.Revision, &r.Slot, &r.Attempt, &r.Day, &r.State, &r.Started, &r.Ended, &r.Summary, &r.Error, &r.SessionID, &d)
	r.Delivery = json.RawMessage(d)
	return r, e
}
func (s *Store) ScheduleRuns(owner, id string) ([]ScheduleRun, error) {
	rows, e := s.read.Query(`SELECT `+scheduleRunCols+` FROM fleet_schedule_runs WHERE owner=? AND schedule_id=? AND started>=? ORDER BY started DESC,id DESC LIMIT 60`, owner, id, time.Now().Add(-30*24*time.Hour).Unix())
	if e != nil {
		return nil, e
	}
	defer rows.Close()
	out := []ScheduleRun{}
	for rows.Next() {
		r, e := scanScheduleRun(rows)
		if e != nil {
			return nil, e
		}
		out = append(out, r)
	}
	return out, rows.Err()
}
func (s *Store) ScheduleRun(owner, id string) (ScheduleRun, error) {
	return scanScheduleRun(s.read.QueryRow(`SELECT `+scheduleRunCols+` FROM fleet_schedule_runs WHERE owner=? AND id=?`, owner, id))
}
func (s *Store) ScheduleManual(owner, id, run string, now time.Time) error {
	_, e := s.write.Exec(`INSERT INTO fleet_schedule_manual(id,schedule_id,owner,created) VALUES (?,?,?,?) ON CONFLICT(id) DO NOTHING`, run, id, owner, now.Unix())
	if e != nil {
		return e
	}
	var savedOwner, savedID string
	if e = s.read.QueryRow(`SELECT owner,schedule_id FROM fleet_schedule_manual WHERE id=?`, run).Scan(&savedOwner, &savedID); e != nil {
		return e
	}
	if savedOwner != owner || savedID != id {
		return ErrScheduleConflict
	}
	return nil
}

// Admission is a persisted spend reservation, not a timer. Only the existing
// daemon asks when it has a due slot. Replaying an admitted attempt cannot spend
// twice or release another run's concurrency slot.
func (s *Store) AdmitSchedule(owner, endpoint, id, slot string, revision int64, attempt int, manual bool, now time.Time) (ScheduleRun, error) {
	return s.AdmitScheduleWithin(DefaultScheduleLimits, owner, endpoint, id, slot, revision, attempt, manual, now)
}

// AdmitScheduleWithin is AdmitSchedule against lim's daily starts and its runs
// at once (one by default); one run at a time for a schedule and the hourly
// minimum are the same for every owner.
func (s *Store) AdmitScheduleWithin(lim ScheduleLimits, owner, endpoint, id, slot string, revision int64, attempt int, manual bool, now time.Time) (ScheduleRun, error) {
	tx, e := s.write.Begin()
	if e != nil {
		return ScheduleRun{}, e
	}
	defer tx.Rollback()
	if e = scheduleLock(tx, owner); e != nil {
		return ScheduleRun{}, e
	}
	spec, e := scanSchedule(tx.QueryRow(`SELECT `+scheduleCols+` FROM fleet_schedules WHERE owner=? AND id=? AND endpoint=?`, owner, id, endpoint))
	if e != nil {
		return ScheduleRun{}, e
	}
	rid := fmt.Sprintf("%s-%s-%d", id, slot, attempt)
	prev, e := scanScheduleRun(tx.QueryRow(`SELECT `+scheduleRunCols+` FROM fleet_schedule_runs WHERE id=? AND owner=?`, rid, owner))
	if e == nil {
		return prev, nil
	}
	if !errors.Is(e, sql.ErrNoRows) {
		return ScheduleRun{}, e
	}
	if spec.Spec.Deleted || spec.Spec.Revision != revision || spec.SyncState != "synced" || (!spec.Spec.Enabled && !manual) {
		return ScheduleRun{}, ErrScheduleConflict
	}
	if attempt < 1 || attempt > 3 {
		return ScheduleRun{}, scheduleLimit(ScheduleLimitAttempts)
	}
	if manual {
		var one int
		e = tx.QueryRow(`SELECT 1 FROM fleet_schedule_manual WHERE id=? AND owner=? AND schedule_id=?`, slot, owner, id).Scan(&one)
		if e != nil {
			return ScheduleRun{}, e
		}
	}
	if attempt > 1 {
		var state string
		e = tx.QueryRow(`SELECT state FROM fleet_schedule_runs WHERE schedule_id=? AND slot=? AND attempt=?`, id, slot, attempt-1).Scan(&state)
		if e != nil || state != "failed" {
			return ScheduleRun{}, ErrScheduleConflict
		}
	}
	loc, _ := time.LoadLocation("Asia/Shanghai")
	day := now.In(loc).Format("2006-01-02")
	var count, running, same int
	e = tx.QueryRow(`SELECT COUNT(*),COALESCE(SUM(CASE WHEN state='running' THEN 1 ELSE 0 END),0),COALESCE(SUM(CASE WHEN state='running' AND schedule_id=? THEN 1 ELSE 0 END),0) FROM fleet_schedule_runs WHERE owner=? AND (day=? OR state='running')`, id, owner, day).Scan(&count, &running, &same)
	if e != nil {
		return ScheduleRun{}, e
	}
	switch {
	case same > 0:
		return ScheduleRun{}, scheduleLimit(ScheduleLimitRunning)
	case running >= lim.MaxRunning():
		return ScheduleRun{}, scheduleLimit(ScheduleLimitParallel)
	case count >= lim.DailyStarts:
		return ScheduleRun{}, scheduleLimit(ScheduleLimitDaily)
	}
	if attempt == 1 && !manual {
		if e = scheduleIntervalHeld(tx, id, slot, now); e != nil {
			return ScheduleRun{}, e
		}
	}
	// Same UUID5 as fleet_schedule_run.py; admission persists it before launch.
	sessionID := uuid.NewSHA1(uuid.NameSpaceURL, []byte(fmt.Sprintf("%s:%s:%d", id, slot, attempt))).String()
	zone, _ := time.LoadLocation(spec.Spec.Timezone)
	// The same words the node names the session's window (fleet_schedule_run.py
	// run_title): the schedule's name, the day, and the attempt past the first.
	title := spec.Spec.Name + " " + now.In(zone).Format("01-02")
	if attempt > 1 {
		title += fmt.Sprintf(" #%d", attempt)
	}
	snapshot := map[string]any{"consent": spec.Spec.Delivery, "consent_at": spec.Updated, "session_title": title}
	if spec.Spec.Profile != "" {
		snapshot["profile"] = spec.Spec.Profile
	}
	consent, _ := json.Marshal(snapshot)
	_, e = tx.Exec(`INSERT INTO fleet_schedule_runs(id,schedule_id,owner,endpoint,revision,slot,attempt,day,state,started,session_id,delivery) VALUES (?,?,?,?,?,?,?,?,'running',?,?,?)`, rid, id, owner, endpoint, revision, slot, attempt, day, now.Unix(), sessionID, string(consent))
	if e != nil {
		return ScheduleRun{}, e
	}
	if e = tx.Commit(); e != nil {
		return ScheduleRun{}, e
	}
	return s.ScheduleRun(owner, rid)
}

// scheduleIntervalHeld is the hourly minimum between a schedule's scheduled
// runs. A run-now (a manual-… slot) is not one of them: it neither counts
// toward the minimum nor is held by it. A scheduled slot is the occurrence's
// epoch (the node's slot_t, already held to the cron by schedule.DueSlot), and
// two adjacent occurrences are measured by when each was DUE — never by when
// one started — so a slot that started late (held by a running run, say) does
// not push every later slot back by the same delay. A slot that is not an
// epoch (an older node) keeps the old measure: the last scheduled start.
func scheduleIntervalHeld(tx *sql.Tx, id, slot string, now time.Time) error {
	if due, err := strconv.ParseInt(slot, 10, 64); err == nil && due > 0 {
		// the slots are read and parsed here, not CAST in SQL: SQLite and
		// Postgres agree on LIKE, not on GLOB or a failed cast
		rows, e := tx.Query(`SELECT slot FROM fleet_schedule_runs WHERE schedule_id=? AND attempt=1 AND slot NOT LIKE 'manual-%'`, id)
		if e != nil {
			return e
		}
		var last int64
		for rows.Next() {
			var v string
			if e = rows.Scan(&v); e != nil {
				rows.Close()
				return e
			}
			if n, err := strconv.ParseInt(v, 10, 64); err == nil && n > last {
				last = n
			}
		}
		rows.Close()
		if e = rows.Err(); e != nil {
			return e
		}
		if last > 0 && due-last < 3600 {
			return scheduleLimit(ScheduleLimitInterval)
		}
		return nil
	}
	var last int64
	e := tx.QueryRow(`SELECT COALESCE(MAX(started),0) FROM fleet_schedule_runs WHERE schedule_id=? AND attempt=1 AND slot NOT LIKE 'manual-%'`, id).Scan(&last)
	if e != nil {
		return e
	}
	if last > 0 && now.Unix()-last < 3600 {
		return scheduleLimit(ScheduleLimitInterval)
	}
	return nil
}

func (s *Store) FinishSchedule(owner, endpoint, id, state, summary, why, session string, now time.Time) (ScheduleRun, error) {
	if state != "succeeded" && state != "failed" {
		return ScheduleRun{}, ErrScheduleConflict
	}
	if state == "succeeded" && summary == "" {
		return ScheduleRun{}, errors.New("completed run requires a final answer")
	}
	_, e := s.write.Exec(`UPDATE fleet_schedule_runs SET state=?,summary=?,error=?,session_id=CASE WHEN session_id='' THEN ? ELSE session_id END,ended=? WHERE owner=? AND endpoint=? AND id=? AND state='running'`, state, summary, why, session, now.Unix(), owner, endpoint, id)
	if e != nil {
		return ScheduleRun{}, e
	}
	r, e := s.ScheduleRun(owner, id)
	if e != nil {
		return r, e
	}
	if r.Endpoint != endpoint || r.State != state || r.Summary != summary || r.Error != why {
		return r, ErrScheduleConflict
	}
	return r, nil
}

func (s *Store) ScheduleDelivery(owner, id string, d json.RawMessage) error {
	_, e := s.write.Exec(`UPDATE fleet_schedule_runs SET delivery=? WHERE owner=? AND id=?`, string(d), owner, id)
	return e
}
func (s *Store) SchedulePage(owner, id string) (string, string, error) {
	var page, url string
	e := s.read.QueryRow(`SELECT proposal_id,url FROM fleet_schedule_pages WHERE owner=? AND schedule_id=?`, owner, id).Scan(&page, &url)
	if errors.Is(e, sql.ErrNoRows) {
		return "", "", nil
	}
	return page, url, e
}
func (s *Store) SaveSchedulePage(owner, id, page, url string) error {
	_, e := s.write.Exec(`INSERT INTO fleet_schedule_pages(schedule_id,owner,proposal_id,url) VALUES (?,?,?,?) ON CONFLICT(schedule_id) DO UPDATE SET proposal_id=excluded.proposal_id,url=excluded.url`, id, owner, page, url)
	return e
}
func (s *Store) ScheduleUnread(owner string) ([]ScheduleRun, error) {
	rows, e := s.read.Query(`SELECT `+scheduleRunCols+` FROM fleet_schedule_runs WHERE owner=? AND notified=0 AND state<>'running' AND started>=? ORDER BY started DESC LIMIT 30`, owner, time.Now().Add(-30*24*time.Hour).Unix())
	if e != nil {
		return nil, e
	}
	defer rows.Close()
	out := []ScheduleRun{}
	for rows.Next() {
		r, e := scanScheduleRun(rows)
		if e != nil {
			return nil, e
		}
		out = append(out, r)
	}
	return out, rows.Err()
}
func (s *Store) ScheduleRead(owner, id string) error {
	_, e := s.write.Exec(`UPDATE fleet_schedule_runs SET notified=1 WHERE owner=? AND schedule_id=?`, owner, id)
	return e
}

// Outbox recovery after a finish committed but its response/notification did not.
func (s *Store) ScheduleUnqueued() ([]ScheduleRun, error) {
	rows, e := s.read.Query(`SELECT ` + scheduleRunCols + ` FROM fleet_schedule_runs WHERE state<>'running' AND delivery_queued=0 ORDER BY started LIMIT 50`)
	if e != nil {
		return nil, e
	}
	defer rows.Close()
	out := []ScheduleRun{}
	for rows.Next() {
		r, e := scanScheduleRun(rows)
		if e != nil {
			return nil, e
		}
		out = append(out, r)
	}
	return out, rows.Err()
}
func (s *Store) ScheduleQueued(owner, id string) error {
	_, e := s.write.Exec(`UPDATE fleet_schedule_runs SET delivery_queued=1 WHERE owner=? AND id=?`, owner, id)
	return e
}
func (s *Store) PruneScheduleRuns(now time.Time) error {
	cutoff := now.Add(-30 * 24 * time.Hour).Unix()
	if _, e := s.write.Exec(`DELETE FROM fleet_schedule_runs WHERE state<>'running' AND started<?`, cutoff); e != nil {
		return e
	}
	if _, e := s.write.Exec(`DELETE FROM fleet_schedule_manual WHERE created<?`, cutoff); e != nil {
		return e
	}
	return s.pruneRuntime(time.Unix(cutoff, 0))
}

// RecentScheduleRuns is owner's runs within the result retention period, newest
// first, conclusions left out — what the session list needs to recognise a run
// whose session it never learned (task PV5W).
func (s *Store) RecentScheduleRuns(owner string) ([]ScheduleRun, error) {
	rows, e := s.read.Query(`SELECT `+scheduleRunCols+` FROM fleet_schedule_runs WHERE owner=? AND started>=? ORDER BY started DESC,id DESC`, owner, time.Now().Add(-30*24*time.Hour).Unix())
	if e != nil {
		return nil, e
	}
	defer rows.Close()
	out := []ScheduleRun{}
	for rows.Next() {
		r, e := scanScheduleRun(rows)
		if e != nil {
			return nil, e
		}
		r.Summary = ""
		out = append(out, r)
	}
	return out, rows.Err()
}

// ScheduleSession carries only list metadata, never every run's full conclusion.
type ScheduleSession struct {
	ID         string `json:"id"`
	ScheduleID string `json:"schedule_id"`
	SessionID  string `json:"session_id"`
	Title      string `json:"title"`
	Endpoint   string `json:"-"`
}

// ScheduleSessions is owner-scoped provenance for the existing conversation list.
// Deleted schedules retain associations for the result retention period.
func (s *Store) ScheduleSessions(owner string) (map[string]ScheduleSession, error) {
	rows, err := s.read.Query(`SELECT id,schedule_id,session_id,endpoint,delivery FROM fleet_schedule_runs WHERE owner=? AND session_id<>'' AND started>=?`, owner, time.Now().Add(-30*24*time.Hour).Unix())
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := map[string]ScheduleSession{}
	for rows.Next() {
		var r ScheduleSession
		var delivery string
		if err := rows.Scan(&r.ID, &r.ScheduleID, &r.SessionID, &r.Endpoint, &delivery); err != nil {
			return nil, err
		}
		var snapshot struct {
			Title string `json:"session_title"`
		}
		_ = json.Unmarshal([]byte(delivery), &snapshot)
		r.Title = snapshot.Title
		out[r.SessionID] = r
	}
	return out, rows.Err()
}
