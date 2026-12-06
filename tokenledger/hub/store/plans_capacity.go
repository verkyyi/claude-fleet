package store

// Capacity is part of the subscription plan catalog, separate from its prices.
// No vendor multipliers ship here. An operator must register comparable work
// units with evidence; dollars and notional API tokens are never capacity.
import (
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate/corestore"
)

type (
	PlanCapacityWindow   = corestore.PlanCapacityWindow
	PlanCapacityProfile  = corestore.PlanCapacityProfile
	PlanCapacityCatalog  = corestore.PlanCapacityCatalog
	PlanCapacityRevision = corestore.PlanCapacityRevision
)

var ErrCapacityConflict = corestore.ErrCapacityConflict

func capacityText(v string, max int) bool { return corestore.CapacityText(v, max) }

// The head is revision-CAS protected. History and actor are written in the same
// transaction, including clears and rollbacks. Readers use the shared writer DB
// so replicas see a committed config, never a per-process routing override.
func (s *Store) PlanCapacities() (PlanCapacityRevision, error) {
	out := PlanCapacityRevision{Catalog: PlanCapacityCatalog{Mode: "off", Profiles: []PlanCapacityProfile{}}}
	var doc, at string
	err := s.write.QueryRow(`SELECT h.revision, r.document, r.actor, r.at FROM subscription_capacity_head h JOIN subscription_capacity_revisions r ON r.revision=h.revision WHERE h.id=1`).Scan(&out.Revision, &doc, &out.Actor, &at)
	if errors.Is(err, sql.ErrNoRows) {
		return out, nil
	}
	if err != nil {
		return out, err
	}
	if err = json.Unmarshal([]byte(doc), &out.Catalog); err != nil {
		return out, err
	}
	if err = out.Catalog.Validate(); err != nil {
		return out, err
	}
	out.At, err = time.Parse(time.RFC3339Nano, at)
	return out, err
}

func (s *Store) SetPlanCapacities(c PlanCapacityCatalog, expected int64, actor string, at time.Time) (PlanCapacityRevision, error) {
	if err := c.Validate(); err != nil {
		return PlanCapacityRevision{}, err
	}
	if expected < 0 || expected > 1e12 || !capacityText(actor, 256) {
		return PlanCapacityRevision{}, errors.New("invalid revision or actor")
	}
	doc, err := json.Marshal(c)
	if err != nil {
		return PlanCapacityRevision{}, err
	}
	tx, err := s.write.Begin()
	if err != nil {
		return PlanCapacityRevision{}, err
	}
	defer tx.Rollback()
	if _, err = tx.Exec(`INSERT INTO subscription_capacity_head(id,revision) VALUES(1,0) ON CONFLICT(id) DO NOTHING`); err != nil {
		return PlanCapacityRevision{}, err
	}
	res, err := tx.Exec(`UPDATE subscription_capacity_head SET revision=? WHERE id=1 AND revision=?`, expected+1, expected)
	if err != nil {
		return PlanCapacityRevision{}, err
	}
	n, err := res.RowsAffected()
	if err != nil {
		return PlanCapacityRevision{}, err
	}
	if n != 1 {
		return PlanCapacityRevision{}, ErrCapacityConflict
	}
	if _, err = tx.Exec(`INSERT INTO subscription_capacity_revisions(revision,document,actor,at) VALUES(?,?,?,?)`, expected+1, string(doc), actor, at.UTC().Format(time.RFC3339Nano)); err != nil {
		return PlanCapacityRevision{}, err
	}
	if err = tx.Commit(); err != nil {
		return PlanCapacityRevision{}, fmt.Errorf("commit capacity catalog: %w", err)
	}
	return PlanCapacityRevision{Revision: expected + 1, Catalog: c, Actor: actor, At: at.UTC()}, nil
}

func (s *Store) PlanCapacityHistory() ([]PlanCapacityRevision, error) {
	rows, err := s.write.Query(`SELECT revision,document,actor,at FROM subscription_capacity_revisions ORDER BY revision DESC LIMIT 100`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []PlanCapacityRevision{}
	for rows.Next() {
		var r PlanCapacityRevision
		var doc, at string
		if err := rows.Scan(&r.Revision, &doc, &r.Actor, &at); err != nil {
			return nil, err
		}
		if err := json.Unmarshal([]byte(doc), &r.Catalog); err != nil {
			return nil, err
		}
		r.At, err = time.Parse(time.RFC3339Nano, at)
		if err != nil {
			return nil, err
		}
		out = append(out, r)
	}
	return out, rows.Err()
}

// CodexLiveBindLoads counts distinct workers with unexpired, unrevoked passes,
// excluding the evaluated worker. This is a session reservation measurement,
// not a claim about in-flight requests, CPU load or measured token throughput.
func (s *Store) CodexLiveBindLoads(exclude string, now time.Time) (map[string]int, error) {
	rows, err := s.write.Query(`SELECT b.owner,b.account,COUNT(DISTINCT b.worker_id)
 FROM fleet_session_binds b JOIN fleet_session_creds c ON c.worker_id=b.worker_id
 WHERE b.provider='codex' AND b.worker_id<>? AND c.revoked_at IS NULL AND c.expires_at>? AND (',' || c.providers || ',') LIKE '%,codex,%'
 GROUP BY b.owner,b.account`, exclude, now.UTC().Format(sessRFC))
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := map[string]int{}
	for rows.Next() {
		var owner, account string
		var n int
		if err := rows.Scan(&owner, &account, &n); err != nil {
			return nil, err
		}
		out[owner+"\x00"+account] = n
	}
	return out, rows.Err()
}
