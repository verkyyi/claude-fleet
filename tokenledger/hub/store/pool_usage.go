package store

import (
	"database/sql"
	"errors"
	"fmt"
	"strings"
	"time"
)

// Pool usage — every request that rode the subscription pool, one row each,
// filed under the person who leased it (claude-fleet#3226, EPIC #3225 C1).
//
// The person is never a proxy's say-so: the cluster credential proxy reports
// with the session pass it forwarded, and the hub files the row under that
// pass's principal (a body naming anyone else is refused); a login's local
// proxy reports with its node token, and the row goes to the login's person.
// repo / issue are read from the session's lease (fleet_leases, by worker_id)
// when the row is written and frozen there — empty = 「没挂在任务上」.
//
// A person's budget (fleet.person_budget.<principal>) sums the same rows, so
// what a person reads and what they are held to cannot disagree. Tokens
// counted against a budget: input + cache writes + output (cache reads are
// kept, never counted). fleet_person_usage, the ten-minute buckets this
// replaced, is no longer written; its rows age out of every window in a week.
const poolUsageSchema = `
CREATE TABLE IF NOT EXISTS pool_usage (
  id          INTEGER PRIMARY KEY AUTOINCREMENT,
  principal   TEXT NOT NULL,
  worker_id   TEXT NOT NULL DEFAULT '',
  account     TEXT NOT NULL DEFAULT '',
  provider    TEXT NOT NULL,
  model       TEXT NOT NULL DEFAULT '',
  tokens_in   INTEGER NOT NULL DEFAULT 0,
  cache_write INTEGER NOT NULL DEFAULT 0,
  cache_read  INTEGER NOT NULL DEFAULT 0,
  tokens_out  INTEGER NOT NULL DEFAULT 0,
  requests    INTEGER NOT NULL DEFAULT 1,
  at_unix     INTEGER NOT NULL,
  repo        TEXT NOT NULL DEFAULT '',
  issue       INTEGER NOT NULL DEFAULT 0,
  tenant      TEXT NOT NULL DEFAULT '',
  org_id      TEXT NOT NULL DEFAULT '',
  pool_id     TEXT NOT NULL DEFAULT ''
);
CREATE INDEX IF NOT EXISTS pool_usage_principal_at ON pool_usage(principal, at_unix);
CREATE INDEX IF NOT EXISTS pool_usage_at ON pool_usage(at_unix);`

// PoolUsage is one request (or, from a login's local proxy, one report of
// several — Requests says how many) on the subscription pool.
type PoolUsage struct {
	Principal  string    `json:"principal"`
	WorkerID   string    `json:"worker_id,omitempty"`
	Account    string    `json:"account,omitempty"`
	Provider   string    `json:"provider"`
	Model      string    `json:"model,omitempty"`
	In         int64     `json:"in"`
	CacheWrite int64     `json:"cache_write"`
	CacheRead  int64     `json:"cache_read"`
	Out        int64     `json:"out"`
	Requests   int64     `json:"requests"`
	At         time.Time `json:"at"`
	Repo       string    `json:"repo,omitempty"`
	Issue      int       `json:"issue,omitempty"`
	// Tenant is a service run's tenant (claude-fleet#4006): the
	// space:ws:<id> its pass was minted for; '' on every person's row.
	Tenant string `json:"tenant,omitempty"`
	// OrgID and PoolID are stamped when the row is written (task PNWW): the
	// person's organization and the pool of the subscription the request
	// rode, as they were then — a later move never re-files an old row.
	// '' on every row written before the columns, and on a service run's.
	OrgID  string `json:"org_id,omitempty"`
	PoolID string `json:"pool_id,omitempty"`
	// Source is where the request was served (task PNWW): SourceSubscription
	// (the pool — every row before the column) or UsageSourceBedrock (the
	// Bedrock fallback). "" written = subscription.
	Source string `json:"source,omitempty"`

	// Read off the scan only (EventUsageSince, claude-fleet#3406): the
	// endpoint and login that reported it, the machine it ran on, and the
	// fleet key its branch names. Never written to pool_usage.
	EndpointID string `json:"-"`
	Login      string `json:"-"`
	Node       string `json:"-"`
	Session    string `json:"-"`
}

// Tokens is what a budget counts: input + cache writes + output.
func (u PoolUsage) Tokens() int64 { return u.In + u.CacheWrite + u.Out }

// ErrPoolUsageNoPrincipal refuses a row with no person: the pool has no
// ownerless usage, so one is a bug upstream, never a row.
var ErrPoolUsageNoPrincipal = errors.New("pool usage needs a principal")

