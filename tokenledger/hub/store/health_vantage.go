package store

import "time"

// Vantage samples (status page «从各地访问»): a probe outside the hub — a
// machine in Shanghai, one in California — asks the public entries once a
// minute the way a person there would, and reports each target's outcome.
// Only a fixed target name, ok and timings are kept: no address, no answer.
const vantageSchema = `
CREATE TABLE IF NOT EXISTS fleet_health_vantage (
 vantage TEXT NOT NULL, target TEXT NOT NULL, at INTEGER NOT NULL, ok INTEGER NOT NULL, ms INTEGER NOT NULL,
 dns_ms INTEGER NOT NULL DEFAULT 0, connect_ms INTEGER NOT NULL DEFAULT 0, tls_ms INTEGER NOT NULL DEFAULT 0, ttfb_ms INTEGER NOT NULL DEFAULT 0,
 PRIMARY KEY(vantage, target, at)
);
CREATE INDEX IF NOT EXISTS fleet_health_vantage_at ON fleet_health_vantage(at);
`

// VantageSample is one target's outcome in one minute from one vantage.
type VantageSample struct {
	Vantage   string `json:"vantage"`
	Target    string `json:"target"`
	At        int64  `json:"at"` // unix ms, truncated to the minute
	OK        bool   `json:"ok"`
	MS        int64  `json:"ms"`
	DNSMS     int64  `json:"dns_ms"`
	ConnectMS int64  `json:"connect_ms"`
	TLSMS     int64  `json:"tls_ms"`
	TTFBMS    int64  `json:"ttfb_ms"`
}

func (s *Store) ensureVantage() error { _, err := s.write.Exec(s.d.ddl(vantageSchema)); return err }

// RecordVantage writes a minute's samples once: a resent minute (the probe
// backfills what it could not deliver) is kept as first written.
func (s *Store) RecordVantage(xs []VantageSample) error {
	tx, err := s.write.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	for _, x := range xs {
		ok := 0
		if x.OK {
			ok = 1
		}
		if _, err := tx.Exec(`INSERT INTO fleet_health_vantage(vantage,target,at,ok,ms,dns_ms,connect_ms,tls_ms,ttfb_ms) VALUES(?,?,?,?,?,?,?,?,?) ON CONFLICT(vantage,target,at) DO NOTHING`,
			x.Vantage, x.Target, x.At, ok, x.MS, x.DNSMS, x.ConnectMS, x.TLSMS, x.TTFBMS); err != nil {
			return err
		}
	}
	return tx.Commit()
}

// VantageSamples are the samples since t, oldest first.
func (s *Store) VantageSamples(since time.Time) ([]VantageSample, error) {
	rows, err := s.read.Query(`SELECT vantage,target,at,ok,ms,dns_ms,connect_ms,tls_ms,ttfb_ms FROM fleet_health_vantage WHERE at>=? ORDER BY at`, since.UnixMilli())
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []VantageSample{}
	for rows.Next() {
		var x VantageSample
		var ok int
		if err := rows.Scan(&x.Vantage, &x.Target, &x.At, &ok, &x.MS, &x.DNSMS, &x.ConnectMS, &x.TLSMS, &x.TTFBMS); err != nil {
			return nil, err
		}
		x.OK = ok == 1
		out = append(out, x)
	}
	return out, rows.Err()
}

func (s *Store) PruneVantage(before time.Time) error {
	_, err := s.write.Exec(`DELETE FROM fleet_health_vantage WHERE at<?`, before.UnixMilli())
	return err
}

// ScheduleDeliveryHealth is the scheduled-task road end to end (a run ended,
// its result handed on, its WeChat notice sent): stuck counts what has been
// waiting longer than grace — a run still running past maxRun, an ended run
// whose delivery was never queued, a schedule_result notice not sent.
type ScheduleDeliveryHealth struct {
	Runs, Succeeded, Notices, NoticesSent int64
	Stuck                                 int64
}

// ScheduleRoadHealth reads the runs started since t. Notices count the final
// outcomes the person asked WeChat for (a failed attempt that will be retried
// sends nothing); sent is what the outbox delivered.
func (s *Store) ScheduleRoadHealth(since, now time.Time, grace, maxRun time.Duration) (ScheduleDeliveryHealth, error) {
	var h ScheduleDeliveryHealth
	from := since.Unix()
	err := s.read.QueryRow(`SELECT COUNT(*), COALESCE(SUM(CASE WHEN state='succeeded' THEN 1 ELSE 0 END),0) FROM fleet_schedule_runs WHERE started>=? AND state<>'running'`, from).Scan(&h.Runs, &h.Succeeded)
	if err != nil {
		return h, err
	}
	err = s.read.QueryRow(`SELECT COUNT(*), COALESCE(SUM(CASE WHEN o.state='sent' THEN 1 ELSE 0 END),0) FROM fleet_schedule_runs r JOIN hub_notify_outbox o ON o.id = 'nt-schedule-' || r.id WHERE r.started>=?`, from).Scan(&h.Notices, &h.NoticesSent)
	if err != nil {
		return h, err
	}
	late := now.Add(-grace).Unix()
	var a, b, c int64
	if err = s.read.QueryRow(`SELECT COUNT(*) FROM fleet_schedule_runs WHERE started>=? AND state='running' AND started<?`, from, now.Add(-maxRun).Unix()).Scan(&a); err != nil {
		return h, err
	}
	if err = s.read.QueryRow(`SELECT COUNT(*) FROM fleet_schedule_runs WHERE started>=? AND state<>'running' AND delivery_queued=0 AND ended>0 AND ended<?`, from, late).Scan(&b); err != nil {
		return h, err
	}
	if err = s.read.QueryRow(`SELECT COUNT(*) FROM hub_notify_outbox WHERE kind='schedule_result' AND state<>'sent' AND created_at>=? AND created_at<?`, from, late).Scan(&c); err != nil {
		return h, err
	}
	h.Stuck = a + b + c
	return h, nil
}
