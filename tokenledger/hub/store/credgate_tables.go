package store

import (
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"time"
	"unicode/utf8"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate/corestore"
)

// The credential gateway core's own tables (docs/dev/CRED-GATEWAY.md P1 ②):
// its callers and their keys, the source policies and budget rules callers
// push, and its event outbox. Only a remote core (P1 ③) reads them; an
// embedded core keeps reading the hub's fleet_settings, so on a hub these are
// created and stay empty. New tables only — no existing table is touched.
const credgateSchema = `
CREATE TABLE IF NOT EXISTS credgate_callers (
  id         TEXT PRIMARY KEY,
  name       TEXT NOT NULL DEFAULT '',
  public_key TEXT NOT NULL DEFAULT '',
  subjects   TEXT NOT NULL DEFAULT '[]',
  scopes     TEXT NOT NULL DEFAULT '[]',
  sources    TEXT NOT NULL DEFAULT '[]',
  budgets    TEXT NOT NULL DEFAULT '[]',
  tenants    TEXT NOT NULL DEFAULT '[]',
  fallback   TEXT NOT NULL DEFAULT '',
  enabled    INTEGER NOT NULL DEFAULT 1,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS credgate_caller_keys (
  prefix     TEXT PRIMARY KEY,
  caller_id  TEXT NOT NULL,
  key_sha256 TEXT NOT NULL UNIQUE,
  created_at TEXT NOT NULL,
  expires_at TEXT,
  revoked_at TEXT
);
CREATE INDEX IF NOT EXISTS credgate_caller_keys_caller ON credgate_caller_keys(caller_id);
CREATE TABLE IF NOT EXISTS credgate_policies (
  doc_key    TEXT PRIMARY KEY,
  body       TEXT NOT NULL,
  version    INTEGER NOT NULL,
  updated_at TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS credgate_budgets (
  doc_key    TEXT PRIMARY KEY,
  body       TEXT NOT NULL,
  version    INTEGER NOT NULL,
  updated_at TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS credgate_policies_version ON credgate_policies(version);
CREATE INDEX IF NOT EXISTS credgate_budgets_version ON credgate_budgets(version);
CREATE TABLE IF NOT EXISTS credgate_doc_floor (
  half    TEXT PRIMARY KEY,
  version INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS credgate_events (
  id   INTEGER PRIMARY KEY AUTOINCREMENT,
  at   TEXT NOT NULL,
  kind TEXT NOT NULL,
  body TEXT NOT NULL DEFAULT ''
);
CREATE INDEX IF NOT EXISTS credgate_events_at ON credgate_events(at);`

// cgTime is fixed-width UTC, so the columns compare as time does in SQL on
// both databases (RFC3339Nano trims trailing zeros and would not).
const cgTimeLayout = "2006-01-02T15:04:05.000000000Z"

func cgTime(t time.Time) string { return t.UTC().Format(cgTimeLayout) }

func cgTimePtr(t *time.Time) any {
	if t == nil {
		return nil
	}
	return cgTime(*t)
}

func (s *Store) ensureCredgate() error {
	if _, err := s.write.Exec(s.d.ddl(credgateSchema)); err != nil {
		return fmt.Errorf("create credgate tables: %w", err)
	}
	return nil
}

var _ corestore.CallerStore = (*Store)(nil)

// ---- credgate_callers

func jsonList(v []string) string {
	if v == nil {
		v = []string{}
	}
	b, _ := json.Marshal(v)
	return string(b)
}

func parseList(v string) ([]string, error) {
	var out []string
	if err := json.Unmarshal([]byte(v), &out); err != nil {
		return nil, err
	}
	if len(out) == 0 {
		return nil, nil
	}
	return out, nil
}

