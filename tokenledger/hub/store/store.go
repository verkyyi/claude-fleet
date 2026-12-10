// Package store persists accounts, endpoints, usage events and limit
// snapshots to SQLite.
//
// The driver is modernc.org/sqlite: a pure-Go translation, so CGO_ENABLED=0
// still cross-compiles to every platform an endpoint might run on. That
// constraint is what keeps "download one binary" true.
package store

import (
	"database/sql"
	_ "embed"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"strconv"
	"sync/atomic"
	"time"

	_ "modernc.org/sqlite"

	"github.com/verkyyi/claude-fleet/tokenledger/shared/model"
)

//go:embed schema.sql
var schemaSQL string

// readPoolSize is how many dashboard reads may run at once.
//
// SQLite runs inside this process, so past a handful of connections extra
// readers only compete for the same core instead of finishing sooner. Four is
// enough to keep the page's fan-out (~17 requests, nearly all of them
// sub-millisecond) from forming a queue of its own.
const readPoolSize = 4

// pgReadPoolSize is the same bound on Postgres, where it means something else:
// every query is a network round trip to the database (~8 ms to RDS), not a
// call into this process, so four connections cap a replica at a few hundred
// queries a second and every request queues for a connection while the
// database itself sits idle (2026-10-29: readyz timing out on hub_migrations,
// /v1/node/self at 12 s median, Postgres showing nothing running).
// CCQUOTA_DB_READ_POOL overrides it.
const pgReadPoolSize = 32

// readPoolFor is the read pool's size for dialect d.
func readPoolFor(d dialect) int {
	if !d.pg() {
		return readPoolSize
	}
	if n, err := strconv.Atoi(os.Getenv("CCQUOTA_DB_READ_POOL")); err == nil && n > 0 {
		return n
	}
	return pgReadPoolSize
}

// Store is a handle on the hub's database.
type Store struct {
	// SQLite in WAL mode serves any number of concurrent readers alongside the
	// one writer, so the hub keeps two pools on the same file rather than one
	// connection for everything. A dashboard read then never waits behind an
	// agent's ingest — which is what used to make the page slow: every read
	// endpoint is single-digit milliseconds on its own, but with one shared
	// connection a 13s ingest burst held the whole page hostage.
	//
	// read is opened query_only, so a write that strays onto it fails loudly
	// instead of quietly re-serialising the two paths again.
	read  *sql.DB
	write *sql.DB

	// d is which database this is; every SQL difference goes through it
	// (dialect.go).
	d dialect

	// src is what the pools were opened on (the SQLite path or the Postgres
	// connection string), for SetReadOnly to reopen the writer.
	src string

	// rg is Ready's own state (ready.go).
	rg readyGate

	// BackfilledRollup is how many usage_hourly rows Open rebuilt from
	// usage_events on this open, 0 when the rollup was already current. The
	// hub logs it so an operator can see a first-run backfill happen.
	BackfilledRollup int64

	// identGen is IdentityGen (task MPCX).
	identGen atomic.Uint64

	// settings caches FleetSettings (fleet_settings_cache.go).
	settings settingsCache

	// credDocs is CredDocsGen's own part and its wake-up (cred_docs_gen.go).
	credDocs credDocsState
}

// Open opens (creating if needed) the database at path and applies the schema.
//
// With CCQUOTA_DB_URL set (a postgres:// connection string) the store is that
// Postgres database instead and path is not touched (claude-fleet#2120); unset,
// it is SQLite at path exactly as it always was.
func Open(path string) (*Store, error) {
	if leg := pgLegNow; leg != nil {
		t0 := time.Now()
		defer func() { leg.openedFrom(path, time.Since(t0)) }()
	}
	if url := dbURL(path); url != "" {
		if !isPostgresURL(url) {
			return nil, fmt.Errorf("%s must be a postgres:// connection string", envDBURL)
		}
		if leg := pgLegNow; leg != nil && leg.takeFresh(path) {
			// a test's first open of a template copy: the copy is what this
			// binary's own Open made, so its schema pass would change nothing
			// (claude-fleet#4817 — it was most of the per-test cost)
			return openStoreApplied(postgresDialect, url, "postgres", true)
		}
		return openStore(postgresDialect, url, "postgres")
	}
	return openStore(sqliteDialect, path, "sqlite "+path)
}

// OpenExisting opens the database Open would open at path — with no schema
// pass, no migration and no backfill: a tool that rewrites rows of a hub's
// database (credgate reseal-hub) and must leave its schema to the hub's own
// version. A SQLite file that does not exist is an error, never created.
func OpenExisting(path string) (*Store, error) {
	if url := dbURL(path); url != "" {
		if !isPostgresURL(url) {
			return nil, fmt.Errorf("%s must be a postgres:// connection string", envDBURL)
		}
		return openStoreApplied(postgresDialect, url, "postgres", true)
	}
	if _, err := os.Stat(path); err != nil {
		return nil, err
	}
	return openStoreApplied(sqliteDialect, path, "sqlite "+path, true)
}

// openPool opens one pool on the database: the writer, or (readOnly) the
// readers.
func openPool(d dialect, src string, readOnly bool) (*sql.DB, error) {
	if d.pg() {
		return openPostgres(src, readOnly)
	}
	// WAL lets the dashboard read while agents are pushing. busy_timeout turns
	// the single-writer contention into a short wait instead of an immediate
	// "database is locked" error under a fleet of agents.
	dsn := src + "?_pragma=journal_mode(WAL)&_pragma=busy_timeout(5000)&_pragma=foreign_keys(1)"
	if readOnly {
		dsn += "&_pragma=query_only(1)"
	}
	return sql.Open(SQLiteDriver, dsn)
}

// SQLiteDriver is the database/sql driver a SQLite store opens: "sqlite". A
// test may register a wrapping driver under another name (to count the
// statements a road issues) and set this before opening a store.
var SQLiteDriver = "sqlite"

// SetReadOnly turns the store's writer into a reader: from here on every write
// fails, every read works (CCQUOTA_READONLY=1, claude-fleet#2122). It is how a
// hub holds its database still while `ccquota db migrate` copies it — the HTTP
// layer already answers a write request 503, and this catches the writes no
// request makes (a heartbeat, a background loop), which would otherwise land
// after the copy's snapshot and be lost with the old file.
//
// Call it before the store is shared: it swaps the writer without a lock.
func (s *Store) SetReadOnly() error {
	ro, err := openPool(s.d, s.src, true)
	if err != nil {
		return fmt.Errorf("reopen the writer read-only: %w", err)
	}
	ro.SetMaxOpenConns(1)
	armStatementDeadline(ro)
	old := s.write
	s.write = ro
	return old.Close()
}

func openStore(d dialect, src, name string) (*Store, error) {
	return openStoreApplied(d, src, name, false)
}

