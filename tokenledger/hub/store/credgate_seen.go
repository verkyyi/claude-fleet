package store

import (
	"errors"
	"fmt"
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
// touches it: one new table, nothing else changed.
const credgateSeenSchema = `
CREATE TABLE IF NOT EXISTS credgate_seen (
  ns    TEXT NOT NULL,
  k     TEXT NOT NULL,
  until TEXT NOT NULL,
  PRIMARY KEY (ns, k)
);`

func (s *Store) ensureCredgateSeen() error {
	if _, err := s.write.Exec(s.d.ddl(credgateSeenSchema)); err != nil {
		return fmt.Errorf("create credgate_seen: %w", err)
	}
	return nil
}

// ErrSeenFull is a namespace holding its limit of live rows: a new one is
// refused rather than an old one forgotten (one caller filling its own share
// never reaches another's).
var ErrSeenFull = errors.New("credgate_seen: this namespace is full")

// SpendCredgateSeen records (ns, k) until `until` and says whether it was
// fresh: false when a live row for it is already there (a replay). A row past
// its until counts as gone. max > 0 bounds the live rows of ns (ErrSeenFull).
// Two replicas spending the same key at once: one insert wins, the other
// reads false.
func (s *Store) SpendCredgateSeen(ns, k string, until, now time.Time, max int) (bool, error) {
	if ns == "" || k == "" {
		return false, errors.New("credgate_seen: a namespace and a key")
	}
	if max > 0 {
		var n int
		if err := s.write.QueryRow(`SELECT COUNT(*) FROM (SELECT 1 FROM credgate_seen WHERE ns = ? AND until > ? LIMIT ?) live`,
			ns, cgTime(now), max).Scan(&n); err != nil {
			return false, err
		}
		if n >= max {
			return false, ErrSeenFull
		}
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

// MarkCredgateSeen records (ns, k) until `until`, keeping a later until
// already there.
func (s *Store) MarkCredgateSeen(ns, k string, until time.Time) error {
	if ns == "" || k == "" {
		return errors.New("credgate_seen: a namespace and a key")
	}
	_, err := s.write.Exec(`INSERT INTO credgate_seen (ns, k, until) VALUES (?, ?, ?)
		ON CONFLICT (ns, k) DO UPDATE SET until = excluded.until WHERE credgate_seen.until < excluded.until`,
		ns, k, cgTime(until))
	return err
}

// CredgateSeen says whether (ns, k) has a live row at now.
func (s *Store) CredgateSeen(ns, k string, now time.Time) (bool, error) {
	var n int
	err := s.write.QueryRow(`SELECT COUNT(*) FROM credgate_seen WHERE ns = ? AND k = ? AND until > ?`, ns, k, cgTime(now)).Scan(&n)
	return n > 0, err
}

// PruneCredgateSeen drops every row past its until.
func (s *Store) PruneCredgateSeen(now time.Time) (int, error) {
	res, err := s.write.Exec(`DELETE FROM credgate_seen WHERE until <= ?`, cgTime(now))
	if err != nil {
		return 0, err
	}
	n, err := res.RowsAffected()
	return int(n), err
}
