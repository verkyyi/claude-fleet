package store

import (
	"errors"
	"strings"
	"time"
)

// Runner pools (docs/dev/TASK-RUNNER.md «Sites»): a task runner runs in the AWS
// cluster (aws) or in the Shenzhen ACK cluster (ack). The hard rule lives here
// as well as in the hub's handlers: Claude never runs inside ACK, so no row
// for Claude is ever placed on ack and an ack claim never moves one.

// ErrRunnerClaudeInACK is a Claude task headed for the ack pool.
var ErrRunnerClaudeInACK = errors.New("a Claude task never runs in the ack pool (Claude may not run inside ACK)")

// runnerPoolAllows says whether agent may wait in / run from pool.
func runnerPoolAllows(pool, agent string) error {
	if pool == RunnerSiteACK && agent != "codex" {
		return ErrRunnerClaudeInACK
	}
	return nil
}

const runnerSitesSchema = `
CREATE TABLE IF NOT EXISTS runner_sites (
  owner  TEXT PRIMARY KEY,
  site   TEXT NOT NULL,
  agents TEXT NOT NULL DEFAULT '',
  seen   TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS runner_sites_seen ON runner_sites(site, seen);`

// RunnerSeen records that owner (svc principal/runner id) claimed from site,
// able to run agents on engines (nil: full only, a runner from before engines).
func (s *Store) RunnerSeen(owner, site string, agents, engines []string, now time.Time) error {
	_, err := s.write.Exec(`INSERT INTO runner_sites (owner, site, agents, engines, seen) VALUES (?, ?, ?, ?, ?)
		ON CONFLICT(owner) DO UPDATE SET site = excluded.site, agents = excluded.agents, engines = excluded.engines,
		seen = excluded.seen`, owner, site, strings.Join(agents, ","), strings.Join(engines, ","), svcTime(now))
	return err
}

// RunnerSiteLive says whether a runner of site able to run agent claimed at
// or after since.
func (s *Store) RunnerSiteLive(site, agent string, since time.Time) (bool, error) {
	return s.RunnerLive(site, agent, "", since)
}

// RunnerLive says whether a runner of site able to run agent on engine ("" =
// any) claimed at or after since.
func (s *Store) RunnerLive(site, agent, engine string, since time.Time) (bool, error) {
	rows, err := s.write.Query(`SELECT agents, engines FROM runner_sites WHERE site = ? AND seen >= ?`, site, svcTime(since))
	if err != nil {
		return false, err
	}
	defer rows.Close()
	has := func(list, v, empty string) bool {
		if list == "" {
			return empty == "" || v == empty
		}
		for _, a := range strings.Split(list, ",") {
			if a == v {
				return true
			}
		}
		return false
	}
	for rows.Next() {
		var agents, engines string
		if err := rows.Scan(&agents, &engines); err != nil {
			return false, err
		}
		if has(agents, agent, "") && (engine == "" || has(engines, engine, RunnerEngineFull)) {
			return true, rows.Err()
		}
	}
	return false, rows.Err()
}

// PlaceRunnerTask moves a queued turn from one pool to another; ok is false
// when it is no longer queued there. A Claude row is never moved to ack.
func (s *Store) PlaceRunnerTask(id int64, from, to string, now time.Time) (bool, error) {
	if to != RunnerSiteAWS && to != RunnerSiteACK {
		return false, errors.New("a pool is aws or ack")
	}
	cond := `placed <> 'ack'`
	if from == RunnerSiteACK {
		cond = `placed = 'ack'`
	}
	res, err := s.write.Exec(`UPDATE runner_tasks SET placed = ?, placed_at = ? WHERE id = ? AND state = 'queued' AND `+cond+`
		AND (? <> 'ack' OR agent = 'codex')`, to, svcTime(now), id, to)
	if err != nil {
		return false, err
	}
	n, _ := res.RowsAffected()
	return n == 1, nil
}