// openStoreApplied is openStore; applied skips the schema pass (schema,
// migrations, issue numbers, rollup) for a database known to have had it
// already — only the Postgres leg's fresh template copies.
func openStoreApplied(d dialect, src, name string, applied bool) (*Store, error) {
	write, err := openPool(d, src, false)
	if err != nil {
		return nil, fmt.Errorf("open %s: %w", name, err)
	}
	// modernc's driver is not safe to hammer with many concurrent writers;
	// one connection plus WAL is both correct and fast enough here. Postgres
	// keeps the same one writer, so every write is serialised exactly as it is
	// on SQLite — nothing in the store has to be re-proven for concurrency.
	write.SetMaxOpenConns(1)
	if d.pg() {
		if err := write.Ping(); err != nil {
			write.Close()
			return nil, fmt.Errorf("open %s: %w", name, err)
		}
	}

	if !applied {
		if err := applySchema(d, write); err != nil {
			write.Close()
			return nil, err
		}
	}

	// The schema exists by now, so the read pool opens against a database that
	// is already complete — query_only cannot create or alter anything.
	read, err := openPool(d, src, true)
	if err != nil {
		write.Close()
		return nil, fmt.Errorf("open %s for reading: %w", name, err)
	}
	read.SetMaxOpenConns(readPoolFor(d))

	st := &Store{read: read, write: write, d: d, src: src}
	st.credDocs.wake = make(chan struct{}, 1)
	if !applied {
		if st.BackfilledRollup, err = ensureRollup(st); err != nil {
			st.Close()
			return nil, err
		}
	}
	// From here on a statement with no deadline of its own gets one (task
	// N9GH); the schema pass and the backfill above ran without it.
	armStatementDeadline(write)
	armStatementDeadline(read)
	return st, nil
}

// applySchema is Open's schema pass on the writer: the schema, the column
// additions, the numbered migrations and the issue numbers.
func applySchema(d dialect, write *sql.DB) error {
	if _, err := write.Exec(d.ddl(schemaSQL)); err != nil {
		return fmt.Errorf("apply schema: %w", err)
	}
	if err := migrate(write); err != nil {
		return err
	}
	if err := runMigrations(write); err != nil {
		return err
	}
	// Fills issue_number wherever the stored rule version is not the current
	// one: a database that just acquired the column, or a changed rule. Reads
	// only git_branch, so it never needs raw events retention has pruned.
	return ensureIssueNumbers(write)
}

// migrate adds columns to databases created by an earlier version.
//
// The schema uses CREATE TABLE IF NOT EXISTS, which silently does nothing on an
// existing database — so a new column has to be added explicitly or an upgraded
// hub fails every query that mentions it.
func migrate(db *sql.DB) error {
	adds := []struct{ table, column, spec string }{
		{"fleet_trial_grants", "next_day_at", "INTEGER NOT NULL DEFAULT 0"},
		{"endpoints", "limits_unavailable", "TEXT NOT NULL DEFAULT ''"},
		{"endpoints", "limits_checked_at", "TEXT"},
		{"accounts", "account_created_at", "TEXT"},
		{"endpoints", "dropped_pre_account", "INTEGER NOT NULL DEFAULT 0"},
		{"endpoints", "earliest_dropped", "TEXT"},
		{"endpoints", "dropped_beyond_backfill", "INTEGER NOT NULL DEFAULT 0"},
		{"endpoints", "backfill_limit", "TEXT NOT NULL DEFAULT ''"},
		{"accounts", "label_locked", "INTEGER NOT NULL DEFAULT 0"},
		{"endpoints", "os_user", "TEXT NOT NULL DEFAULT ''"},
		{"usage_events", "os_user", "TEXT NOT NULL DEFAULT ''"},
		{"endpoints", "team", "TEXT NOT NULL DEFAULT ''"},
		{"accounts", "source", "TEXT NOT NULL DEFAULT 'claude'"},
		{"usage_events", "source", "TEXT NOT NULL DEFAULT 'claude'"},
		{"usage_events", "provider", "TEXT NOT NULL DEFAULT ''"},
		{"endpoints", "kind", "TEXT NOT NULL DEFAULT 'agent'"},
		// Nullable with no default: NULL is "the branch did not say", which is
		// the correct state for every row written before the column existed,
		// and ensureIssueNumbers fills in the ones whose branch does say.
		{"usage_events", "issue_number", "INTEGER"},
		{"usage_hourly", "issue_number", "INTEGER"},
		// '' is "not declared", which is the correct state for every row written
		// before an endpoint could declare it -- and, unlike issue_number, there
		// is nothing to fill them in with afterwards. The hub does not read git;
		// only a reporter can say, and it can only say about turns it is still
		// scanning. That blind spot is disclosed on the read, never guessed at.
		{"usage_events", "git_repo", "TEXT NOT NULL DEFAULT ''"},
		{"usage_hourly", "git_repo", "TEXT NOT NULL DEFAULT ''"},
		// Nullable with no default: NULL is "active", which is the correct
		// state for every endpoint enrolled before retiring existed.
		{"endpoints", "retired_at", "TEXT"},
		// The login's claude-fleet install (issue #157). '' / NULL / 0 on every
		// row written before the agent could report it, and the roster renders
		// that as "never reported" rather than as a reading.
		{"endpoints", "fleet_head", "TEXT NOT NULL DEFAULT ''"},
		{"endpoints", "fleet_behind", "INTEGER"},
		{"endpoints", "fleet_verdict", "TEXT NOT NULL DEFAULT ''"},
		{"endpoints", "fleet_follow", "TEXT NOT NULL DEFAULT ''"},
		{"endpoints", "fleet_follow_text", "TEXT NOT NULL DEFAULT ''"},
		{"endpoints", "fleet_error", "TEXT NOT NULL DEFAULT ''"},
		{"endpoints", "fleet_fetched", "INTEGER NOT NULL DEFAULT 0"},
		{"endpoints", "fleet_seen_at", "TEXT"},
		// The machine name an endpoint ENROLLED under (claude-fleet#2214):
		// the join's hostname, else the first one it ever reported. Trust by
		// machine name holds only while the endpoint still reports this name,
		// so a later report that borrows a trusted machine's name inherits
		// nothing. '' = never named yet.
		{"endpoints", "enrolled_host", "TEXT NOT NULL DEFAULT ''"},
		// The OS login an endpoint ENROLLED as (task MPCX), the login twin of
		// enrolled_host: the join's os_user (a code minted for an opened login
		// pins it), else the first one it ever reported. Written once; the
		// hub's authorization reads it, never the login a later report names.
		// '' = never said yet.
		{"endpoints", "enrolled_user", "TEXT NOT NULL DEFAULT ''"},
		// A reissued token's predecessor (claude-fleet#2501): it keeps
		// resolving until prev_token_until, so a second holder of the same
		// endpoint (a machine's node program) is not cut off the instant a
		// login re-registers; token_rotated_at says when, for the refusal.
		{"endpoints", "prev_token_hash", "TEXT NOT NULL DEFAULT ''"},
		{"endpoints", "prev_token_until", "TEXT"},
		{"endpoints", "token_rotated_at", "TEXT"},
		// An invite bound to an email address (claude-fleet#3603): '' on every
		// invite made before, which binds none.
		{"fleet_invites", "email", "TEXT NOT NULL DEFAULT ''"},
		// The language the person asked in (claude-fleet#4053): their result
		// is told in it. '' on every request made before = the hub's default.
		{"hub_access_requests", "lang", "TEXT NOT NULL DEFAULT ''"},
		// Who filed a limits reading (credential gateway §8 #6): every row
		// written before the column existed was filed by the hub — from a
		// node's report or its own probe — so the default IS 'hub', and no
		// row is rewritten. The core's own readings say 'credgate'.
		{"limit_snapshots", "source", "TEXT NOT NULL DEFAULT 'hub'"},
	}
	for _, a := range adds {
		has, err := hasColumn(db, a.table, a.column)
		if err != nil {
			return err
		}
		if has {
			continue
		}
		if _, err := db.Exec(dialectOf(db).ddl(fmt.Sprintf("ALTER TABLE %s ADD COLUMN %s %s", a.table, a.column, a.spec))); err != nil {
			return fmt.Errorf("add %s.%s: %w", a.table, a.column, err)
		}
	}
	// Every endpoint enrolled before #2214 enrolled under the name it reports
	// now. Idempotent: a stamped row is left alone, and a row the touch has
	// named is stamped by the touch itself.
	if _, err := db.Exec(`UPDATE endpoints SET enrolled_host = hostname WHERE enrolled_host = '' AND hostname <> ''`); err != nil {
		return fmt.Errorf("backfill endpoints.enrolled_host: %w", err)
	}
	if err := backfillEnrolledUser(db); err != nil {
		return err
	}
	if err := migrateSources(db); err != nil {
		return err
	}
	if err := migrateHourlyProvider(db); err != nil {
		return err
	}
	return migrateDetails(db)
}