func (s *Store) ensurePoolUsage() error {
	if _, err := s.write.Exec(s.d.ddl(poolUsageSchema)); err != nil {
		return fmt.Errorf("create pool usage table: %w", err)
	}
	// A service run's tenant (claude-fleet#4006); the org and pool (task PNWW).
	for _, c := range []string{"tenant", "org_id", "pool_id"} {
		if err := s.addColumn("pool_usage", c, "TEXT NOT NULL DEFAULT ''"); err != nil {
			return err
		}
	}
	if _, err := s.write.Exec(`CREATE INDEX IF NOT EXISTS pool_usage_org_at ON pool_usage(org_id, at_unix)`); err != nil {
		return err
	}
	// Where it was served (task PNWW): every older row is the subscription pool.
	if err := s.addColumn("pool_usage", "source", "TEXT NOT NULL DEFAULT 'subscription'"); err != nil {
		return err
	}
	// A person's budget is summed from their rows of the last week on every
	// pool request — twice: the credential proxy's resolve and its usage report
	// (PersonUsageSince), and a trial member's limits since the trial began
	// (PersonModelUsageSince). On (principal, at_unix) each sum fetched every
	// row from the table — 69 billion rows in 33 days, ~24k a second
	// (claude-fleet#5749). This index holds every column those sums and
	// SvcUsageSince read, so they are answered from the index alone.
	_, err := s.write.Exec(`CREATE INDEX IF NOT EXISTS pool_usage_principal_at_sums ON pool_usage(principal, at_unix,
		provider, model, tenant, tokens_in, cache_write, cache_read, tokens_out, requests)`)
	return err
}

// UsageSourceBedrock is a pool_usage row the Bedrock fallback served (task
// PNWW); SourceSubscription is every other.
const UsageSourceBedrock = "bedrock"

// ValidUsageSource is a source a usage row may carry ("" = subscription).
func ValidUsageSource(v string) bool {
	return v == "" || v == SourceSubscription || v == UsageSourceBedrock
}

// SourceModelUsageSince sums every person's rows of one source at or after
// since, per (provider, model) — what the Bedrock cap prices (task PNWW).
func (s *Store) SourceModelUsageSince(source string, since time.Time) ([]PersonModelUsage, error) {
	rows, err := s.write.Query(`SELECT provider, model, SUM(tokens_in), SUM(cache_write), SUM(cache_read), SUM(tokens_out)
		FROM pool_usage WHERE source = ? AND at_unix >= ? GROUP BY provider, model ORDER BY provider, model`,
		source, since.Unix())
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []PersonModelUsage
	for rows.Next() {
		var r PersonModelUsage
		if err := rows.Scan(&r.Provider, &r.Model, &r.In, &r.CacheWrite, &r.CacheRead, &r.Out); err != nil {
			return nil, err
		}
		out = append(out, r)
	}
	return out, rows.Err()
}

// SourceUsage is one source's share of the rows since some time.
type SourceUsage struct {
	Source   string `json:"source"`
	Tokens   int64  `json:"tokens"`
	Requests int64  `json:"requests"`
}

// PoolUsageBySource sums every row since since by its source (task PNWW).
func (s *Store) PoolUsageBySource(since time.Time) ([]SourceUsage, error) {
	rows, err := s.write.Query(`SELECT source, SUM(tokens_in + cache_write + tokens_out), SUM(requests) FROM pool_usage
		WHERE at_unix >= ? GROUP BY source ORDER BY source`, since.Unix())
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []SourceUsage
	for rows.Next() {
		var u SourceUsage
		if err := rows.Scan(&u.Source, &u.Tokens, &u.Requests); err != nil {
			return nil, err
		}
		out = append(out, u)
	}
	return out, rows.Err()
}

