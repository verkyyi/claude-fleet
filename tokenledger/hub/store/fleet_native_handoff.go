package store

import (
	"database/sql"
	"errors"
	"strings"
	"time"
)

// NativeHandoff binds one reviewed cold task to a single new process. The
// record contains no user input, authentication data or subscription choice.
// The UI owner and registered node perform separate actions. No history row,
// dispatch, scheduling policy or task outcome is changed here.
type NativeHandoff struct {
	Owner, Endpoint, Task, Attempt, Worker, Native, Run, Workspace, Provider string
	Generation                                                               int64
	Seq                                                                      int
}

var ErrHandoffChanged = errors.New("native handoff no longer current")

const NativeHandoffKey = "fleet.native_handoff_id"
const NativeClaudeHandoffKey = "fleet.native_claude_handoff_id"

// SelectNativeHandoff admits one ID only if the selector is still off.
// A separate administrator may have saved a different task since review.
func (s *Store) SelectNativeHandoff(id string, at time.Time) error {
	return s.selectNativeHandoff(NativeHandoffKey, id, at)
}

func (s *Store) SelectNativeClaudeHandoff(id string, at time.Time) error {
	return s.selectNativeHandoff(NativeClaudeHandoffKey, id, at)
}

func (s *Store) selectNativeHandoff(key, id string, at time.Time) error {
	if !IsFleetID(id) {
		return ErrHandoffChanged
	}
	res, err := s.write.Exec(`INSERT INTO fleet_settings (key, value, updated) VALUES (?, ?, ?)
		ON CONFLICT(key) DO UPDATE SET value = excluded.value, updated = excluded.updated
		WHERE fleet_settings.value = 'off'`, key, id, at.UTC().Format(rfc))
	if err != nil {
		return err
	}
	if n, err := res.RowsAffected(); err != nil || n != 1 {
		return ErrHandoffChanged
	}
	s.settingWritten(key)
	s.settingsChanged()
	s.identityMoved()
	return nil
}

func (s *Store) ensureNativeHandoffs() error {
	_, err := s.write.Exec(s.d.ddl(`CREATE TABLE IF NOT EXISTS fleet_native_handoffs (
 owner TEXT NOT NULL, task TEXT NOT NULL, endpoint TEXT NOT NULL, attempt TEXT NOT NULL,
 generation INTEGER NOT NULL, worker TEXT NOT NULL, native TEXT NOT NULL, seq INTEGER NOT NULL,
 run TEXT NOT NULL, workspace TEXT NOT NULL, state TEXT NOT NULL, expires INTEGER NOT NULL, updated INTEGER NOT NULL,
 session_ref TEXT NOT NULL DEFAULT '', ended INTEGER NOT NULL DEFAULT 0, claimed_at INTEGER NOT NULL DEFAULT 0,
 PRIMARY KEY(owner,task), UNIQUE(run));
 CREATE UNIQUE INDEX IF NOT EXISTS fleet_native_executing
 ON fleet_native_handoffs(endpoint,native) WHERE state IN ('admitting','claimed')`))
	if err != nil {
		return err
	}
	// Earlier releases only issued Codex handoffs.
	return s.addColumn("fleet_native_handoffs", "provider", "TEXT NOT NULL DEFAULT 'codex'")
}

// RequestNativeHandoff records a fresh challenge from an authenticated, assigned
// node. A stale approval can never be carried over to a replacement run.
func (s *Store) RequestNativeHandoff(a NativeHandoff, now time.Time) error {
	if (a.Provider != "codex" && a.Provider != "claude") || a.Owner == "" || a.Endpoint == "" || a.Task == "" || a.Attempt == "" || a.Generation < 1 || a.Seq <= 0 ||
		a.Worker == "" || a.Workspace == "" || !IsFleetID(a.Native) || !IsFleetID(a.Run) {
		return ErrHandoffChanged
	}
	tx, err := s.write.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	res, err := tx.Exec(`INSERT INTO fleet_native_handoffs(owner,task,endpoint,attempt,generation,worker,native,seq,run,workspace,state,expires,updated,provider)
 VALUES(?,?,?,?,?,?,?,?,?,?,'requested',?,?,?)
 ON CONFLICT(owner,task) DO UPDATE SET endpoint=excluded.endpoint,attempt=excluded.attempt,generation=excluded.generation,
 worker=excluded.worker,native=excluded.native,seq=excluded.seq,run=excluded.run,workspace=excluded.workspace,provider=excluded.provider,state='requested',session_ref='',ended=0,claimed_at=0,expires=excluded.expires,updated=excluded.updated
 WHERE fleet_native_handoffs.run <> excluded.run AND (fleet_native_handoffs.state IN ('released','declined') OR
 (fleet_native_handoffs.state IN ('requested','approved') AND fleet_native_handoffs.expires<=excluded.updated))`,
		a.Owner, a.Task, a.Endpoint, a.Attempt, a.Generation, a.Worker, a.Native, a.Seq, a.Run, a.Workspace, now.Add(10*time.Minute).Unix(), now.Unix(), a.Provider)
	if err != nil {
		return err
	}
	if n, err := res.RowsAffected(); err != nil || n != 1 {
		return ErrHandoffChanged
	}
	return commitHandoff(tx, a, "requested", now)
}