// backfillEnrolledUser stamps enrolled_user on every endpoint enrolled before
// it existed (task MPCX): the login its join reported — the value at
// enrollment, which no later report moved — else the login it reports now.
// Idempotent like enrolled_host's: a stamped row is left alone, and a row
// that said no login anywhere stays empty until its first report stamps it.
func backfillEnrolledUser(db *sql.DB) error {
	// Never root or the admin role account onto an endpoint a device enrolled
	// or was linked to (task MPCX, as stampPlan): it stays unstamped.
	notHeld := ""
	if has, err := hasColumn(db, "fleet_join_codes", "device_fp"); err != nil {
		return err
	} else if has {
		notHeld = ` AND NOT (%s IN ('root', '_fleetadmin', 'fleetadmin') AND EXISTS (SELECT 1 FROM fleet_join_codes d
			  WHERE d.endpoint_id = endpoints.endpoint_id AND d.device_fp <> '' AND d.used_at IS NOT NULL))`
	}
	held := func(expr string) string {
		if notHeld == "" {
			return ""
		}
		return fmt.Sprintf(notHeld, expr)
	}
	if has, err := hasColumn(db, "fleet_join_codes", "joined_user"); err != nil {
		return err
	} else if has {
		first := `(SELECT c.joined_user FROM fleet_join_codes c
			  WHERE c.endpoint_id = endpoints.endpoint_id AND c.joined_user <> '' ORDER BY c.used_at LIMIT 1)`
		if _, err := db.Exec(`UPDATE endpoints SET enrolled_user = ` + first + `
			WHERE enrolled_user = '' AND EXISTS (SELECT 1 FROM fleet_join_codes c
			  WHERE c.endpoint_id = endpoints.endpoint_id AND c.joined_user <> '')` + held(first)); err != nil {
			return fmt.Errorf("backfill endpoints.enrolled_user from its join: %w", err)
		}
	}
	if _, err := db.Exec(`UPDATE endpoints SET enrolled_user = os_user WHERE enrolled_user = '' AND os_user <> ''` + held("os_user")); err != nil {
		return fmt.Errorf("backfill endpoints.enrolled_user: %w", err)
	}
	return nil
}

func hasColumn(db *sql.DB, table, column string) (bool, error) {
	cols, err := dialectOf(db).columns(db, table)
	if err != nil {
		return false, err
	}
	for _, c := range cols {
		if c.name == column {
			return true, nil
		}
	}
	return false, nil
}

// RecordAttribution stores what an endpoint excluded and why.
//
// Zero is a meaningful value here: an endpoint that used to drop history and
// no longer does must stop being reported as lossy.
func (s *Store) RecordAttribution(endpointID string, a model.Attribution) error {
	var earliest any
	if a.EarliestDropped != nil {
		earliest = fmtTime(*a.EarliestDropped)
	}
	_, err := s.write.Exec(`
		UPDATE endpoints SET dropped_pre_account = ?, earliest_dropped = ?,
		       dropped_beyond_backfill = ?, backfill_limit = ?
		WHERE endpoint_id = ?`,
		a.DroppedPreAccount, earliest, a.DroppedBeyondBackfill, a.BackfillLimit, endpointID)
	if err != nil {
		return fmt.Errorf("record attribution: %w", err)
	}
	return nil
}

// RecordLimitsUnavailable stores an endpoint's own explanation of why it could
// not read its account's limits.
func (s *Store) RecordLimitsUnavailable(endpointID, reason string) error {
	_, err := s.write.Exec(
		`UPDATE endpoints SET limits_unavailable = ?, limits_checked_at = ? WHERE endpoint_id = ?`,
		reason, fmtTime(time.Now()), endpointID)
	if err != nil {
		return fmt.Errorf("record limits reason: %w", err)
	}
	return nil
}

// LimitsReason returns the most recent explanation from any endpoint on an
// account, so the UI can say which machine to go fix.
func (s *Store) LimitsReason(account string) (endpoint, reason string, err error) {
	row := s.read.QueryRow(`
		SELECT COALESCE(NULLIF(label,''), hostname, endpoint_id), limits_unavailable
		FROM endpoints
		WHERE account_uuid = ? AND limits_unavailable <> ''
		ORDER BY limits_checked_at DESC LIMIT 1`, account)
	switch err := row.Scan(&endpoint, &reason); {
	case err == sql.ErrNoRows:
		return "", "", nil
	case err != nil:
		return "", "", fmt.Errorf("limits reason: %w", err)
	}
	return endpoint, reason, nil
}

