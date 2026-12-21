package store

import (
	"fmt"
	"strings"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate/corestore"
)

const fleetCodexAffinitySchema = `CREATE TABLE IF NOT EXISTS fleet_codex_affinity (
 worker_id TEXT NOT NULL,
 reference TEXT NOT NULL,
 owner TEXT NOT NULL,
 account TEXT NOT NULL,
 credential_id TEXT NOT NULL,
 account_key TEXT NOT NULL,
 ambiguous INTEGER NOT NULL DEFAULT 0,
 expires_at TEXT NOT NULL,
 PRIMARY KEY (worker_id, reference)
);`

type CodexAffinity = corestore.CodexAffinity

// RecordCodexAffinity never reassigns a reference. A collision across account
// identities poisons it instead of letting one concurrent response win.
func (s *Store) RecordCodexAffinity(worker string, refs []string, a CodexAffinity, now time.Time) error {
	refs = uniqueAffinityReferences(refs)
	if len(refs) == 0 {
		return nil
	}
	// In batches inside one transaction: a single statement with every
	// reference (up to credproxy.MaxCodexReferences × 7 placeholders) binds in
	// quadratic time on the embedded SQLite driver — seconds for a full set.
	tx, err := s.write.Begin()
	if err != nil {
		return err
	}
	defer func() { _ = tx.Rollback() }()
	expires := now.Add(30 * 24 * time.Hour).UTC().Format(sessRFC)
	for len(refs) > 0 {
		n := min(len(refs), codexAffinityBatch)
		args := make([]any, 0, n*7)
		for _, ref := range refs[:n] {
			args = append(args, worker, ref, a.Owner, a.Account, a.CredentialID, a.AccountKey, expires)
		}
		refs = refs[n:]
		if _, err := tx.Exec(`INSERT INTO fleet_codex_affinity (worker_id,reference,owner,account,credential_id,account_key,expires_at) VALUES `+
			strings.TrimSuffix(strings.Repeat("(?,?,?,?,?,?,?),", n), ",")+` ON CONFLICT (worker_id,reference) DO UPDATE SET
 ambiguous=CASE WHEN fleet_codex_affinity.credential_id=excluded.credential_id AND fleet_codex_affinity.owner=excluded.owner AND fleet_codex_affinity.account_key=excluded.account_key
 THEN fleet_codex_affinity.ambiguous ELSE 1 END, expires_at=excluded.expires_at`, args...); err != nil {
			return err
		}
	}
	// Keep expired identities as tombstones: deleting one would let a reused
	// provider reference become silently associated with a different account.
	return tx.Commit()
}

// codexAffinityBatch is how many references one statement carries.
const codexAffinityBatch = 256

func (s *Store) CodexAffinityFor(worker string, refs []string, now time.Time) (CodexAffinity, error) {
	refs = uniqueAffinityReferences(refs)
	result, count, err := s.CodexAffinityRecorded(worker, refs, now)
	if err != nil {
		return result, err
	}
	if len(refs) == 0 || count != len(refs) {
		return result, corestore.ErrUnknownReference
	}
	return result, nil
}

func (s *Store) CodexAffinityRecorded(worker string, refs []string, now time.Time) (CodexAffinity, int, error) {
	refs = uniqueAffinityReferences(refs)
	var result CodexAffinity
	count := 0
	for rest := refs; len(rest) > 0; {
		n := min(len(rest), codexAffinityBatch)
		args := make([]any, 0, n+1)
		args = append(args, worker)
		for _, ref := range rest[:n] {
			args = append(args, ref)
		}
		rest = rest[n:]
		if err := s.codexAffinityRows(args, n, now, &result, &count); err != nil {
			return result, count, err
		}
	}
	return result, count, nil
}

func (s *Store) CodexWorkerOrigin(worker string, now time.Time) (CodexAffinity, error) {
	var result CodexAffinity
	rows, err := s.write.Query(`SELECT DISTINCT owner,account,credential_id,account_key,ambiguous FROM fleet_codex_affinity WHERE worker_id=? AND expires_at>?`,
		worker, now.UTC().Format(sessRFC))
	if err != nil {
		return result, fmt.Errorf("reference_store_unavailable")
	}
	defer rows.Close()
	n := 0
	for rows.Next() {
		var a CodexAffinity
		var ambiguous int
		if err := rows.Scan(&a.Owner, &a.Account, &a.CredentialID, &a.AccountKey, &ambiguous); err != nil {
			return result, fmt.Errorf("reference_store_unavailable")
		}
		if ambiguous != 0 {
			return result, corestore.ErrAmbiguousReference
		}
		if n > 0 && (a.Owner != result.Owner || a.CredentialID != result.CredentialID || a.AccountKey != result.AccountKey) {
			return result, corestore.ErrMixedAccounts
		}
		result = a
		n++
	}
	if rows.Err() != nil {
		return result, fmt.Errorf("reference_store_unavailable")
	}
	if n == 0 {
		return result, corestore.ErrUnknownReference
	}
	return result, nil
}

// codexAffinityRows folds one batch of references into result: every one
// live, none ambiguous, all one account.
func (s *Store) codexAffinityRows(args []any, n int, now time.Time, result *CodexAffinity, count *int) error {
	rows, err := s.write.Query(`SELECT owner,account,credential_id,account_key,ambiguous,expires_at FROM fleet_codex_affinity WHERE worker_id=? AND reference IN (`+
		strings.TrimSuffix(strings.Repeat("?,", n), ",")+")", args...)
	if err != nil {
		return fmt.Errorf("reference_store_unavailable")
	}
	defer rows.Close()
	for rows.Next() {
		var a CodexAffinity
		var ambiguous int
		var expiry string
		if err := rows.Scan(&a.Owner, &a.Account, &a.CredentialID, &a.AccountKey, &ambiguous, &expiry); err != nil {
			return fmt.Errorf("reference_store_unavailable")
		}
		until, err := time.Parse(time.RFC3339, expiry)
		if err != nil || !until.After(now) {
			return corestore.ErrExpiredReference
		}
		if ambiguous != 0 {
			return corestore.ErrAmbiguousReference
		}
		if *count > 0 && (a.Owner != result.Owner || a.CredentialID != result.CredentialID || a.AccountKey != result.AccountKey) {
			return corestore.ErrMixedAccounts
		}
		*result = a
		*count++
	}
	if rows.Err() != nil {
		return corestore.ErrUnknownReference
	}
	return nil
}

func uniqueAffinityReferences(refs []string) []string {
	seen := map[string]bool{}
	out := make([]string, 0, len(refs))
	for _, ref := range refs {
		if !seen[ref] {
			seen[ref] = true
			out = append(out, ref)
		}
	}
	return out
}
