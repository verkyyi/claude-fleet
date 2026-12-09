package store

import (
	"database/sql"
	"fmt"
	"strings"
	"time"
)

// A person's pod asleep while nobody works there (claude-fleet#5794).
//
// The hub scales a person's pod's Deployment to 0 once nothing has run there
// for a while and back to 1 when the person (or their work) comes back. Where
// each pod stands is fleet_cluster_pods' sleep column — both hub replicas read
// and move it, each move a conditional UPDATE so only one of them sends the
// ticket. Every wake is a row of fleet_pod_wakes: asked, ready, why — the
// latency the operator reads, and the one «still not up» alert per wake.

// Sleep states of a cluster pod ("" = awake).
const (
	PodAsleep = "asleep"
	PodWaking = "waking"
)

const fleetPodWakesSchema = `
CREATE TABLE IF NOT EXISTS fleet_pod_wakes (
  pod      TEXT NOT NULL,
  asked_at TEXT NOT NULL,
  why      TEXT NOT NULL DEFAULT '',
  ready_at TEXT,
  alerted  INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY (pod, asked_at)
);
CREATE INDEX IF NOT EXISTS fleet_pod_wakes_asked ON fleet_pod_wakes(asked_at);`

func (s *Store) ensureFleetPodWakes() error {
	if _, err := s.write.Exec(s.d.ddl(fleetPodWakesSchema)); err != nil {
		return fmt.Errorf("create fleet_pod_wakes table: %w", err)
	}
	return nil
}

// PodWake is one row of fleet_pod_wakes.
type PodWake struct {
	Pod     string     `json:"pod"`
	AskedAt time.Time  `json:"asked_at"`
	Why     string     `json:"why"`
	ReadyAt *time.Time `json:"ready_at,omitempty"`
	Alerted bool       `json:"alerted,omitempty"`
}

// sleepMove runs one conditional move of pod's sleep column: true when this
// call made it (another replica, or a state that moved meanwhile, = false).
func (s *Store) sleepMove(q string, args ...any) (bool, error) {
	res, err := s.write.Exec(q, args...)
	if err != nil {
		return false, err
	}
	n, _ := res.RowsAffected()
	return n == 1, nil
}

// SetPodAsleep marks a live, awake pod asleep (its sleep ticket is about to
// go): false when it is not live or not awake any more.
func (s *Store) SetPodAsleep(pod string, at time.Time) (bool, error) {
	defer s.credDocsChanged()
	ts := fmtTime(at)
	return s.sleepMove(`UPDATE fleet_cluster_pods SET sleep = ?, sleep_at = ?, updated_at = ?
		WHERE pod = ? AND state = ? AND sleep = ''`, PodAsleep, ts, ts, strings.ToLower(pod), PodLive)
}

// UndoPodAsleep puts a pod whose sleep ticket failed back to awake.
func (s *Store) UndoPodAsleep(pod string, at time.Time) error {
	defer s.credDocsChanged()
	_, err := s.write.Exec(`UPDATE fleet_cluster_pods SET sleep = '', updated_at = ? WHERE pod = ? AND sleep = ?`,
		fmtTime(at), strings.ToLower(pod), PodAsleep)
	return err
}

// SetPodWaking moves an asleep pod to waking and records the wake: false when
// it was not asleep (awake already, or another replica woke it first).
func (s *Store) SetPodWaking(pod, why string, at time.Time) (bool, error) {
	defer s.credDocsChanged()
	ts := fmtTime(at)
	pod = strings.ToLower(pod)
	tx, err := s.write.Begin()
	if err != nil {
		return false, err
	}
	defer tx.Rollback()
	res, err := tx.Exec(`UPDATE fleet_cluster_pods SET sleep = ?, wake_at = ?, wake_why = ?, updated_at = ?
		WHERE pod = ? AND sleep = ?`, PodWaking, ts, why, ts, pod, PodAsleep)
	if err != nil {
		return false, err
	}
	if n, _ := res.RowsAffected(); n != 1 {
		return false, nil
	}
	if _, err := tx.Exec(`INSERT INTO fleet_pod_wakes (pod, asked_at, why) VALUES (?, ?, ?)`, pod, ts, why); err != nil {
		return false, err
	}
	return true, tx.Commit()
}