// DB exposes the handle for packages that need custom queries.
//
// It hands back the writer on purpose: that is the handle which can do both, so
// a caller reaching past the store's own methods cannot land a write on the
// read-only pool and get an "attempt to write a readonly database" instead.
func (s *Store) DB() *sql.DB { return s.write }

// Close releases the database.
func (s *Store) Close() error {
	s.closeProbe()
	// Close the readers first: they hold no locks, and closing the writer last
	// means an in-flight write still has its connection to finish on.
	err := s.read.Close()
	if werr := s.write.Close(); err == nil {
		err = werr
	}
	return err
}

const rfc = time.RFC3339Nano

func fmtTime(t time.Time) string { return t.UTC().Format(rfc) }

func fmtTimePtr(t *time.Time) any {
	if t == nil {
		return nil
	}
	return fmtTime(*t)
}

// UpsertAccount records or refreshes a subscription.
//
// Fields are only overwritten when the incoming value is non-empty: an agent
// that cannot read the local credential file still reports the account, and
// must not blank out the tier another endpoint already established.
func (s *Store) UpsertAccount(id model.Identity, subType, tier string) error {
	now := fmtTime(time.Now())
	var created any
	if !id.AccountCreatedAt.IsZero() {
		created = fmtTime(id.AccountCreatedAt)
	}
	_, err := s.write.Exec(`
		INSERT INTO accounts (account_uuid, email, org_uuid, org_name,
		                      subscription_type, rate_limit_tier, display_name,
		                      account_created_at, first_seen, last_seen, source)
		VALUES (?,?,?,?,?,?,?,?,?,?,?)
		ON CONFLICT(account_uuid) DO UPDATE SET
		  -- A name set by hand is never overwritten by an automatic one. The
		  -- automatic sources (a tmux window option, an env var) are hints that
		  -- come and go; a deliberate name is the operator's answer and must
		  -- outlive them.
		  email             = CASE WHEN accounts.label_locked = 1 THEN accounts.email
		                          WHEN excluded.email <> '' THEN excluded.email
		                          ELSE accounts.email END,
		  org_uuid          = CASE WHEN excluded.org_uuid          <> '' THEN excluded.org_uuid          ELSE accounts.org_uuid          END,
		  org_name          = CASE WHEN excluded.org_name          <> '' THEN excluded.org_name          ELSE accounts.org_name          END,
		  subscription_type = CASE WHEN excluded.subscription_type <> '' THEN excluded.subscription_type ELSE accounts.subscription_type END,
		  rate_limit_tier   = CASE WHEN excluded.rate_limit_tier   <> '' THEN excluded.rate_limit_tier   ELSE accounts.rate_limit_tier   END,
		  display_name      = CASE WHEN accounts.label_locked = 1 THEN accounts.display_name
		                          WHEN excluded.display_name <> '' THEN excluded.display_name
		                          ELSE accounts.display_name END,
		  account_created_at = COALESCE(excluded.account_created_at, accounts.account_created_at),
		  last_seen         = excluded.last_seen`,
		id.AccountUUID, id.Email, id.OrgUUID, id.OrgName,
		subType, tier, id.DisplayName, created, now, now, model.UsageSource(id.Source))
	if err != nil {
		return fmt.Errorf("upsert account: %w", err)
	}
	return nil
}

// SetAccountLabel names a subscription for good.
//
// Fingerprinted subscriptions have no email to discover — the reset schedule
// identifies them correctly but cannot say who they belong to. This records the
// operator's answer and locks it, so the next automatic report cannot quietly
// replace it with a hint or blank it out.
//
// Passing an empty label unlocks the account and lets automatic naming resume.
func (s *Store) SetAccountLabel(account, label string) error {
	if account == "" {
		return fmt.Errorf("account is required")
	}
	locked := 1
	if label == "" {
		locked = 0
	}
	res, err := s.write.Exec(
		`UPDATE accounts SET email = ?, label_locked = ? WHERE account_uuid = ?`,
		label, locked, account)
	if err != nil {
		return fmt.Errorf("set account label: %w", err)
	}
	if n, _ := res.RowsAffected(); n == 0 {
		return fmt.Errorf("no such subscription %q on this hub", account)
	}
	return nil
}

// Endpoint is a registered collector.
type Endpoint struct {
	ID           string `json:"endpoint_id"`
	AccountUUID  string `json:"account_uuid"`
	Label        string `json:"label"`
	Hostname     string `json:"hostname"`
	OS           string `json:"os"`
	Arch         string `json:"arch"`
	MachineID    string `json:"machine_id"`
	CCVersion    string `json:"cc_version"`
	AgentVersion string `json:"agent_version"`
	// OSUser is the OS login the agent runs as. An endpoint is a (machine,
	// user) pair, not a machine.
	OSUser string `json:"os_user"`
	// Team is the operator's allocation of this endpoint's spend. Empty means
	// unassigned, which the UI renders as "unassigned" rather than hiding.
	Team       string     `json:"team"`
	EnrolledAt time.Time  `json:"enrolled_at"`
	LastSeen   *time.Time `json:"last_seen"`
	// RetiredAt is when the operator retired this endpoint; nil means active.
	// Omitted from the JSON of an active endpoint so a client can treat its
	// presence as the whole answer.
	RetiredAt *time.Time `json:"retired_at,omitempty"`

	// What this endpoint could not attribute. Surfaced so a total that
	// excludes history says so, instead of just looking smaller.
	DroppedPreAccount     int64      `json:"dropped_pre_account"`
	EarliestDropped       *time.Time `json:"earliest_dropped,omitempty"`
	DroppedBeyondBackfill int64      `json:"dropped_beyond_backfill"`
	BackfillLimit         string     `json:"backfill_limit,omitempty"`

	LimitsUnavailable string `json:"limits_unavailable,omitempty"`

	// The login's claude-fleet install, last reported by the agent (issue
	// #157). FleetHead == "" is "never reported", which the roster draws as a
	// dash; it is not the same thing as FleetBehind == nil, which is a reading
	// whose count could not be taken and MUST render as "unknown", never as 0.
	FleetHead       string     `json:"fleet_head"`
	FleetBehind     *int       `json:"fleet_behind"`
	FleetVerdict    string     `json:"fleet_verdict"`
	FleetFollow     string     `json:"fleet_follow"`
	FleetFollowText string     `json:"fleet_follow_text,omitempty"`
	FleetError      string     `json:"fleet_error,omitempty"`
	FleetFetched    bool       `json:"fleet_fetched"`
	FleetSeenAt     *time.Time `json:"fleet_seen_at"`
}

// Enroll registers a new endpoint and stores only the hash of its token.
func (s *Store) Enroll(endpointID, label, tokenHash string) error {
	return s.EnrollKind(endpointID, label, tokenHash, "agent")
}

