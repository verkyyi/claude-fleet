package store

import (
	"database/sql"
	"encoding/json"
)

// What the hub's own scheduler needs for schedules that run on the shared task
// runner (docs/dev/TASK-RUNNER.md «Schedules»): a schedule bound to the runner's
// endpoint is due-checked by the hub, its runs are runner tasks.

// MoveSchedule moves r from endpoint from to (to, host, login) and sets its
// sync state — only from the endpoint it is on now and at its revision, so an
// edit or another move in between wins (sql.ErrNoRows).
func (s *Store) MoveSchedule(r Schedule, from, to, host, login, state string) error {
	res, e := s.write.Exec(`UPDATE fleet_schedules SET endpoint=?,hostname=?,login=?,sync_state=?,sync_note='' WHERE id=? AND owner=? AND endpoint=? AND revision=?`,
		to, host, login, state, r.Spec.ID, r.Owner, from, r.Spec.Revision)
	if e != nil {
		return e
	}
	if n, _ := res.RowsAffected(); n != 1 {
		return sql.ErrNoRows
	}
	return nil
}

// SchedulesOn is every live schedule bound to endpoint, any owner's.
func (s *Store) SchedulesOn(endpoint string) ([]Schedule, error) {
	rows, e := s.read.Query(`SELECT `+scheduleCols+` FROM fleet_schedules WHERE endpoint=? AND deleted=0 ORDER BY owner,id`, endpoint)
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

// ScheduleRunsRunningOn is every run admitted on endpoint that has not ended.
func (s *Store) ScheduleRunsRunningOn(endpoint string) ([]ScheduleRun, error) {
	rows, e := s.read.Query(`SELECT `+scheduleRunCols+` FROM fleet_schedule_runs WHERE endpoint=? AND state='running' ORDER BY started,id`, endpoint)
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

// SetScheduleRunSession names the conversation a running run is (a runner
// task's rt<n>), in place of the one admission minted.
func (s *Store) SetScheduleRunSession(owner, id, session string) error {
	_, e := s.write.Exec(`UPDATE fleet_schedule_runs SET session_id=? WHERE owner=? AND id=? AND state='running'`, session, owner, id)
	return e
}

// RunnerTaskByIdem is principal's runner task opened under idem; sql.ErrNoRows
// when there is none.
func (s *Store) RunnerTaskByIdem(principal, idem string) (RunnerTask, error) {
	return scanRunnerTask(s.write.QueryRow(`SELECT `+runnerTaskCols+` FROM runner_tasks WHERE principal = ? AND idem_key = ?`, principal, idem))
}

// SessionTitle is the conversation title admission wrote for the run ("" when
// none).
func (r ScheduleRun) SessionTitle() string {
	var snapshot struct {
		Title string `json:"session_title"`
	}
	_ = json.Unmarshal(r.Delivery, &snapshot)
	return snapshot.Title
}