// SetPodAwake closes a wake: the pod's node was heard again. It returns the
// wake it closed (nil when the pod was not waking).
func (s *Store) SetPodAwake(pod string, at time.Time) (*PodWake, error) {
	defer s.credDocsChanged()
	pod = strings.ToLower(pod)
	cp, err := s.ClusterPodOf(pod)
	if err != nil || cp.Sleep != PodWaking || cp.WakeAt == nil {
		return nil, err
	}
	ts := fmtTime(at)
	tx, err := s.write.Begin()
	if err != nil {
		return nil, err
	}
	defer tx.Rollback()
	res, err := tx.Exec(`UPDATE fleet_cluster_pods SET sleep = '', updated_at = ? WHERE pod = ? AND sleep = ?`, ts, pod, PodWaking)
	if err != nil {
		return nil, err
	}
	if n, _ := res.RowsAffected(); n != 1 {
		return nil, nil
	}
	if _, err := tx.Exec(`UPDATE fleet_pod_wakes SET ready_at = ? WHERE pod = ? AND asked_at = ? AND ready_at IS NULL`,
		ts, pod, fmtTime(*cp.WakeAt)); err != nil {
		return nil, err
	}
	if err := tx.Commit(); err != nil {
		return nil, err
	}
	at = at.UTC()
	return &PodWake{Pod: pod, AskedAt: *cp.WakeAt, Why: cp.WakeWhy, ReadyAt: &at}, nil
}

// MarkPodWakeAlerted claims the one «still not up» alert of a wake: true for
// the caller that is to send it.
func (s *Store) MarkPodWakeAlerted(pod string, askedAt time.Time) (bool, error) {
	return s.sleepMove(`UPDATE fleet_pod_wakes SET alerted = 1 WHERE pod = ? AND asked_at = ? AND alerted = 0`,
		strings.ToLower(pod), fmtTime(askedAt))
}

// PodWakes lists the wakes asked since since, oldest first.
func (s *Store) PodWakes(since time.Time) ([]PodWake, error) {
	rows, err := s.read.Query(`SELECT pod, asked_at, why, ready_at, alerted FROM fleet_pod_wakes
		WHERE asked_at >= ? ORDER BY asked_at, pod`, fmtTime(since))
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []PodWake
	for rows.Next() {
		var w PodWake
		var asked string
		var ready sql.NullString
		var alerted int
		if err := rows.Scan(&w.Pod, &asked, &w.Why, &ready, &alerted); err != nil {
			return nil, err
		}
		w.AskedAt, _ = time.Parse(rfc, asked)
		w.ReadyAt, w.Alerted = parseTimePtr(ready), alerted != 0
		out = append(out, w)
	}
	return out, rows.Err()
}

// PrunePodWakes drops the wakes asked before before.
func (s *Store) PrunePodWakes(before time.Time) error {
	_, err := s.write.Exec(`DELETE FROM fleet_pod_wakes WHERE asked_at < ?`, fmtTime(before))
	return err
}

// PodSchedules lists every live schedule bound to a person's pod (a hostname
// u-<nonce>…): the sleep pass keeps a pod up for, and wakes it before, its
// next run (claude-fleet#5794) — the node stays the only clock.
func (s *Store) PodSchedules() ([]Schedule, error) {
	rows, err := s.read.Query(`SELECT ` + scheduleCols + ` FROM fleet_schedules WHERE deleted=0 AND hostname LIKE 'u-%' ORDER BY created,id`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []Schedule
	for rows.Next() {
		r, err := scanSchedule(rows)
		if err != nil {
			return nil, err
		}
		out = append(out, r)
	}
	return out, rows.Err()
}