// EnrollKind registers a new endpoint with its kind set from the start.
//
// Read-only credentials are the reason this exists. The self-marking path
// cannot serve them: it runs after a successful push, and a reader never
// pushes, so a reader enrolled as an agent would sit in the agent roster
// forever being reported as a machine that stopped sending usage -- and any
// gate that asks "is this token allowed to read the books?" would have to
// answer before the token had ever said what it was.
func (s *Store) EnrollKind(endpointID, label, tokenHash, kind string) error {
	defer s.credDocsChanged()
	_, err := s.write.Exec(`
		INSERT INTO endpoints (endpoint_id, account_uuid, label, token_hash, enrolled_at, kind)
		VALUES (?, NULL, ?, ?, ?, ?)`,
		endpointID, label, tokenHash, fmtTime(time.Now()), kind)
	if err != nil {
		return fmt.Errorf("enroll endpoint: %w", err)
	}
	return nil
}

// EndpointKind reports what an enrollment is: "agent", or a retired
// shipper kind migration 1 left on the row.
//
// Deliberately its own query rather than a field on Endpoint: the kind gates
// access to the revenue ledger, and a value that rides along inside a struct
// used by a dozen read paths is one refactor away from being scanned into the
// wrong column and silently widening that gate. A caller that wants to make an
// authorisation decision has to ask for it by name.
func (s *Store) EndpointKind(endpointID string) (string, error) {
	var kind string
	err := s.read.QueryRow(`SELECT kind FROM endpoints WHERE endpoint_id = ?`, endpointID).Scan(&kind)
	if err != nil {
		return "", fmt.Errorf("endpoint kind: %w", err)
	}
	return kind, nil
}

// EnrollmentCounts reports how many enrollments this hub holds of each kind,
// for the door map at /access: the ingest doors are only as open as the number
// of tokens that can push through them.
//
// An aggregate on purpose. EndpointKind's note above is that a kind must never
// ride along inside a struct a dozen read paths share, because that is how an
// authorisation gate silently widens. A count is not a kind attached to an
// endpoint — no caller can decide anything about one endpoint from it — so the
// page can say "three agents" without handing anyone a
// kind to mistake for a credential.
// Retired enrollments are NOT counted. The sentence above is the reason: this
// page says how open each ingest door is, and a retired token cannot push
// through one -- EndpointByTokenHash refuses it. Counting it would make the
// door map overstate the hub's exposure, which is the one thing a page whose
// whole job is "what is actually open here" must not do.
func (s *Store) EnrollmentCounts() (map[string]int, error) {
	rows, err := s.read.Query(
		`SELECT kind, COUNT(*) FROM endpoints WHERE retired_at IS NULL GROUP BY kind`)
	if err != nil {
		return nil, fmt.Errorf("enrollment counts: %w", err)
	}
	defer rows.Close()
	out := map[string]int{}
	for rows.Next() {
		var kind string
		var n int
		if err := rows.Scan(&kind, &n); err != nil {
			return nil, fmt.Errorf("enrollment counts: %w", err)
		}
		out[kind] = n
	}
	if err := rows.Err(); err != nil {
		return nil, fmt.Errorf("enrollment counts: %w", err)
	}
	return out, nil
}

// EndpointByTokenHash resolves an enrollment token to its endpoint.
//
// A RETIRED endpoint does not resolve. This one filter is what makes retiring
// a revocation rather than a label: every path that authenticates an
// enrollment token -- /v1/ingest, the live report, the quota lease -- reaches
// the endpoint through
// this query and nowhere else, so they all stop accepting the token at the
// same instant, and a path added later inherits it without having to know.
//
// A retired token is rejected exactly like an unknown one, with no way to tell
// them apart. That is deliberate, the same reasoning as ShareLinkByToken: a
// machine that was decommissioned and is still running its agent learns only
// that it is not welcome, not that it once was.
//
// A token reissued away (RotateEndpointToken) still resolves until its grace
// ends (claude-fleet#2501) — the same filter, so every path keeps it alike.
func (s *Store) EndpointByTokenHash(hash string) (*Endpoint, error) {
	row := s.read.QueryRow(endpointColumns+
		` FROM endpoints WHERE token_hash = ? AND retired_at IS NULL`, hash)
	ep, err := scanEndpoint(row)
	if !errors.Is(err, sql.ErrNoRows) || hash == "" {
		return ep, err
	}
	rt, rerr := s.ReissuedToken(hash)
	if rerr != nil || rt.Until.IsZero() || !time.Now().Before(rt.Until) {
		return nil, err
	}
	row = s.read.QueryRow(endpointColumns+
		` FROM endpoints WHERE endpoint_id = ? AND retired_at IS NULL`, rt.EndpointID)
	return scanEndpoint(row)
}

// ReissuedToken is a token some live endpoint was reissued AWAY from
// (claude-fleet#2501): which endpoint, when, and until when it still resolves.
type ReissuedToken struct {
	EndpointID string
	OSUser     string
	RotatedAt  time.Time
	Until      time.Time
}

// ReissuedToken finds the live endpoint whose PREVIOUS token is hash, grace
// or no grace — the refusal that names a reissue reads it; ErrNoSuchEndpoint
// when no endpoint ever held it.
func (s *Store) ReissuedToken(hash string) (*ReissuedToken, error) {
	if hash == "" {
		return nil, ErrNoSuchEndpoint
	}
	var rt ReissuedToken
	var rotated, until sql.NullString
	err := s.read.QueryRow(`SELECT endpoint_id, os_user, token_rotated_at, prev_token_until FROM endpoints
		WHERE prev_token_hash = ? AND retired_at IS NULL ORDER BY token_rotated_at DESC LIMIT 1`, hash).
		Scan(&rt.EndpointID, &rt.OSUser, &rotated, &until)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, ErrNoSuchEndpoint
	}
	if err != nil {
		return nil, err
	}
	if rotated.Valid {
		rt.RotatedAt, _ = time.Parse(rfc, rotated.String)
	}
	if until.Valid {
		rt.Until, _ = time.Parse(rfc, until.String)
	}
	return &rt, nil
}

// EndpointEverHeldToken is the endpoint that holds or once held the token
// whose hash is hash — retired, or reissued away, alike (T906). It answers
// only "whose was this?" for the log line of a refused request; it never
// authenticates anything. ErrNoSuchEndpoint when no endpoint ever held it.
func (s *Store) EndpointEverHeldToken(hash string) (*Endpoint, error) {
	if hash == "" {
		return nil, ErrNoSuchEndpoint
	}
	row := s.read.QueryRow(endpointColumns+
		` FROM endpoints WHERE token_hash = ? OR prev_token_hash = ? ORDER BY enrolled_at DESC LIMIT 1`, hash, hash)
	ep, err := scanEndpoint(row)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, ErrNoSuchEndpoint
	}
	return ep, err
}

