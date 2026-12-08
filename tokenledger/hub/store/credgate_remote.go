package store

import (
	"errors"
	"fmt"
	"strings"
	"time"
)

// A remote credential gateway core's own reads and writes
// (docs/dev/CRED-GATEWAY.md §2.14, §7 ③c «跨边界的事务»). Only `ccquota
// credgate serve` calls these, on its own database; the hub's embedded core
// never does, and no table is added or changed for them.

// LedgerRow is one pool_usage row with its id: the ledger a caller reads
// forward from a cursor of its own (Ledger(after)).
type LedgerRow struct {
	ID int64 `json:"id"`
	PoolUsage
}

// PoolUsageAfter is up to limit pool_usage rows with id > after, in id order.
func (s *Store) PoolUsageAfter(after int64, limit int) ([]LedgerRow, error) {
	if limit <= 0 || limit > 5000 {
		limit = 5000
	}
	rows, err := s.write.Query(`SELECT id, principal, worker_id, account, provider, model, tokens_in, cache_write, cache_read,
		tokens_out, requests, at_unix, repo, issue, tenant, org_id, pool_id, source FROM pool_usage WHERE id > ? ORDER BY id LIMIT ?`,
		after, limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []LedgerRow
	for rows.Next() {
		var u LedgerRow
		var at int64
		if err := rows.Scan(&u.ID, &u.Principal, &u.WorkerID, &u.Account, &u.Provider, &u.Model, &u.In, &u.CacheWrite,
			&u.CacheRead, &u.Out, &u.Requests, &at, &u.Repo, &u.Issue, &u.Tenant, &u.OrgID, &u.PoolID, &u.Source); err != nil {
			return nil, err
		}
		u.At = time.Unix(at, 0).UTC()
		out = append(out, u)
	}
	return out, rows.Err()
}

// credgateRekeyColumns is every (table, column) of a core's own rows that
// names a principal: the core's half of RekeyPrincipal.
var credgateRekeyColumns = [][2]string{
	{"fleet_credentials", "principal_id"},
	{"fleet_cred_audit", "principal_id"},
	{"fleet_cred_revocations", "principal_id"},
	{"fleet_session_creds", "principal_id"},
	{"fleet_session_binds", "owner"},
	{"pool_usage", "principal"},
}

// CredgateRekey moves a core's rows from principal from to to, in one
// transaction. Idempotent: a second run (from already gone) moves nothing.
func (s *Store) CredgateRekey(from, to string) (map[string]int64, error) {
	from, to = strings.TrimSpace(from), strings.TrimSpace(to)
	if from == "" || to == "" || strings.EqualFold(from, to) {
		return nil, errors.New("rekey needs two different principal ids")
	}
	if from == PoolPrincipal || to == PoolPrincipal {
		return nil, fmt.Errorf("principal id %q is reserved for shared-pool credentials", PoolPrincipal)
	}
	tx, err := s.write.Begin()
	if err != nil {
		return nil, err
	}
	defer tx.Rollback()
	names, err := s.d.tables(tx)
	if err != nil {
		return nil, err
	}
	have := map[string]bool{}
	for _, n := range names {
		have[n] = true
	}
	moved := map[string]int64{}
	for _, tc := range credgateRekeyColumns {
		if !have[tc[0]] {
			continue
		}
		r, err := tx.Exec(`UPDATE `+tc[0]+` SET `+tc[1]+` = ? WHERE `+s.d.eqNocase(tc[1]), to, from)
		if err != nil {
			return nil, fmt.Errorf("rekey %s: %w", tc[0], err)
		}
		if n, _ := r.RowsAffected(); n > 0 {
			moved[tc[0]] = n
		}
	}
	if err := tx.Commit(); err != nil {
		return nil, err
	}
	return moved, nil
}

// CredgatePushPrincipals is every principal a remote core may be asked
// about: the recorded people and spares, the trials and the services.
func (s *Store) CredgatePushPrincipals() ([]string, error) {
	names, err := s.d.tables(s.read)
	if err != nil {
		return nil, err
	}
	have := map[string]bool{}
	for _, n := range names {
		have[n] = true
	}
	q := `SELECT principal_id FROM fleet_principals`
	if have["fleet_trials"] {
		q += ` UNION SELECT principal FROM fleet_trials`
	}
	if have["svc_principals"] {
		q += ` UNION SELECT id FROM svc_principals`
	}
	rows, err := s.read.Query(q)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []string
	for rows.Next() {
		var p string
		if err := rows.Scan(&p); err != nil {
			return nil, err
		}
		out = append(out, p)
	}
	return out, rows.Err()
}