// PutCredgateCaller writes caller c whole, keeping the row's created_at when
// it already exists.
func (s *Store) PutCredgateCaller(c corestore.Caller, at time.Time) error {
	if c.ID == "" {
		return errors.New("caller needs an id")
	}
	enabled := 0
	if c.Enabled {
		enabled = 1
	}
	_, err := s.write.Exec(`INSERT INTO credgate_callers
		(id, name, public_key, subjects, scopes, sources, budgets, tenants, fallback, enabled, created_at, updated_at)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
		ON CONFLICT(id) DO UPDATE SET name = excluded.name, public_key = excluded.public_key,
		subjects = excluded.subjects, scopes = excluded.scopes, sources = excluded.sources,
		budgets = excluded.budgets, tenants = excluded.tenants, fallback = excluded.fallback,
		enabled = excluded.enabled, updated_at = excluded.updated_at`,
		c.ID, c.Name, c.PublicKey, jsonList(c.Subjects), jsonList(c.Scopes), jsonList(c.Sources),
		jsonList(c.Budgets), jsonList(c.Tenants), "", enabled, cgTime(at), cgTime(at))
	return err
}

const credgateCallerCols = `id, name, public_key, subjects, scopes, sources, budgets, tenants, fallback, enabled, created_at, updated_at`

func scanCredgateCaller(sc interface{ Scan(...any) error }) (corestore.Caller, error) {
	var c corestore.Caller
	// fallback: the column stays (no migration), read by nothing — a
	// caller's Bedrock fallback was never a route's (CRED-GATEWAY.md §7 ⑤a)
	var subjects, scopes, sources, budgets, tenants, fallback, created, updated string
	var enabled int
	if err := sc.Scan(&c.ID, &c.Name, &c.PublicKey, &subjects, &scopes, &sources, &budgets, &tenants,
		&fallback, &enabled, &created, &updated); err != nil {
		return c, err
	}
	c.Enabled = enabled != 0
	for _, f := range []struct {
		dst *[]string
		src string
	}{{&c.Subjects, subjects}, {&c.Scopes, scopes}, {&c.Sources, sources}, {&c.Budgets, budgets}, {&c.Tenants, tenants}} {
		v, err := parseList(f.src)
		if err != nil {
			return c, fmt.Errorf("caller %s: %w", c.ID, err)
		}
		*f.dst = v
	}
	c.CreatedAt, _ = time.Parse(rfc, created)
	c.UpdatedAt, _ = time.Parse(rfc, updated)
	return c, nil
}

// CredgateCaller is one caller (ErrNoCaller when there is none).
func (s *Store) CredgateCaller(id string) (*corestore.Caller, error) {
	c, err := scanCredgateCaller(s.write.QueryRow(`SELECT `+credgateCallerCols+` FROM credgate_callers WHERE id = ?`, id))
	if errors.Is(err, sql.ErrNoRows) {
		return nil, corestore.ErrNoCaller
	}
	if err != nil {
		return nil, err
	}
	return &c, nil
}

// CredgateCallers lists every caller by id.
func (s *Store) CredgateCallers() ([]corestore.Caller, error) {
	rows, err := s.write.Query(`SELECT ` + credgateCallerCols + ` FROM credgate_callers ORDER BY id`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []corestore.Caller
	for rows.Next() {
		c, err := scanCredgateCaller(rows)
		if err != nil {
			return nil, err
		}
		out = append(out, c)
	}
	return out, rows.Err()
}

// ---- credgate_caller_keys

// AddCredgateCallerKey records a minted key: its caller must exist and hold
// fewer than corestore.MaxLiveCallerKeys live keys at k.CreatedAt.
func (s *Store) AddCredgateCallerKey(k corestore.CallerKey) error {
	if k.Prefix == "" || k.SHA256 == "" || k.CallerID == "" {
		return errors.New("caller key needs a prefix, a hash and a caller")
	}
	if k.CreatedAt.IsZero() {
		k.CreatedAt = time.Now()
	}
	tx, err := s.write.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if err := s.d.lockKey(tx, "credgate_caller_keys", "credgate_caller_keys:"+k.CallerID); err != nil {
		return err
	}
	var one int
	if err := tx.QueryRow(`SELECT 1 FROM credgate_callers WHERE id = ?`, k.CallerID).Scan(&one); err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return corestore.ErrNoCaller
		}
		return err
	}
	var live int
	if err := tx.QueryRow(`SELECT COUNT(*) FROM credgate_caller_keys WHERE caller_id = ? AND revoked_at IS NULL
		AND (expires_at IS NULL OR expires_at > ?)`, k.CallerID, cgTime(k.CreatedAt)).Scan(&live); err != nil {
		return err
	}
	if live >= corestore.MaxLiveCallerKeys {
		return corestore.ErrCallerKeyLimit
	}
	if _, err := tx.Exec(`INSERT INTO credgate_caller_keys (prefix, caller_id, key_sha256, created_at, expires_at, revoked_at)
		VALUES (?, ?, ?, ?, ?, NULL)`, k.Prefix, k.CallerID, k.SHA256, cgTime(k.CreatedAt), cgTimePtr(k.ExpiresAt)); err != nil {
		return err
	}
	return tx.Commit()
}