// endpointColumns keeps the SELECT list and scanEndpoint in lockstep; they
// drifted apart once already when a column was added.
const endpointColumns = `
	SELECT endpoint_id, account_uuid, label, hostname, os, arch, machine_id,
	       cc_version, agent_version, os_user, team, enrolled_at, last_seen,
	       dropped_pre_account, earliest_dropped, dropped_beyond_backfill,
	       backfill_limit, limits_unavailable, retired_at,
	       fleet_head, fleet_behind, fleet_verdict, fleet_follow, fleet_follow_text,
	       fleet_error, fleet_fetched, fleet_seen_at`

type rowScanner interface{ Scan(...any) error }

func scanEndpoint(row rowScanner) (*Endpoint, error) {
	var e Endpoint
	var enrolled string
	var lastSeen, account, earliest, retired, fleetSeen sql.NullString
	var fleetBehind sql.NullInt64
	err := row.Scan(&e.ID, &account, &e.Label, &e.Hostname, &e.OS, &e.Arch,
		&e.MachineID, &e.CCVersion, &e.AgentVersion, &e.OSUser, &e.Team, &enrolled, &lastSeen,
		&e.DroppedPreAccount, &earliest, &e.DroppedBeyondBackfill,
		&e.BackfillLimit, &e.LimitsUnavailable, &retired,
		&e.FleetHead, &fleetBehind, &e.FleetVerdict, &e.FleetFollow, &e.FleetFollowText,
		&e.FleetError, &e.FleetFetched, &fleetSeen)
	if err != nil {
		return nil, err
	}
	e.RetiredAt = parseNullTime(retired)
	if fleetBehind.Valid {
		n := int(fleetBehind.Int64)
		e.FleetBehind = &n
	}
	e.FleetSeenAt = parseNullTime(fleetSeen)
	e.AccountUUID = account.String
	e.EnrolledAt, _ = time.Parse(rfc, enrolled)
	if lastSeen.Valid {
		if t, err := time.Parse(rfc, lastSeen.String); err == nil {
			e.LastSeen = &t
		}
	}
	e.EarliestDropped = parseNullTime(earliest)
	return &e, nil
}

// TouchEndpoint records what an endpoint reported about itself on this push.
//
// login says whether this batch carries the endpoint's OWN Claude Code login.
// Only such a batch may CHANGE endpoints.account_uuid: a batch for a
// subscription merely observed running on the machine says nothing about what
// the machine is logged into, and letting it write there is what manufactured a
// switch history out of ordinary concurrency.
//
// An endpoint that has never reported is the exception — it takes whatever
// arrives first, including from an agent too old to say. Refusing to fill an
// empty slot would leave the endpoint with no account at all, and every
// account-scoped query (limits above all) silently blind to it.
//
// prevWasLogin says whether the outgoing account had itself been established by
// a login batch. Only then is a change a real logout/login; otherwise it is a
// provisional guess being corrected, which is not a seam in the history.
//
// fleet is the login's claude-fleet reading when this batch carries one, and
// nil when it does not. nil leaves the fleet_* columns exactly as they were:
// the guest, limits and Codex batches of the same endpoint never carry it, and
// letting them blank it would make the column flicker to "never reported"
// several times a minute -- the same reason cc_version is COALESCEd above.
func (s *Store) TouchEndpoint(endpointID string, id model.Identity, agentVersion string, login bool, fleet *model.FleetVersion) (prevAccount string, prevWasLogin bool, err error) {
	var prev sql.NullString
	if err := s.read.QueryRow(`SELECT account_uuid FROM endpoints WHERE endpoint_id = ?`,
		endpointID).Scan(&prev); err != nil {
		return "", false, fmt.Errorf("look up endpoint: %w", err)
	}
	prevAccount = prev.String

	if prevAccount != "" {
		var origin string
		switch err := s.read.QueryRow(`
			SELECT origin FROM endpoint_accounts
			WHERE endpoint_id = ? AND account_uuid = ?`, endpointID, prevAccount).Scan(&origin); {
		case err == nil:
			prevWasLogin = origin == string(model.OriginLogin)
		case errors.Is(err, sql.ErrNoRows):
			// Recorded before this table existed. Treat it as a login: that is
			// what the old code meant by endpoints.account_uuid.
			prevWasLogin = true
		default:
			return "", false, fmt.Errorf("look up endpoint account origin: %w", err)
		}
	}

	// The enrollment a first report stamps (task MPCX): computed from one
	// read, applied only to a row still unstamped, and the identity
	// generation moves only when something is actually stamped.
	stampUser, changed := s.stampPlan(endpointID, id.OSUser, id.Hostname)
	if changed {
		defer s.identityChanged()
	}
	if login || prevAccount == "" {
		_, err = s.write.Exec(`
			UPDATE endpoints SET account_uuid = ?, hostname = ?, os = ?, arch = ?,
			       machine_id = COALESCE(NULLIF(?,''), machine_id),
			       cc_version = COALESCE(NULLIF(?,''), cc_version), agent_version = ?, os_user = ?,
			       last_seen = ?, enrolled_host = CASE WHEN enrolled_host = '' THEN ? ELSE enrolled_host END,
			       enrolled_user = CASE WHEN enrolled_user <> '' THEN enrolled_user ELSE ? END
			WHERE endpoint_id = ?`,
			id.AccountUUID, id.Hostname, id.OS, id.Arch, id.MachineID,
			id.CCVersion, agentVersion, id.OSUser, fmtTime(time.Now()), id.Hostname, stampUser, endpointID)
	} else {
		// Everything except the account: the machine is still reporting, and
		// its hardware facts are just as true on a secondary batch.
		_, err = s.write.Exec(`
			UPDATE endpoints SET hostname = ?, os = ?, arch = ?,
			       machine_id = COALESCE(NULLIF(?,''), machine_id),
			       cc_version = COALESCE(NULLIF(?,''), cc_version), agent_version = ?, os_user = ?,
			       last_seen = ?, enrolled_host = CASE WHEN enrolled_host = '' THEN ? ELSE enrolled_host END,
			       enrolled_user = CASE WHEN enrolled_user <> '' THEN enrolled_user ELSE ? END
			WHERE endpoint_id = ?`,
			id.Hostname, id.OS, id.Arch, id.MachineID,
			id.CCVersion, agentVersion, id.OSUser, fmtTime(time.Now()), id.Hostname, stampUser, endpointID)
	}
	if err != nil {
		return "", false, fmt.Errorf("touch endpoint: %w", err)
	}
	if fleet != nil {
		if err := s.touchFleetVersion(endpointID, fleet); err != nil {
			return "", false, err
		}
	}
	return prevAccount, prevWasLogin, nil
}

