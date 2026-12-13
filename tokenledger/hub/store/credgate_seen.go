package store

import (
	"errors"
	"fmt"
	"strings"
	"time"
)

// credgate_seen (docs/dev/CRED-GATEWAY.md §7 ⑤b) is what a credential
// gateway core has seen and must remember for a while, across a restart and
// across every replica on the same database: a signed claim's nonce, spent
// once per caller (the replay cache, namespace "jti:<caller>"), and what a
// session pass was handed — a source its session was bound to, the Bedrock
// fallback (namespace "pass:<id>", the usage callback's check). Each row
// lives until its `until`; only `ccquota credgate serve` writes, reads and
// prunes it. An embedded hub creates it with the rest of its schema and never
// touches it: one new table (and its index on until, for the prune), nothing
// else changed. A caller's share of it is counted by the server in memory
// (credgate/server spend): the table is only ever asked one key at a time.
const credgateSeenSchema = `
CREATE TABLE IF NOT EXISTS credgate_seen (
  ns    TEXT NOT NULL,
  k     TEXT NOT NULL,
  until TEXT NOT NULL,
  PRIMARY KEY (ns, k)
);
CREATE INDEX IF NOT EXISTS credgate_seen_until ON credgate_seen (until);`

func (s *Store) ensureCredgateSeen() error {
	for _, stmt := range strings.Split(credgateSeenSchema, ";") {
		if strings.TrimSpace(stmt) == "" {
			continue
		}
		if _, err := s.write.Exec(s.d.ddl(stmt)); err != nil {
			return fmt.Errorf("create credgate_seen: %w", err)
		}
	}
	return nil
}

// SpendCredgateSeen records (ns, k) until `until` and says whether it was
// fresh: false when a live row for it is already there (a replay). A row past
// its until counts as gone. One statement, one key: two spends of the same
// key at once — on one store or on two replicas of one database — and one
// insert wins, the other reads false.
func (s *Store) SpendCredgateSeen(ns, k string, until, now time.Time) (bool, error) {
	if err := credgateSeenKey(ns, k); err != nil {
		return false, err
	}
	res, err := s.write.Exec(`INSERT INTO credgate_seen (ns, k, until) VALUES (?, ?, ?)
		ON CONFLICT (ns, k) DO UPDATE SET until = excluded.until WHERE credgate_seen.until <= ?`,
		ns, k, cgTime(until), cgTime(now))
	if err != nil {
		return false, err
	}
	n, err := res.RowsAffected()
	if err != nil {
		return false, err
	}
	return n == 1, nil
}

// CredgateSeenCounts is the live rows of every namespace starting with
// prefix: the server reads it once at start, then counts in memory.
func (s *Store) CredgateSeenCounts(prefix string, now time.Time) (map[string]int, error) {
	rows, err := s.write.Query(`SELECT ns, COUNT(*) FROM credgate_seen WHERE ns LIKE ? ESCAPE '\' AND until > ? GROUP BY ns`,
		strings.NewReplacer(`\`, `\\`, `%`, `\%`, `_`, `\_`).Replace(prefix)+"%", cgTime(now))
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := map[string]int{}
	for rows.Next() {
		var ns string
		var n int
		if err := rows.Scan(&ns, &n); err != nil {
			return nil, err
		}
		out[ns] = n
	}
	return out, rows.Err()
}

// MarkCredgateSeen records (ns, k) until `until`, keeping a later until
// already there.
func (s *Store) MarkCredgateSeen(ns, k string, until time.Time) error {
	if err := credgateSeenKey(ns, k); err != nil {
		return err
	}
	_, err := s.write.Exec(`INSERT INTO credgate_seen (ns, k, until) VALUES (?, ?, ?)
		ON CONFLICT (ns, k) DO UPDATE SET until = excluded.until WHERE credgate_seen.until < excluded.until`,
		ns, k, cgTime(until))
	return err
}

// credgateSeenKey refuses a row no database of ours could hold the same way:
// an empty namespace or key, or one with a NUL byte — Postgres refuses it in
// TEXT, so a key that writes on SQLite would fail on Postgres (the usage
// marks did, until they were spelled without NUL). Refused on both, so a
// SQLite test sees what Postgres would do.
func credgateSeenKey(ns, k string) error {
	if ns == "" || k == "" {
		return errors.New("credgate_seen: a namespace and a key")
	}
	if strings.ContainsRune(ns, 0) || strings.ContainsRune(k, 0) {
		return errors.New("credgate_seen: a namespace or key holds a NUL byte")
	}
	return nil
}

// CredgateSeen says whether (ns, k) has a live row at now. A key this
// database cannot store (NUL on Postgres) has no row: false, without asking
// — a row written before NUL keys were refused is still read on SQLite.
func (s *Store) CredgateSeen(ns, k string, now time.Time) (bool, error) {
	if !s.d.storesText(ns) || !s.d.storesText(k) {
		return false, nil
	}
	var n int
	err := s.write.QueryRow(`SELECT COUNT(*) FROM credgate_seen WHERE ns = ? AND k = ? AND until > ?`, ns, k, cgTime(now)).Scan(&n)
	return n > 0, err
}

// PruneCredgateSeen drops every row past its until and says how many went
// from each namespace.
func (s *Store) PruneCredgateSeen(now time.Time) (map[string]int, error) {
	rows, err := s.write.Query(`DELETE FROM credgate_seen WHERE until <= ? RETURNING ns`, cgTime(now))
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := map[string]int{}
	for rows.Next() {
		var ns string
		if err := rows.Scan(&ns); err != nil {
			return nil, err
		}
		out[ns]++
	}
	return out, rows.Err()
}
