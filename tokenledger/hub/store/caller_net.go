package store

import "time"

// Caller networks (admin health): who calls the agent door — /mcp and the
// OAuth endpoints — by KIND of network, an hour at a time. A request's address
// is classed (Tencent Cloud, Alibaba Cloud, AWS, other cloud, a mainland ISP,
// …) and thrown away: a row holds the hour, the route, the entry it came
// through, the class and region, counts and handling times. No address, no
// person, no session id.
const callerNetSchema = `
CREATE TABLE IF NOT EXISTS fleet_caller_net (
 hour INTEGER NOT NULL, route TEXT NOT NULL, entry TEXT NOT NULL, class TEXT NOT NULL, region TEXT NOT NULL,
 n INTEGER NOT NULL DEFAULT 0, fails INTEGER NOT NULL DEFAULT 0, sessions INTEGER NOT NULL DEFAULT 0,
 ms_sum INTEGER NOT NULL DEFAULT 0, ms_max INTEGER NOT NULL DEFAULT 0,
 b100 INTEGER NOT NULL DEFAULT 0, b300 INTEGER NOT NULL DEFAULT 0, b1000 INTEGER NOT NULL DEFAULT 0, b3000 INTEGER NOT NULL DEFAULT 0, bover INTEGER NOT NULL DEFAULT 0,
 PRIMARY KEY(hour, route, entry, class, region)
);
`

// CallerNetBuckets are the handling-time buckets' upper bounds, ms (the last
// bucket is everything slower).
var CallerNetBuckets = [4]int64{100, 300, 1000, 3000}

// CallerNetRow is one hour's totals for one route × entry × class × region.
type CallerNetRow struct {
	Hour     int64    `json:"hour"` // unix seconds / 3600
	Route    string   `json:"route"`
	Entry    string   `json:"entry"`
	Class    string   `json:"class"`
	Region   string   `json:"region"`
	N        int64    `json:"n"`
	Fails    int64    `json:"fails"`
	Sessions int64    `json:"sessions"`
	SumMS    int64    `json:"ms_sum"`
	MaxMS    int64    `json:"ms_max"`
	Buckets  [5]int64 `json:"buckets"`
}

func (s *Store) ensureCallerNet() error { _, err := s.write.Exec(s.d.ddl(callerNetSchema)); return err }

// AddCallerNet adds a replica's increments: each replica keeps its own counts
// and flushes them here, so rows sum across replicas.
func (s *Store) AddCallerNet(xs []CallerNetRow) error {
	if len(xs) == 0 {
		return nil
	}
	tx, err := s.write.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	for _, x := range xs {
		if _, err := tx.Exec(`INSERT INTO fleet_caller_net(hour,route,entry,class,region,n,fails,sessions,ms_sum,ms_max,b100,b300,b1000,b3000,bover)
VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
ON CONFLICT(hour,route,entry,class,region) DO UPDATE SET
 n=fleet_caller_net.n+excluded.n, fails=fleet_caller_net.fails+excluded.fails, sessions=fleet_caller_net.sessions+excluded.sessions,
 ms_sum=fleet_caller_net.ms_sum+excluded.ms_sum,
 ms_max=CASE WHEN excluded.ms_max>fleet_caller_net.ms_max THEN excluded.ms_max ELSE fleet_caller_net.ms_max END,
 b100=fleet_caller_net.b100+excluded.b100, b300=fleet_caller_net.b300+excluded.b300, b1000=fleet_caller_net.b1000+excluded.b1000,
 b3000=fleet_caller_net.b3000+excluded.b3000, bover=fleet_caller_net.bover+excluded.bover`,
			x.Hour, x.Route, x.Entry, x.Class, x.Region, x.N, x.Fails, x.Sessions, x.SumMS, x.MaxMS,
			x.Buckets[0], x.Buckets[1], x.Buckets[2], x.Buckets[3], x.Buckets[4]); err != nil {
			return err
		}
	}
	return tx.Commit()
}

// CallerNetSince are the rows from t's hour on.
func (s *Store) CallerNetSince(t time.Time) ([]CallerNetRow, error) {
	rows, err := s.read.Query(`SELECT hour,route,entry,class,region,n,fails,sessions,ms_sum,ms_max,b100,b300,b1000,b3000,bover FROM fleet_caller_net WHERE hour>=? ORDER BY hour`, t.Unix()/3600)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []CallerNetRow{}
	for rows.Next() {
		var x CallerNetRow
		if err := rows.Scan(&x.Hour, &x.Route, &x.Entry, &x.Class, &x.Region, &x.N, &x.Fails, &x.Sessions, &x.SumMS, &x.MaxMS,
			&x.Buckets[0], &x.Buckets[1], &x.Buckets[2], &x.Buckets[3], &x.Buckets[4]); err != nil {
			return nil, err
		}
		out = append(out, x)
	}
	return out, rows.Err()
}

func (s *Store) PruneCallerNet(before time.Time) error {
	_, err := s.write.Exec(`DELETE FROM fleet_caller_net WHERE hour<?`, before.Unix()/3600)
	return err
}