// touchFleetVersion writes one fleet-install-version reading onto the
// endpoint, whole. A separate statement from the touch above on purpose: the
// "absent batch keeps the old value" rule is then structural (the statement
// does not run) rather than a COALESCE per column -- and fleet_behind could
// not use that trick anyway, because for it NULL is a value the reading can
// legitimately carry, not the marker for "did not say".
func (s *Store) touchFleetVersion(endpointID string, fv *model.FleetVersion) error {
	var behind any
	if fv.Behind != nil {
		behind = *fv.Behind
	}
	seen := fv.ObservedAt
	if seen.IsZero() {
		seen = time.Now()
	}
	_, err := s.write.Exec(`
		UPDATE endpoints SET fleet_head = ?, fleet_behind = ?, fleet_verdict = ?,
		       fleet_follow = ?, fleet_follow_text = ?, fleet_error = ?,
		       fleet_fetched = ?, fleet_seen_at = ?
		WHERE endpoint_id = ?`,
		fv.Head, behind, fv.Verdict, fv.FollowVerdict, fv.Follow, fv.Error,
		fv.Fetched, fmtTime(seen), endpointID)
	if err != nil {
		return fmt.Errorf("touch endpoint fleet version: %w", err)
	}
	return nil
}

// RecordEndpointAccount notes that this endpoint was seen running account,
// extending the window rather than replacing anything. Several accounts on one
// endpoint are normal and concurrent, so these rows accumulate; they never
// compete.
func (s *Store) RecordEndpointAccount(endpointID, account string, origin model.AccountOrigin) error {
	if account == "" {
		return nil
	}
	now := fmtTime(time.Now())
	if origin == "" {
		origin = model.OriginSession
	}
	_, err := s.write.Exec(`
		INSERT INTO endpoint_accounts (endpoint_id, account_uuid, origin, first_seen, last_seen)
		VALUES (?,?,?,?,?)
		ON CONFLICT(endpoint_id, account_uuid) DO UPDATE SET
		  last_seen = excluded.last_seen,
		  -- 'login' is the stronger claim: once an account has been seen as
		  -- this endpoint's own login, a later session sighting must not
		  -- demote it back to a guest.
		  origin = CASE WHEN endpoint_accounts.origin = 'login' THEN 'login'
		                ELSE excluded.origin END`,
		endpointID, account, string(origin), now, now)
	if err != nil {
		return fmt.Errorf("record endpoint account: %w", err)
	}
	return nil
}

// DemoteEndpointLogin marks any OTHER account on this endpoint as a guest.
//
// An endpoint has exactly one login at a time and any number of concurrent
// guests — the whole point of endpoint_accounts. But 'login' is sticky, so that
// a session sighting cannot demote a real login, and nothing ever un-stuck it:
// after a genuine logout/login the previous account kept claiming to be this
// machine's own login, and the dashboard showed one machine with two.
//
// The row is not deleted. Sessions started under the old account keep running
// and keep reporting, which is exactly what 'session' means.
func (s *Store) DemoteEndpointLogin(endpointID, keepLogin string) error {
	_, err := s.write.Exec(`
		UPDATE endpoint_accounts SET origin = 'session'
		WHERE endpoint_id = ? AND account_uuid <> ? AND origin = 'login'`,
		endpointID, keepLogin)
	if err != nil {
		return fmt.Errorf("demote endpoint login: %w", err)
	}
	return nil
}

// RecordAccountSwitch notes that an endpoint changed the account it is logged
// into. Call it only for a login-origin batch — see TouchEndpoint.
func (s *Store) RecordAccountSwitch(endpointID, from, to string) error {
	_, err := s.write.Exec(`
		INSERT INTO account_switches (endpoint_id, from_account, to_account, observed_at)
		VALUES (?,?,?,?)`, endpointID, from, to, fmtTime(time.Now()))
	if err != nil {
		return fmt.Errorf("record account switch: %w", err)
	}
	return nil
}

// InsertEvents stores events, ignoring ones already present.
//
// Returns how many were new and how many were duplicates, which the agent uses
// to confirm its cursor is behaving.
func (s *Store) InsertEvents(evs []model.UsageEvent) (inserted, deduped int, err error) {
	if len(evs) == 0 {
		return 0, 0, nil
	}
	tx, err := s.write.Begin()
	if err != nil {
		return 0, 0, fmt.Errorf("begin: %w", err)
	}
	defer tx.Rollback()

	stmt, err := tx.Prepare(s.d.insertIgnore(`
		INSERT OR IGNORE INTO usage_events (
		  account_uuid, endpoint_id, session_id, message_uuid, request_id, ts, model,
		  input_tokens, output_tokens, cache_create_5m_tokens, cache_create_1h_tokens,
		  cache_read_tokens, thinking_tokens, web_search_requests, web_fetch_requests,
		  cost_usd, cwd, os_user, git_branch, entrypoint, effort, is_sidechain, source,details_json,cache_write_tokens,cache_write_known_events,provider,issue_number,git_repo
		) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)`))
	if err != nil {
		return 0, 0, fmt.Errorf("prepare insert: %w", err)
	}
	defer stmt.Close()

	rstmt, err := tx.Prepare(s.d.rollupInsertSQL())
	if err != nil {
		return 0, 0, fmt.Errorf("prepare rollup upsert: %w", err)
	}
	defer rstmt.Close()

	for i := range evs {
		e := &evs[i]
		e.Source = model.UsageSource(e.Source)
		// The shipper sends the upstream inside details; a sender that sets the
		// field directly wins. Neither is inferred when both are absent.
		if e.Provider == "" && e.Details != nil {
			e.Provider = e.Details.Provider
		}
		if e.Source == model.SourceCodex {
			res, err := tx.Exec(s.d.insertIgnore(`INSERT OR IGNORE INTO codex_request_keys(message_uuid) VALUES(?)`), e.MessageUUID)
			if err != nil {
				return 0, 0, err
			}
			n, err := res.RowsAffected()
			if err != nil {
				return 0, 0, err
			}
			if n == 0 || e.EnrichOnly {
				deduped++
				if err := enrichCodex(s.d, tx, e); err != nil {
					return 0, 0, err
				}
				continue
			}
		}
		details, _ := json.Marshal(e.Details)
		write, known := cacheWrite(e)
		var cost any
		if e.CostUSD != nil {
			cost = *e.CostUSD
		}
		res, err := stmt.Exec(
			e.AccountUUID, e.EndpointID, e.SessionID, e.MessageUUID, e.RequestID,
			fmtTime(e.TS), e.Model,
			e.InputTokens, e.OutputTokens, e.CacheCreate5m, e.CacheCreate1h,
			e.CacheRead, e.Thinking, e.WebSearchRequests, e.WebFetchRequests,
			cost, e.CWD, e.OSUser, e.GitBranch, e.Entrypoint, e.Effort, e.IsSidechain, e.Source, string(details), write, known, e.Provider,
			issueNumber(e.GitBranch), declaredRepo(e.GitRepo))
		if err != nil {
			return 0, 0, fmt.Errorf("insert event %s: %w", e.MessageUUID, err)
		}
		if n, _ := res.RowsAffected(); n > 0 {
			inserted++
			if err := rollupUpsert(rstmt, e); err != nil {
				return 0, 0, fmt.Errorf("rollup event %s: %w", e.MessageUUID, err)
			}
		} else {
			deduped++
			if err := enrichCodex(s.d, tx, e); err != nil {
				return 0, 0, err
			}
		}
	}
	if err := tx.Commit(); err != nil {
		return 0, 0, fmt.Errorf("commit: %w", err)
	}
	return inserted, deduped, nil
}