const credgateKeyCols = `prefix, caller_id, key_sha256, created_at, expires_at, revoked_at`

func scanCredgateKey(sc interface{ Scan(...any) error }) (corestore.CallerKey, error) {
	var k corestore.CallerKey
	var created string
	var expires, revoked sql.NullString
	if err := sc.Scan(&k.Prefix, &k.CallerID, &k.SHA256, &created, &expires, &revoked); err != nil {
		return k, err
	}
	k.CreatedAt, _ = time.Parse(rfc, created)
	k.ExpiresAt, k.RevokedAt = parseTimePtr(expires), parseTimePtr(revoked)
	return k, nil
}

// CredgateCallerKeyBySHA is the key whose whole-key sha256 is sha, revoked or
// not (ErrNoCallerKey when none) — the caller decides with Live.
func (s *Store) CredgateCallerKeyBySHA(sha string) (*corestore.CallerKey, error) {
	k, err := scanCredgateKey(s.write.QueryRow(`SELECT `+credgateKeyCols+` FROM credgate_caller_keys WHERE key_sha256 = ?`, sha))
	if errors.Is(err, sql.ErrNoRows) {
		return nil, corestore.ErrNoCallerKey
	}
	if err != nil {
		return nil, err
	}
	return &k, nil
}

// CredgateCallerKeyDigests is every key the core has — live, revoked or run
// out — as its SHA-256 → its prefix: the server keeps it in memory so a key
// it has never seen costs no row read (⑤b review).
func (s *Store) CredgateCallerKeyDigests() (map[string]string, error) {
	rows, err := s.write.Query(`SELECT key_sha256, prefix FROM credgate_caller_keys`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := map[string]string{}
	for rows.Next() {
		var sha, pfx string
		if err := rows.Scan(&sha, &pfx); err != nil {
			return nil, err
		}
		out[sha] = pfx
	}
	return out, rows.Err()
}

// CredgateCallerKeys lists a caller's keys, oldest first.
func (s *Store) CredgateCallerKeys(callerID string) ([]corestore.CallerKey, error) {
	rows, err := s.write.Query(`SELECT `+credgateKeyCols+` FROM credgate_caller_keys WHERE caller_id = ?
		ORDER BY created_at, prefix`, callerID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []corestore.CallerKey
	for rows.Next() {
		k, err := scanCredgateKey(rows)
		if err != nil {
			return nil, err
		}
		out = append(out, k)
	}
	return out, rows.Err()
}

// RevokeCredgateCallerKey revokes a key by prefix; false when it was unknown
// or already revoked.
func (s *Store) RevokeCredgateCallerKey(prefix string, at time.Time) (bool, error) {
	res, err := s.write.Exec(`UPDATE credgate_caller_keys SET revoked_at = ? WHERE prefix = ? AND revoked_at IS NULL`,
		cgTime(at), prefix)
	if err != nil {
		return false, err
	}
	n, err := res.RowsAffected()
	return n == 1, err
}

// ---- credgate_policies · credgate_budgets: pushed documents

// putCredgateDoc replaces table's document d.Key when d.Version is above the
// stored one. An equal version carrying the same body is a retry: not
// applied, no error. Anything else is ErrStaleDoc.
func (s *Store) putCredgateDoc(table string, d corestore.Doc) (bool, error) {
	if d.Key == "" {
		return false, errors.New("document needs a key")
	}
	if d.Body == "" {
		return false, errors.New("document needs a body") // an empty body is a dropped document's mark
	}
	if d.UpdatedAt.IsZero() {
		d.UpdatedAt = time.Now()
	}
	// a version below the table's floor is a read older than a whole pass
	// the core already took (SetCredgateDocFloor): stale, in the same
	// statement as the write
	res, err := s.write.Exec(`INSERT INTO `+table+` (doc_key, body, version, updated_at) SELECT ?, ?, ?, ?
		WHERE ? >= COALESCE((SELECT version FROM credgate_doc_floor WHERE half = ?), 0)
		ON CONFLICT(doc_key) DO UPDATE SET body = excluded.body, version = excluded.version, updated_at = excluded.updated_at
		WHERE `+table+`.version < excluded.version`, d.Key, d.Body, d.Version, cgTime(d.UpdatedAt), d.Version, table)
	if err != nil {
		return false, err
	}
	if n, err := res.RowsAffected(); err != nil || n == 1 {
		return n == 1, err
	}
	cur, err := s.credgateDocRow(table, d.Key)
	if err != nil {
		return false, err
	}
	if cur != nil && cur.Version == d.Version && cur.Body == d.Body {
		return false, nil
	}
	return false, corestore.ErrStaleDoc
}

// A dropped document stays as its tombstone: an empty body at the version it
// was dropped at (deleteCredgateDoc), so a push from a pass that read before
// the drop — a version no higher — is refused as stale instead of bringing it
// back; a push above it replaces it. Readers never see a tombstone.

func (s *Store) credgateDoc(table, key string) (*corestore.Doc, error) {
	d, err := s.credgateDocRow(table, key)
	if d != nil && d.Body == "" {
		return nil, err
	}
	return d, err
}

// credgateDocRow is the row, a tombstone too.
func (s *Store) credgateDocRow(table, key string) (*corestore.Doc, error) {
	var d corestore.Doc
	var at string
	err := s.write.QueryRow(`SELECT doc_key, body, version, updated_at FROM `+table+` WHERE doc_key = ?`, key).
		Scan(&d.Key, &d.Body, &d.Version, &at)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	d.UpdatedAt, _ = time.Parse(rfc, at)
	return &d, nil
}

func (s *Store) credgateDocs(table, prefix string) ([]corestore.Doc, error) {
	q, args := `SELECT doc_key, body, version, updated_at FROM `+table, []any{}
	if prefix != "" {
		// substr counts characters on both databases.
		q += ` WHERE substr(doc_key, 1, ?) = ? AND body <> ''`
		args = append(args, utf8.RuneCountInString(prefix), prefix)
	} else {
		q += ` WHERE body <> ''`
	}
	rows, err := s.write.Query(q+` ORDER BY doc_key`, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []corestore.Doc
	for rows.Next() {
		var d corestore.Doc
		var at string
		if err := rows.Scan(&d.Key, &d.Body, &d.Version, &at); err != nil {
			return nil, err
		}
		d.UpdatedAt, _ = time.Parse(rfc, at)
		out = append(out, d)
	}
	return out, rows.Err()
}

func (s *Store) deleteCredgateDoc(table, key string, version int64) (bool, error) {
	res, err := s.write.Exec(`UPDATE `+table+` SET body = '', version = ?, updated_at = ?
		WHERE doc_key = ? AND body <> '' AND version < ?
		AND ? >= COALESCE((SELECT version FROM credgate_doc_floor WHERE half = ?), 0)`, version, cgTime(time.Now()), key, version, version, table)
	if err != nil {
		return false, err
	}
	n, err := res.RowsAffected()
	return n == 1, err
}

// PutCredgatePolicy stores a pushed source policy (see putCredgateDoc).
func (s *Store) PutCredgatePolicy(d corestore.Doc) (bool, error) {
	return s.putCredgateDoc("credgate_policies", d)
}

// CredgatePolicy is one policy; nil when none is stored.
func (s *Store) CredgatePolicy(key string) (*corestore.Doc, error) {
	return s.credgateDoc("credgate_policies", key)
}

// CredgatePolicies lists the policies whose key starts with prefix ("" = all).
func (s *Store) CredgatePolicies(prefix string) ([]corestore.Doc, error) {
	return s.credgateDocs("credgate_policies", prefix)
}

// DeleteCredgatePolicy withdraws a policy no newer than version, leaving
// its tombstone at version; false when there was none (or a newer one).
func (s *Store) DeleteCredgatePolicy(key string, version int64) (bool, error) {
	return s.deleteCredgateDoc("credgate_policies", key, version)
}

// PutCredgateBudget stores a subject's pushed budget rules (see putCredgateDoc).
func (s *Store) PutCredgateBudget(d corestore.Doc) (bool, error) {
	return s.putCredgateDoc("credgate_budgets", d)
}

// CredgateBudget is one subject's rules; nil when none are stored.
func (s *Store) CredgateBudget(subject string) (*corestore.Doc, error) {
	return s.credgateDoc("credgate_budgets", subject)
}

// CredgateBudgets lists the budgets whose subject starts with prefix ("" = all).
func (s *Store) CredgateBudgets(prefix string) ([]corestore.Doc, error) {
	return s.credgateDocs("credgate_budgets", prefix)
}

// DeleteCredgateBudget drops a subject's rules no newer than version (a
// tombstone stays, as DeleteCredgatePolicy); false when there were none.
func (s *Store) DeleteCredgateBudget(subject string, version int64) (bool, error) {
	return s.deleteCredgateDoc("credgate_budgets", subject, version)
}

// BumpCredgateDoc moves a document from version from to version to, only
// while it still holds exactly body at from (a compare-and-set: a push that
// landed in between is never overwritten); table is a document table.
// false: it no longer does.
func (s *Store) BumpCredgateDoc(table, key, body string, from, to int64) (bool, error) {
	if table != "credgate_policies" && table != "credgate_budgets" {
		return false, fmt.Errorf("no document table %q", table)
	}
	res, err := s.write.Exec(`UPDATE `+table+` SET version = ?, updated_at = ?
		WHERE doc_key = ? AND version = ? AND body = ? AND body <> '' AND version < ?`,
		to, cgTime(time.Now()), key, from, body, to)
	if err != nil {
		return false, err
	}
	n, err := res.RowsAffected()
	return n == 1, err
}

// SetCredgateDocFloor raises a document table's floor to version (never
// lowers it) and answers the floor now. table is "credgate_policies" or
// "credgate_budgets". A push or a drop below the floor is refused as stale
// (putCredgateDoc, deleteCredgateDoc): a hub sets it after a whole pass at
// version carried every document of that table — any write read before it
// is older than what the core holds (docs/dev/CRED-GATEWAY.md §5.8 L1).
func (s *Store) SetCredgateDocFloor(table string, version int64) (int64, error) {
	if table != "credgate_policies" && table != "credgate_budgets" {
		return 0, fmt.Errorf("no document table %q", table)
	}
	if _, err := s.write.Exec(`INSERT INTO credgate_doc_floor (half, version) VALUES (?, ?)
		ON CONFLICT (half) DO UPDATE SET version = CASE WHEN excluded.version > credgate_doc_floor.version THEN excluded.version ELSE credgate_doc_floor.version END`,
		table, version); err != nil {
		return 0, err
	}
	return s.CredgateDocFloor(table)
}

// CredgateDocFloor is a document table's floor (0: none) — off the read
// connections: a hot-path read never queues behind the writer (#5919 review).
func (s *Store) CredgateDocFloor(table string) (int64, error) {
	var v int64
	err := s.read.QueryRow(`SELECT version FROM credgate_doc_floor WHERE half = ?`, table).Scan(&v)
	if errors.Is(err, sql.ErrNoRows) {
		return 0, nil
	}
	return v, err
}

// CredgateDocTop is the highest version a document table holds, a tombstone
// too (0: none) — what the core holds a floor near (credgate.FloorAhead).
func (s *Store) CredgateDocTop(table string) (int64, error) {
	if table != "credgate_policies" && table != "credgate_budgets" {
		return 0, fmt.Errorf("no document table %q", table)
	}
	var v sql.NullInt64
	err := s.write.QueryRow(`SELECT MAX(version) FROM ` + table).Scan(&v)
	return v.Int64, err
}

// PruneCredgateTombstones deletes the tombstones dropped before before, in
// both document tables (the core's Prune, TombstoneMaxAge), and answers how
// many.
func (s *Store) PruneCredgateTombstones(before time.Time) (int, error) {
	total := 0
	for _, table := range []string{"credgate_policies", "credgate_budgets"} {
		res, err := s.write.Exec(`DELETE FROM `+table+` WHERE body = '' AND updated_at < ?`, cgTime(before))
		if err != nil {
			return total, err
		}
		n, err := res.RowsAffected()
		if err != nil {
			return total, err
		}
		total += int(n)
	}
	return total, nil
}

// ---- credgate_events

// AddCredgateEvent appends an event and answers its id (ids only grow).
func (s *Store) AddCredgateEvent(e corestore.Event) (int64, error) {
	if e.Kind == "" {
		return 0, errors.New("event needs a kind")
	}
	if e.At.IsZero() {
		e.At = time.Now()
	}
	var id int64
	err := s.write.QueryRow(`INSERT INTO credgate_events (at, kind, body) VALUES (?, ?, ?) RETURNING id`,
		cgTime(e.At), e.Kind, e.Body).Scan(&id)
	return id, err
}

// CredgateEventsAfter lists up to limit events with an id above after, in id
// order (limit ≤ 0 = 500).
func (s *Store) CredgateEventsAfter(after int64, limit int) ([]corestore.Event, error) {
	if limit <= 0 {
		limit = 500
	}
	rows, err := s.write.Query(`SELECT id, at, kind, body FROM credgate_events WHERE id > ? ORDER BY id LIMIT ?`, after, limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []corestore.Event
	for rows.Next() {
		var e corestore.Event
		var at string
		if err := rows.Scan(&e.ID, &at, &e.Kind, &e.Body); err != nil {
			return nil, err
		}
		e.At, _ = time.Parse(rfc, at)
		out = append(out, e)
	}
	return out, rows.Err()
}

// PruneCredgateEvents drops the events older than before (kept 7 days, §5.7).
func (s *Store) PruneCredgateEvents(before time.Time) (int, error) {
	res, err := s.write.Exec(`DELETE FROM credgate_events WHERE at < ?`, cgTime(before))
	if err != nil {
		return 0, err
	}
	n, err := res.RowsAffected()
	return int(n), err
}

// EarliestRevocationFor is the earliest of the revocations that stop
// principalID on hostname — the machine, the person, the person on that
// machine — or nil (credgate ⑤b verification: a usage report's grace runs
// from the first revocation, never a later one). The embedded RevokedFor
// answers the latest and stays as it is. revoked_at is RFC 3339 text of
// varying width, so the (at most three) rows are compared as times here,
// not by a MIN over the text.
func (s *Store) EarliestRevocationFor(hostname, principalID string) (*time.Time, error) {
	rows, err := s.write.Query(`SELECT revoked_at FROM fleet_cred_revocations
		WHERE (hostname = ? AND principal_id = '') OR (hostname = '' AND principal_id = ?)
		   OR (hostname = ? AND principal_id = ?)`, hostname, principalID, hostname, principalID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var first *time.Time
	for rows.Next() {
		var at string
		if err := rows.Scan(&at); err != nil {
			return nil, err
		}
		t, err := time.Parse(rfc, at)
		if err != nil {
			return nil, fmt.Errorf("fleet_cred_revocations: revoked_at %q: %w", at, err)
		}
		if first == nil || t.Before(*first) {
			first = &t
		}
	}
	return first, rows.Err()
}