// AddPoolUsage writes one row. A row with nothing in it is skipped.
func (s *Store) AddPoolUsage(u PoolUsage) error {
	if strings.TrimSpace(u.Principal) == "" {
		return ErrPoolUsageNoPrincipal
	}
	if u.Tokens() <= 0 && u.CacheRead <= 0 {
		return nil
	}
	if u.Requests <= 0 {
		u.Requests = 1
	}
	if u.Source == "" {
		u.Source = SourceSubscription
	}
	if err := s.stampPoolUsage(&u); err != nil {
		return err
	}
	_, err := s.write.Exec(`INSERT INTO pool_usage (principal, worker_id, account, provider, model,
		tokens_in, cache_write, cache_read, tokens_out, requests, at_unix, repo, issue, tenant, org_id, pool_id, source)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
		u.Principal, u.WorkerID, u.Account, u.Provider, u.Model,
		u.In, u.CacheWrite, u.CacheRead, u.Out, u.Requests, u.At.Unix(), u.Repo, u.Issue, u.Tenant, u.OrgID, u.PoolID, u.Source)
	return err
}

// PoolUsageFor lists principal's rows with since ≤ at < until, oldest first;
// principal "" is everyone, a zero until is now and onward.
func (s *Store) PoolUsageFor(principal string, since, until time.Time) ([]PoolUsage, error) {
	q := `SELECT principal, worker_id, account, provider, model, tokens_in, cache_write, cache_read,
		tokens_out, requests, at_unix, repo, issue, tenant, org_id, pool_id, source FROM pool_usage WHERE at_unix >= ?`
	args := []any{since.Unix()}
	if !until.IsZero() {
		q += ` AND at_unix < ?`
		args = append(args, until.Unix())
	}
	if principal != "" {
		q += ` AND principal = ?`
		args = append(args, principal)
	}
	rows, err := s.write.Query(q+` ORDER BY at_unix, id`, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []PoolUsage
	for rows.Next() {
		var u PoolUsage
		var at int64
		if err := rows.Scan(&u.Principal, &u.WorkerID, &u.Account, &u.Provider, &u.Model, &u.In, &u.CacheWrite,
			&u.CacheRead, &u.Out, &u.Requests, &at, &u.Repo, &u.Issue, &u.Tenant, &u.OrgID, &u.PoolID, &u.Source); err != nil {
			return nil, err
		}
		u.At = time.Unix(at, 0).UTC()
		out = append(out, u)
	}
	return out, rows.Err()
}

// PoolUsageFirst is when the hub recorded its first pool row, anyone's — the
// day pool_usage began (claude-fleet#3226). ok false = nothing recorded yet. A
// window that starts before it was not fully recorded (claude-fleet#3230).
func (s *Store) PoolUsageFirst() (first time.Time, ok bool, err error) {
	var at sql.NullInt64
	if err := s.write.QueryRow(`SELECT MIN(at_unix) FROM pool_usage`).Scan(&at); err != nil {
		return time.Time{}, false, err
	}
	if !at.Valid {
		return time.Time{}, false, nil
	}
	return time.Unix(at.Int64, 0).UTC(), true, nil
}

// PoolUsageLastAt is principal's newest pool row at or after since — zero
// when there is none (claude-fleet#3233, the pool_usage_silent sweep). Rides
// the (principal, at_unix) index.
func (s *Store) PoolUsageLastAt(principal string, since time.Time) (time.Time, error) {
	var at sql.NullInt64
	if err := s.write.QueryRow(`SELECT MAX(at_unix) FROM pool_usage WHERE principal = ? AND at_unix >= ?`,
		principal, since.Unix()).Scan(&at); err != nil {
		return time.Time{}, err
	}
	if !at.Valid {
		return time.Time{}, nil
	}
	return time.Unix(at.Int64, 0).UTC(), nil
}

// LeaseForWorker is the (repo, issue) worker holds a live lease on at at —
// the task a pool request is filed under. ok false = it holds none (a scratch,
// the orchestrator, a session whose lease lapsed).
func (s *Store) LeaseForWorker(workerID string, at time.Time) (repo string, issue int, ok bool, err error) {
	if workerID == "" {
		return "", 0, false, nil
	}
	rows, err := s.read.Query(`SELECT `+leaseReadCols+` FROM fleet_leases WHERE worker_id = ?`, workerID)
	if err != nil {
		return "", 0, false, err
	}
	defer rows.Close()
	var best Lease
	for rows.Next() {
		l, err := scanLease(rows)
		if err != nil {
			return "", 0, false, err
		}
		// the newest live one, should a worker ever hold two
		if l.ExpiresAt.After(at) && (!ok || l.AcquiredAt.After(best.AcquiredAt)) {
			best, ok = l, true
		}
	}
	if err := rows.Err(); err != nil {
		return "", 0, false, err
	}
	return best.Repo, best.Issue, ok, nil
}

// PoolUsageByWorker sums every row since `since` by its session (worker_id),
// anyone's — what each session has used (claude-fleet#3377). Rows on no
// session are left out; a caller cuts the answer to the sessions it may show.
func (s *Store) PoolUsageByWorker(since time.Time) (map[string]int64, error) {
	rows, err := s.write.Query(`SELECT worker_id, SUM(tokens_in + cache_write + tokens_out) FROM pool_usage
		WHERE at_unix >= ? AND worker_id != '' GROUP BY worker_id`, since.Unix())
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := map[string]int64{}
	for rows.Next() {
		var wid string
		var n int64
		if err := rows.Scan(&wid, &n); err != nil {
			return nil, err
		}
		out[wid] = n
	}
	return out, rows.Err()
}