// InsertLimits stores one limits observation.
// LimitsSourceHub / LimitsSourceCore say who filed a limits reading: the hub
// (every row before the column, and every reading the hub still files) or the
// credential gateway's core.
const (
	LimitsSourceHub  = "hub"
	LimitsSourceCore = "credgate"
)

func limitsSource(s string) string {
	if s == "" {
		return LimitsSourceHub
	}
	return s
}

func (s *Store) InsertLimits(snap *model.LimitsSnapshot) error {
	scoped, err := json.Marshal(snap.Scoped)
	if err != nil {
		return fmt.Errorf("encode scoped windows: %w", err)
	}
	_, err = s.write.Exec(`
		INSERT INTO limit_snapshots (
		  account_uuid, endpoint_id, observed_at,
		  five_hour_pct, five_hour_resets_at, seven_day_pct, seven_day_resets_at,
		  scoped_json, extra_usage_json, spend_json, raw_json, source
		) VALUES (?,?,?,?,?,?,?,?,?,?,?,?)`,
		snap.AccountUUID, snap.EndpointID, fmtTime(snap.ObservedAt),
		snap.FiveHour.Utilization, fmtTimePtr(snap.FiveHour.ResetsAt),
		snap.SevenDay.Utilization, fmtTimePtr(snap.SevenDay.ResetsAt),
		string(scoped), snap.ExtraUsageJSON, snap.SpendJSON, snap.RawJSON, limitsSource(snap.Source))
	if err != nil {
		return fmt.Errorf("insert limits snapshot: %w", err)
	}
	for _, c := range snap.ModelClaims {
		if c.Model == "" || c.Claim == "" {
			continue
		}
		at := c.ObservedAt
		if at.IsZero() {
			at = snap.ObservedAt
		}
		// Latest wins, and only a NEWER reading replaces one: a spooled batch
		// delivered late must not roll a cap back to what it used to be.
		_, err = s.write.Exec(`
			INSERT INTO model_claims (
			  account_uuid, model, claim, utilization, status, resets_at,
			  surpassed_threshold, observed_at
			) VALUES (?,?,?,?,?,?,?,?)
			ON CONFLICT(account_uuid, model, claim) DO UPDATE SET
			  utilization = excluded.utilization, status = excluded.status,
			  resets_at = excluded.resets_at,
			  surpassed_threshold = excluded.surpassed_threshold,
			  observed_at = excluded.observed_at
			WHERE excluded.observed_at >= model_claims.observed_at`,
			snap.AccountUUID, c.Model, c.Claim, c.Utilization, c.Status,
			fmtTimePtr(c.ResetsAt), c.SurpassedThreshold, fmtTime(at))
		if err != nil {
			return fmt.Errorf("record model claim %s/%s: %w", c.Model, c.Claim, err)
		}
	}
	return nil
}

// PruneEvents deletes raw events older than the retention window. Rollups and
// limit snapshots are unaffected.
func (s *Store) PruneEvents(olderThan time.Time) (int64, error) {
	res, err := s.write.Exec(`DELETE FROM usage_events WHERE ts < ?`, fmtTime(olderThan))
	if err != nil {
		return 0, fmt.Errorf("prune events: %w", err)
	}
	n, _ := res.RowsAffected()
	return n, nil
}

// PruneObservations deletes limit_snapshots and account_usage_observations rows
// older than the retention window (claude-fleet#1818), on the same cut as
// PruneEvents. Every read path that is not a time window asks for the LATEST
// row of a group, so that row survives however old it is:
//   - limit_snapshots: the newest per (account, endpoint) — LatestLimitsFrom —
//     and the newest with a seven_day_resets_at per account —
//     ResolveFingerprint / DuplicateAccountsBySchedule;
//   - account_usage_observations: the newest per (account, source) — AccountUsage.
//
// LimitsHistory is a time window, bounded like the usage charts beside it.
func (s *Store) PruneObservations(olderThan time.Time) (snapshots, observations int64, err error) {
	res, err := s.write.Exec(`
		DELETE FROM limit_snapshots
		 WHERE observed_at < ?
		   AND observed_at < (SELECT MAX(l.observed_at) FROM limit_snapshots l
		                       WHERE l.account_uuid = limit_snapshots.account_uuid
		                         AND l.endpoint_id = limit_snapshots.endpoint_id)
		   AND (seven_day_resets_at IS NULL
		        OR observed_at < (SELECT MAX(l.observed_at) FROM limit_snapshots l
		                           WHERE l.account_uuid = limit_snapshots.account_uuid
		                             AND l.seven_day_resets_at IS NOT NULL))`,
		fmtTime(olderThan))
	if err != nil {
		return 0, 0, fmt.Errorf("prune limit snapshots: %w", err)
	}
	snapshots, _ = res.RowsAffected()
	res, err = s.write.Exec(`
		DELETE FROM account_usage_observations
		 WHERE observed_at < ?
		   AND observed_at < (SELECT MAX(o.observed_at) FROM account_usage_observations o
		                       WHERE o.account_uuid = account_usage_observations.account_uuid
		                         AND o.source = account_usage_observations.source)`,
		observationTime(olderThan))
	if err != nil {
		return snapshots, 0, fmt.Errorf("prune account usage observations: %w", err)
	}
	observations, _ = res.RowsAffected()
	return snapshots, observations, nil
}

// SetEndpointTeam allocates an endpoint's spend to a team.
//
// Operator-side on purpose: this is the only writer of endpoints.team, and the
// ingest path (TouchEndpoint) deliberately does not name the column. Passing an
// empty team un-assigns it.
func (s *Store) SetEndpointTeam(endpointID, team string) error {
	if endpointID == "" {
		return fmt.Errorf("endpoint id is required")
	}
	res, err := s.write.Exec(`UPDATE endpoints SET team = ? WHERE endpoint_id = ?`, team, endpointID)
	if err != nil {
		return fmt.Errorf("set endpoint team: %w", err)
	}
	if n, _ := res.RowsAffected(); n == 0 {
		return fmt.Errorf("no endpoint %q on this hub (run `ccquota team --list` to see them)", endpointID)
	}
	return nil
}
