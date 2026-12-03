package store

import (
	"database/sql"
	"errors"
	"fmt"
	"strings"
	"time"
)

// A cluster's readings (claude-fleet#3734): each user pod's last reading, as
// its cluster's fleet-ops sent it — the body is the file the pod's login
// writes (control.MachineReading's JSON), kept as it came. A row per pod,
// overwritten; the hub keeps it so the replica a pod's link lands on can hand
// it over even when fleet-ops is connected to the other one. Read only for a
// link that listed control.CapClusterReading; written only from a cluster's
// ops link.
const fleetClusterReadingsSchema = `
CREATE TABLE IF NOT EXISTS fleet_cluster_readings (
  pod        TEXT PRIMARY KEY,
  cluster    TEXT NOT NULL,
  body       TEXT NOT NULL,
  ts         INTEGER NOT NULL,
  updated_at TEXT NOT NULL
);`

func (s *Store) ensureFleetClusterReadings() error {
	if _, err := s.write.Exec(s.d.ddl(fleetClusterReadingsSchema)); err != nil {
		return fmt.Errorf("create fleet_cluster_readings table: %w", err)
	}
	// node (the pod channel's waves): the cluster node the pod runs on, as
	// fleet-ops read its spec.nodeName; "" = not said (an older fleet-ops).
	return s.addColumn("fleet_cluster_readings", "node", "TEXT NOT NULL DEFAULT ''")
}

// ClusterReading is one row of fleet_cluster_readings.
type ClusterReading struct {
	Pod, Cluster, Body string
	TS                 int64
	// Node is the cluster node the pod ran on at TS ("" = not said).
	Node string
}

// PutClusterReading keeps pod's newest reading; an older one (ts) never
// replaces a newer.
func (s *Store) PutClusterReading(r ClusterReading, at time.Time) error {
	_, err := s.write.Exec(`INSERT INTO fleet_cluster_readings (pod, cluster, body, ts, updated_at, node) VALUES (?, ?, ?, ?, ?, ?)
ON CONFLICT (pod) DO UPDATE SET cluster = excluded.cluster, body = excluded.body, ts = excluded.ts, updated_at = excluded.updated_at, node = excluded.node
WHERE excluded.ts >= fleet_cluster_readings.ts`,
		strings.ToLower(r.Pod), strings.ToLower(r.Cluster), r.Body, r.TS, fmtTime(at), r.Node)
	return err
}

// ClusterReadingOf is pod's last reading; nil when there is none.
func (s *Store) ClusterReadingOf(pod string) (*ClusterReading, error) {
	r := ClusterReading{}
	err := s.read.QueryRow(`SELECT pod, cluster, body, ts FROM fleet_cluster_readings WHERE pod = ?`,
		strings.ToLower(pod)).Scan(&r.Pod, &r.Cluster, &r.Body, &r.TS)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	return &r, nil
}

// PodNode is where a pod's last reading placed it: its cluster node, and when
// that reading was kept.
type PodNode struct {
	Cluster, Node string
	At            time.Time
}

// ClusterPodNodes is every pod whose last reading named its node, by pod.
func (s *Store) ClusterPodNodes() (map[string]PodNode, error) {
	rows, err := s.read.Query(`SELECT pod, cluster, node, updated_at FROM fleet_cluster_readings WHERE node <> ''`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := map[string]PodNode{}
	for rows.Next() {
		var pod, at string
		var n PodNode
		if err := rows.Scan(&pod, &n.Cluster, &n.Node, &at); err != nil {
			return nil, err
		}
		n.At, _ = time.Parse(rfc, at)
		out[pod] = n
	}
	return out, rows.Err()
}