func commitHandoff(tx *sql.Tx, a NativeHandoff, state string, now time.Time) error {
	fleet, _, _ := strings.Cut(a.Worker, "/")
	if _, err := tx.Exec(`INSERT INTO fleet_audit (actor,worker_id,worker_key,action,fleet_id,outcome,operation_id,created)
 VALUES(?,?,?,?,?,?,?,?)`, a.Owner, a.Worker, "", "native_handoff", fleet, state+" "+a.Task, a.Run, now.UTC().Format(rfc)); err != nil {
		return err
	}
	return tx.Commit()
}

func (s *Store) NativeHandoffState(a NativeHandoff) (string, int64, error) {
	var state string
	var deadline int64
	err := s.read.QueryRow(`SELECT state, expires FROM fleet_native_handoffs WHERE owner=? AND task=? AND endpoint=? AND attempt=? AND generation=?
 AND worker=? AND native=? AND seq=? AND run=? AND workspace=? AND provider=?`, a.Owner, a.Task, a.Endpoint, a.Attempt, a.Generation, a.Worker, a.Native, a.Seq, a.Run, a.Workspace, a.Provider).Scan(&state, &deadline)
	return state, deadline, err
}

// A run identifier is just a locator. Use the signed-in person to look it up,
// then revalidate the current task, machine and provider before displaying it.
func (s *Store) NativeHandoffForOwner(owner, run string) (NativeHandoff, error) {
	var a NativeHandoff
	err := s.read.QueryRow(`SELECT owner,task,endpoint,attempt,generation,worker,native,seq,run,workspace,provider
 FROM fleet_native_handoffs WHERE owner=? AND run=?`, owner, run).Scan(&a.Owner, &a.Task, &a.Endpoint,
		&a.Attempt, &a.Generation, &a.Worker, &a.Native, &a.Seq, &a.Run, &a.Workspace, &a.Provider)
	return a, err
}

// NativeUsageWindow bounds a usage check to the exact recorded execution.
// The ledger has second precision. Discard a launch-second race with the old
// session by excluding that second. Nothing is inferred from the absence of usage.
func (s *Store) NativeUsageWindow(a NativeHandoff, now time.Time) (time.Time, time.Time, error) {
	var start, last, deadline int64
	var state string
	if err := s.read.QueryRow(`SELECT claimed_at, updated, expires, state FROM fleet_native_handoffs
 WHERE owner=? AND endpoint=? AND worker=? AND run=? AND native=? AND provider=?`, a.Owner, a.Endpoint, a.Worker, a.Run, a.Native, a.Provider).Scan(&start, &last, &deadline, &state); err != nil || start <= 0 || (state != "claimed" && state != "released") {
		return time.Time{}, time.Time{}, ErrHandoffChanged
	}
	stop := now.Unix() + 1
	if state == "released" {
		stop = last
	}
	stop = min(stop, deadline)
	if stop < start || stop-start > 86400 {
		return time.Time{}, time.Time{}, ErrHandoffChanged
	}
	return time.Unix(start+1, 0), time.Unix(stop, 0), nil
}

// Compare-and-set for the exact reviewed identity. The owner can only
// approve/decline while pending. A claim is single-use. An expired timer
// is never evidence that a process exited.
func (s *Store) AdvanceNativeHandoff(a NativeHandoff, next string, now time.Time) error {
	return s.advanceHandoff(a, next, "", time.Time{}, now, false)
}

// ReviewSignedNativeHandoff preserves the same one-time state transition as
// the owner page and records its origin in the very same transaction.
func (s *Store) ReviewSignedNativeHandoff(a NativeHandoff, next string, now time.Time) error {
	if next != "approved" && next != "declined" {
		return ErrHandoffChanged
	}
	return s.advanceHandoff(a, next, "", time.Time{}, now, true)
}

// ClaimNativeHandoff records the execution reference and actual deadline. The server
// has to see a revocation of that exact record before accepting a clean exit.
func (s *Store) ClaimNativeHandoff(a NativeHandoff, ref string, deadline, now time.Time) error {
	return s.advanceHandoff(a, "claimed", ref, deadline, now, false)
}

// NoteNativeRevocation records a successful end-of-session notice from the
// credential service. It never queries credential tables. Other sessions,
// earlier runs and other devices cannot satisfy this exit condition.
func (s *Store) NoteNativeRevocation(owner, endpoint, worker, ref string) error {
	if owner == "" || endpoint == "" || worker == "" || ref == "" {
		return ErrHandoffChanged
	}
	res, err := s.write.Exec(`UPDATE fleet_native_handoffs SET ended=1
 WHERE owner=? AND endpoint=? AND worker=? AND session_ref=? AND provider='codex' AND state='claimed'`, owner, endpoint, worker, ref)
	if err != nil {
		return err
	}
	if n, err := res.RowsAffected(); err != nil || n != 1 {
		return ErrHandoffChanged
	}
	return nil
}

func (s *Store) advanceHandoff(a NativeHandoff, next, ref string, deadline, now time.Time, signedReview bool) error {
	from := ""
	until := now
	switch next {
	case "approved":
		from = "requested"
		until = now.Add(2 * time.Minute)
	case "declined":
		from = "requested"
	case "admitting":
		if a.Provider != "codex" {
			return ErrHandoffChanged
		}
		from = "approved"
		until = now.Add(2 * time.Minute)
	case "claimed":
		if a.Provider != "codex" || ref == "" || deadline.Unix() <= now.Unix() {
			return ErrHandoffChanged
		}
		from = "admitting"
		until = deadline
	case "released":
		if a.Provider != "codex" {
			return ErrHandoffChanged
		}
		from = "claimed"
	default:
		return ErrHandoffChanged
	}
	tx, err := s.write.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	res, err := tx.Exec(`UPDATE fleet_native_handoffs SET state=?,updated=?,expires=CASE WHEN ?='released' THEN expires ELSE ? END,session_ref=?,
 claimed_at=CASE WHEN ?='claimed' THEN ? ELSE claimed_at END
 WHERE owner=? AND task=? AND endpoint=? AND attempt=? AND generation=? AND worker=? AND native=? AND seq=? AND run=? AND workspace=? AND provider=?
 AND state=? AND (expires>? OR state='claimed') AND updated<=?
 AND (state<>'claimed' OR (ended=1 AND session_ref<>''))`,
		next, now.Unix(), next, until.Unix(), ref, next, now.Unix(), a.Owner, a.Task, a.Endpoint, a.Attempt, a.Generation, a.Worker, a.Native, a.Seq, a.Run, a.Workspace, a.Provider, from, now.Unix(), now.Unix())
	if err != nil {
		return err
	}
	if n, err := res.RowsAffected(); err != nil || n != 1 {
		return ErrHandoffChanged
	}
	if signedReview {
		if _, err := tx.Exec(`INSERT INTO hub_audit (created,actor,action,target,outcome,detail)
 VALUES(?,?,?,?,?,?)`, now.UTC().Format(rfc), a.Owner, "fleet.native_signed_review", a.Task, next, a.Provider+" "+a.Run); err != nil {
			return err
		}
	}
	return commitHandoff(tx, a, next, now)
}

// ClaimClaudeExecution atomically consumes an owner approval. The authorization
// is a database record on the Hub. No vendor login or transferable token is issued.
func (s *Store) ClaimClaudeExecution(a NativeHandoff, now, until time.Time) error {
	if !until.After(now) || until.Sub(now) > 4*time.Hour {
		return ErrHandoffChanged
	}
	return s.claudeExecution(a, "approved", "claimed", now, until)
}

// EndClaudeExecution only acknowledges the original node's handback. Expiry
// cannot serve as a process exit. A claimed row holds the exclusive slot until then.
func (s *Store) EndClaudeExecution(a NativeHandoff, now time.Time) error {
	return s.claudeExecution(a, "claimed", "released", now, now)
}

func (s *Store) claudeExecution(a NativeHandoff, from, to string, now, until time.Time) error {
	if a.Provider != "claude" {
		return ErrHandoffChanged
	}
	tx, err := s.write.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	_, fid, ok := strings.Cut(a.Worker, "/")
	if !ok || !IsFleetID(fid) {
		return ErrHandoffChanged
	}
	res, err := tx.Exec(`UPDATE fleet_native_handoffs SET state=?,updated=?,
 claimed_at=CASE WHEN state='approved' THEN ? ELSE claimed_at END,
 expires=CASE WHEN state='approved' THEN ? ELSE expires END,
 ended=CASE WHEN state='claimed' THEN 1 ELSE 0 END
 WHERE provider='claude' AND owner=? AND task=? AND endpoint=? AND attempt=? AND generation=?
 AND worker=? AND native=? AND seq=? AND run=? AND workspace=? AND state=? AND updated<=?
 AND session_ref='' AND ended=0 AND (state='claimed' OR (expires>? AND EXISTS
 (SELECT 1 FROM fleet_settings WHERE key=? AND value=?)))`, to, now.Unix(), now.Unix(), until.Unix(),
		a.Owner, a.Task, a.Endpoint, a.Attempt, a.Generation, a.Worker, a.Native, a.Seq, a.Run, a.Workspace, from, now.Unix(), now.Unix(), NativeClaudeHandoffKey, fid)
	if err != nil {
		return err
	}
	if n, err := res.RowsAffected(); err != nil || n != 1 {
		return ErrHandoffChanged
	}
	return commitHandoff(tx, a, to, now)
}
