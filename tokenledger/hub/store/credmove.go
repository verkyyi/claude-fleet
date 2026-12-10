package store

import (
	"context"
	"crypto/sha256"
	"database/sql"
	"errors"
	"fmt"
	"io"
	"math"
	"math/rand"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"time"
)

// Moving the credential gateway core's rows between a hub's database and a
// core's (docs/dev/CRED-GATEWAY.md §7 P2a; `ccquota credgate migrate`).
//
// The rows are the ones the «第一次在内部环境打开远程接法» list names — the
// sources and their key row, the pass register, bindings, revocations, the
// ledger, the audit and the readings — plus the core's other own tables
// (§1.4: affinity, pool-login nonces, the old person buckets, plan capacity).
// The same move runs either way: hub → core before a cut-over, core → hub to
// go back to embedded.
//
// Every table says how a row that is on both sides is judged
// (credSpecs), so a second run copies nothing and a row the target holds
// newer is left as it is:
//
//   - by key, the newer one wins (a source's version, a binding's rev, a
//     revocation's time …); same age and different content is a conflict —
//     reported, the target's row kept, the run fails;
//   - a pass (fleet_session_creds) is merged: the later expiry and renewal,
//     and a revocation either side holds;
//   - the ledger (pool_usage) moves by id: the hub mirrors the core's
//     ledger by id (CredgateLedgerTick), so the two must keep one id space;
//     an id holding different rows on the two sides is a conflict;
//   - the audit and the readings move by content: a row whose every column
//     (but the id) the target already has as often is not copied again.
//
// Ciphertext is copied as it is: a source is sealed under the vault key with
// (principal, provider, account, half) as additional data — nothing that
// names a database — so the core opens it with the same vault key (the KMS
// key and identity, or CCQUOTA_FLEET_CRED_KEY) and nothing is re-sealed.
// fleet_cred_key, the KMS-wrapped data key, moves with them.

// CredMoveOptions steer CredMove.
type CredMoveOptions struct {
	// DryRun reads both sides and says what would move; nothing is written.
	DryRun bool
	// Prune deletes the target's rows of a prunable table (the sources and
	// the revocations) that the source no longer has: a source deleted, a
	// revocation lifted since the last run. Off, they are only counted.
	Prune bool
	// Sample is how many keyed rows per table are re-read one by one after
	// the copy (0 = 20).
	Sample int
	// AuditSince limits fleet_cred_audit to rows at or after it (zero = all).
	AuditSince time.Time
	// Force lets a prune delete more than pruneLimit allows.
	Force bool
	// ReplaceKey lets the move replace (or delete) a data key the target
	// holds while it seals no source yet — a core that started on an empty
	// database under KMS made one of its own. Off, a different key there is
	// refused: whether the core can open the source's key after a restart
	// (the same KMS key, its decrypt permission) the move cannot tell.
	ReplaceKey bool
	// SourceLive: the source is still being written (the first pass, the hub
	// serving). The check after the copy then reports what moved on since the
	// read instead of failing on it; conflicts and changed rows still fail.
	SourceLive bool
	// Batch is how many writes go in one target transaction (0 = 1000). A
	// move cut short has committed whole batches only; run it again.
	Batch int
	// Out gets the report (nil = discarded).
	Out io.Writer

	// test seams: run before a table's writes / before its check
	beforeWrite, beforeCheck func(table string)
}

// CredMoveTable is one table's part of the report.
type CredMoveTable struct {
	Table  string
	Source int64 // rows the move looked at on each side, before it
	Target int64
	Insert int64
	Update int64
	Delete int64
	// KeptNewer: on both sides, the target's newer — left as it is.
	KeptNewer int64
	// Conflicts: on both sides, neither newer, different content — left.
	Conflicts    int64
	ConflictKeys []string
	// OnlyTarget: rows of a keyed table the source does not have.
	OnlyTarget int64
	Note       string
	// Changed: rows the target wrote between the read and the write — left
	// as the target has them (every write compares what it read).
	Changed int64
	// PruneRefused: the prune would delete more than pruneLimit allows;
	// nothing of the table was written (Force overrides).
	PruneRefused bool

	// The check after a move that wrote (not on a dry run).
	After     int64 // the target's rows after it
	Residual  int64 // what a second run would still do
	Sampled   int
	SampleBad int
	Checked   bool
}

// CredMoveReport is the whole move.
type CredMoveReport struct {
	Tables []CredMoveTable
	// Failed names the tables with a conflict or a failed check.
	Failed []string
	// KeyReplaced: the target held a data key (fleet_cred_key) that sealed
	// nothing and the source's replaced it — a running core must restart.
	KeyReplaced bool
	// KeyConflict: the two sides hold different data keys and the target's
	// seals sources; nothing was written (the sealed rows would not open).
	KeyConflict bool
	// KeyReplaceRefused: the target seals nothing yet but holds another
	// data key, and ReplaceKey was not given; nothing was written.
	KeyReplaceRefused bool
}

// OK is a move with no conflict and every check passed.
func (r *CredMoveReport) OK() bool { return len(r.Failed) == 0 }

type credKind int

const (
	moveByKey     credKind = iota // natural key; decide() judges a row on both sides
	moveByID                      // the integer id is the identity (the ledger)
	moveByContent                 // every column but id (append-only logs)
)

// credSpec is how one table moves.
type credSpec struct {
	table string
	kind  credKind
	key   []string // moveByKey / moveByID
	// newer orders two rows of one key (moveByKey): the columns compared in
	// turn, numbers as numbers and times as times.
	newer []string
	// merge, instead of newer: the row both sides should hold; ok false is a
	// conflict.
	merge func(c *credCols, s, d []any) ([]any, bool)
	// cas are the columns an update or delete compares with the target's row
	// as read (nil = newer, else every column but the key).
	cas   []string
	prune bool
	// where narrows the rows considered on BOTH sides, its arguments read
	// from the source.
	where func(ctx context.Context, src *Store, o *CredMoveOptions) (string, []any, error)
	note  string
	// canon rewrites a row as read, on both sides, to the one spelling of
	// what it means (nil = none).
	canon func(c *credCols, row []any)
}

// CredMoveTables is every table CredMove moves, in its order: the order of
// impact if a hub went back without it (sources, passes and revocations,
// the ledger, bindings, then the rest).
func CredMoveTables() []string {
	out := make([]string, len(credSpecs))
	for i, s := range credSpecs {
		out[i] = s.table
	}
	return out
}

var credSpecs = []credSpec{
	{table: "fleet_cred_key", kind: moveByKey, key: []string{"id"}, merge: mergeDataKey},
	// created_at first: a source deleted and stored again starts over at
	// version 1, and is still the newer one
	{table: "fleet_credentials", kind: moveByKey, key: []string{"principal_id", "provider", "account"},
		newer: []string{"created_at", "version", "updated_at"}, prune: true, canon: canonPool},
	{table: "fleet_session_creds", kind: moveByKey, key: []string{"id"}, merge: mergePass,
		cas: []string{"expires_at", "renewed_at", "revoked_at"}},
	{table: "fleet_cred_revocations", kind: moveByKey, key: []string{"hostname", "principal_id"},
		newer: []string{"revoked_at"}, prune: true},
	{table: "pool_usage", kind: moveByID, key: []string{"id"}},
	{table: "fleet_person_usage", kind: moveByKey, key: []string{"principal", "provider", "bucket"},
		newer: []string{"tokens", "requests"}},
	{table: "fleet_session_binds", kind: moveByKey, key: []string{"worker_id", "provider"},
		newer: []string{"rev", "updated_at"}},
	{table: "fleet_codex_affinity", kind: moveByKey, key: []string{"worker_id", "reference"},
		newer: []string{"expires_at"}},
	{table: "fleet_pool_login_used", kind: moveByKey, key: []string{"nonce"}, newer: []string{"expires_at"}},
	{table: "subscription_capacity_revisions", kind: moveByKey, key: []string{"revision"}},
	{table: "subscription_capacity_head", kind: moveByKey, key: []string{"id"}, newer: []string{"revision"}},
	{table: "fleet_credential_quota", kind: moveByKey, key: []string{"credential_id"}, newer: []string{"at"}},
	{table: "fleet_cred_audit", kind: moveByContent, where: auditSince},
	{table: "limit_snapshots", kind: moveByContent, where: readingsOfSources,
		note: "readings filed under a source's identity (fleet_credential_quota)"},
	{table: "quota_snapshots", kind: moveByKey,
		key:   []string{"account_uuid", "source", "profile_id", "endpoint_id", "observed_at", "observation"},
		where: readingsOfSources, note: "readings filed under a source's identity (fleet_credential_quota)"},
}

func auditSince(_ context.Context, _ *Store, o *CredMoveOptions) (string, []any, error) {
	if o.AuditSince.IsZero() {
		return "", nil, nil
	}
	return "at >= ?", []any{fmtTime(o.AuditSince)}, nil
}

// readingsOfSources: the readings the core files are under a credential's
// identity (credgate/readings.go), which this tool cannot compute (it is in
// the sealed secret); every identity whose quota was ever read is in
// fleet_credential_quota, and only those are the core's.
func readingsOfSources(ctx context.Context, src *Store, _ *CredMoveOptions) (string, []any, error) {
	ids, err := scanStringsCtx(ctx, src.read, `SELECT credential_id FROM fleet_credential_quota ORDER BY credential_id`)
	if err != nil {
		return "", nil, err
	}
	if len(ids) == 0 {
		return "1 = 0", nil, nil
	}
	args := make([]any, len(ids))
	for i, id := range ids {
		args[i] = id
	}
	return "account_uuid IN (" + strings.TrimSuffix(strings.Repeat("?, ", len(ids)), ", ") + ")", args, nil
}

func scanStringsCtx(ctx context.Context, db *sql.DB, q string, args ...any) ([]string, error) {
	rows, err := db.QueryContext(ctx, q, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []string
	for rows.Next() {
		var s string
		if err := rows.Scan(&s); err != nil {
			return nil, err
		}
		out = append(out, s)
	}
	return out, rows.Err()
}

// canonPool: a source with pool_id ” is in its default pool (hub_orgs.go:
// read, not only written), which a hub's or core's start stamps in — the
// two spellings are one row.
func canonPool(c *credCols, row []any) {
	i, ok := c.idx["pool_id"]
	if !ok || moveNorm(row[i]) != "s" {
		return
	}
	if moveNorm(row[c.idx["principal_id"]]) == "s"+PoolPrincipal {
		row[i] = PoolPlatformDefault
		return
	}
	row[i] = personalPoolPrefix + strings.TrimPrefix(moveNorm(row[c.idx["principal_id"]]), "s")
}

// mergeDataKey is the data key both sides hold: one key (made at the same
// time) re-wrapped later — perhaps under another KMS key, RewrapVaultKey — is
// the newer one; anything else is two keys — a conflict.
func mergeDataKey(c *credCols, s, d []any) ([]any, bool) {
	if i, ok := c.idx["created_at"]; !ok || moveNorm(s[i]) != moveNorm(d[i]) {
		return nil, false
	}
	i, ok := c.idx["rewrapped_at"]
	if !ok {
		return nil, false
	}
	switch moveCmp(s[i], d[i]) {
	case 1:
		return s, true
	case -1:
		return d, true
	}
	return nil, false
}

// mergePass is a pass row both sides hold: what was issued is the same; the
// later expiry and renewal win, and a revocation on either side stays.
func mergePass(c *credCols, s, d []any) ([]any, bool) {
	for i, n := range c.names {
		switch n {
		case "expires_at", "renewed_at", "revoked_at", "revoked_by", "reason":
			continue
		}
		if moveNorm(s[i]) != moveNorm(d[i]) {
			return nil, false
		}
	}
	out := append([]any(nil), d...)
	for _, n := range []string{"expires_at", "renewed_at"} {
		if i, ok := c.idx[n]; ok && moveCmp(s[i], d[i]) > 0 {
			out[i] = s[i]
		}
	}
	if i, ok := c.idx["revoked_at"]; ok && d[i] == nil && s[i] != nil {
		for _, n := range []string{"revoked_at", "revoked_by", "reason"} {
			if j, ok := c.idx[n]; ok {
				out[j] = s[j]
			}
		}
	}
	return out, true
}

type credCols struct {
	names []string
	idx   map[string]int
}

func newCredCols(names []string) *credCols {
	c := &credCols{names: names, idx: map[string]int{}}
	for i, n := range names {
		c.idx[n] = i
	}
	return c
}

// moveNorm is a value as both databases' drivers would say it: SQLite and
// Postgres hand back the same TEXT as string, an INTEGER as int64 (or
// int32), a REAL as float64, a BLOB / BYTEA as []byte.
func moveNorm(v any) string {
	switch x := v.(type) {
	case nil:
		return "\x00"
	case int64:
		return "n" + strconv.FormatInt(x, 10)
	case int32:
		return "n" + strconv.FormatInt(int64(x), 10)
	case int:
		return "n" + strconv.FormatInt(int64(x), 10)
	case bool:
		if x {
			return "n1"
		}
		return "n0"
	case float64:
		if x == math.Trunc(x) && math.Abs(x) < 1e15 {
			return "n" + strconv.FormatInt(int64(x), 10)
		}
		return "n" + strconv.FormatFloat(x, 'g', -1, 64)
	case float32:
		return moveNorm(float64(x))
	case []byte:
		return "s" + string(x)
	case string:
		return "s" + x
	case time.Time:
		return "s" + x.UTC().Format(rfc)
	default:
		return "s" + fmt.Sprint(x)
	}
}

// moveCmp orders two values of one column: numbers as numbers, two times as
// times (RFC3339Nano drops trailing zeros, so the text does not sort), NULL
// before anything.
func moveCmp(a, b any) int {
	if a == nil || b == nil {
		switch {
		case a == nil && b == nil:
			return 0
		case a == nil:
			return -1
		}
		return 1
	}
	fa, aNum := moveNum(a)
	fb, bNum := moveNum(b)
	if aNum && bNum {
		switch {
		case fa < fb:
			return -1
		case fa > fb:
			return 1
		}
		return 0
	}
	sa, sb := moveNorm(a), moveNorm(b)
	ta, ea := time.Parse(rfc, strings.TrimPrefix(sa, "s"))
	tb, eb := time.Parse(rfc, strings.TrimPrefix(sb, "s"))
	if ea == nil && eb == nil {
		return ta.Compare(tb)
	}
	return strings.Compare(sa, sb)
}

func moveNum(v any) (float64, bool) {
	switch x := v.(type) {
	case int64:
		return float64(x), true
	case int32:
		return float64(x), true
	case int:
		return float64(x), true
	case float64:
		return x, true
	case float32:
		return float64(x), true
	}
	return 0, false
}

func moveHash(vals []any, skip int) [32]byte {
	h := sha256.New()
	for i, v := range vals {
		if i == skip {
			continue
		}
		n := moveNorm(v)
		fmt.Fprintf(h, "%d:%s", len(n), n)
	}
	var out [32]byte
	copy(out[:], h.Sum(nil))
	return out
}

func moveKey(c *credCols, key []string, row []any) string {
	parts := make([]string, len(key))
	for i, k := range key {
		parts[i] = moveNorm(row[c.idx[k]])
	}
	return strings.Join(parts, "\x1f")
}

// moveKeyText is a key for the report: the values, not the encoding.
func moveKeyText(c *credCols, key []string, row []any) string {
	parts := make([]string, len(key))
	for i, k := range key {
		parts[i] = strings.TrimPrefix(moveNorm(row[c.idx[k]]), "s")
		parts[i] = strings.TrimPrefix(parts[i], "n")
	}
	return strings.Join(parts, "/")
}

func rowsSame(a, b []any) bool {
	for i := range a {
		if moveNorm(a[i]) != moveNorm(b[i]) {
			return false
		}
	}
	return true
}

type moveAct int

const (
	actSame moveAct = iota
	actUpdate
	actKeptNewer
	actConflict
)

// decide judges a row both sides hold: the row the target should end with.
func (sp *credSpec) decide(c *credCols, s, d []any, replace bool) ([]any, moveAct) {
	if rowsSame(s, d) {
		return d, actSame
	}
	if replace {
		return s, actUpdate
	}
	if sp.merge != nil {
		m, ok := sp.merge(c, s, d)
		switch {
		case !ok:
			return d, actConflict
		case rowsSame(m, d):
			return d, actKeptNewer
		}
		return m, actUpdate
	}
	for _, n := range sp.newer {
		i := c.idx[n]
		switch moveCmp(s[i], d[i]) {
		case 1:
			return s, actUpdate
		case -1:
			return d, actKeptNewer
		}
	}
	return d, actConflict
}

// MoveRole is how OpenMoveEnd opens one end of a move.
type MoveRole int

const (
	// MoveSource: read-only, no schema pass; it must exist.
	MoveSource MoveRole = iota
	// MoveTarget: created and migrated if new, as `ccquota credgate serve`
	// makes it (the core's database, which may not exist yet).
	MoveTarget
	// MoveTargetExisting: must exist and is opened with no schema pass, no
	// DDL and no backfill (a hub's database going back: the hub's own
	// version made it; a column the source has and it lacks is refused).
	MoveTargetExisting
)

// OpenMoveEnd opens one end of a move: a postgres:// URL is that database, a
// path is a SQLite file — never CCQUOTA_DB_URL, which names one database per
// process and a move has two.
func OpenMoveEnd(src string, role MoveRole) (*Store, error) {
	d, conn := sqliteDialect, src
	switch {
	case isPostgresURL(src):
		d = postgresDialect
	case pgLegNow != nil:
		// the Postgres test leg: a path names its own database
		if u := dbURL(src); u != "" {
			d, conn = postgresDialect, u
		}
	}
	name := "sqlite " + src
	if d.pg() {
		name = "postgres"
		// our own sessions, told apart from a hub's in pg_stat_activity
		conn = withMoveAppName(conn)
	}
	if role == MoveTarget {
		// a forward move's target is a core's database: one that holds a
		// hub's rows is refused before any schema pass touches it (the two
		// databases swapped on the command line)
		if err := refuseHubTarget(d, conn, src, name); err != nil {
			return nil, err
		}
		st, err := openStore(d, conn, name)
		if err != nil {
			return nil, err
		}
		// what `ccquota hub` and `ccquota credgate serve` both make at start
		if err := st.EnsureNodes(); err != nil {
			st.Close()
			return nil, err
		}
		return st, nil
	}
	if !d.pg() {
		if _, err := os.Stat(src); err != nil {
			return nil, fmt.Errorf("%s: %w", src, err)
		}
	}
	st, err := openStoreApplied(d, conn, name, true)
	if err != nil {
		return nil, err
	}
	if role == MoveSource {
		if err := st.SetReadOnly(); err != nil {
			st.Close()
			return nil, err
		}
	}
	return st, nil
}

type dataKeyRow struct{ kms, wrapped, created string }

// same: the one data key — the wrapped bytes as well as the second it was
// made (two keys made in one second, or a row copied and then rewrapped,
// are told apart by the ciphertext; a rewrap of the same key reads as
// another and asks for --replace-core-key, the safe side).
func (k *dataKeyRow) same(o *dataKeyRow) bool {
	return k != nil && o != nil && k.created == o.created && k.wrapped == o.wrapped
}

// moveKeyRow is a database's fleet_cred_key row (nil: none).
func moveKeyRow(ctx context.Context, st *Store) (*dataKeyRow, error) {
	var k dataKeyRow
	err := st.write.QueryRowContext(ctx, `SELECT kms_key_id, wrapped, created_at FROM fleet_cred_key WHERE id = 1`).Scan(&k.kms, &k.wrapped, &k.created)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	return &k, nil
}

// MoveAppName is the application_name a move's Postgres sessions carry.
const MoveAppName = "ccquota-credgate-migrate"

func withMoveAppName(conn string) string {
	if strings.Contains(conn, "application_name") {
		return conn
	}
	if isPostgresURL(conn) {
		sep := "?"
		if strings.Contains(conn, "?") {
			sep = "&"
		}
		return conn + sep + "application_name=" + MoveAppName
	}
	return conn + " application_name=" + MoveAppName
}

// ErrMoveTargetIsHub: a forward move's target holds a hub's own rows.
var ErrMoveTargetIsHub = errors.New("the target holds a hub's rows (machines or people) — it is a hub's database, not a core's; are --hub and --core swapped?")

// refuseHubTarget looks at an existing database with no schema pass: rows in
// endpoints (the machines) or hub_users (the people) are a hub's — a core
// never writes either.
func refuseHubTarget(d dialect, conn, src, name string) error {
	if !d.pg() {
		if _, err := os.Stat(src); err != nil {
			return nil // a new file: a new core database
		}
	}
	st, err := openStoreApplied(d, conn, name, true)
	if err != nil {
		return err
	}
	defer st.Close()
	for _, tb := range []string{"endpoints", "hub_users"} {
		ok, err := st.d.tableExists(st.write, tb)
		if err != nil {
			return err
		}
		if !ok {
			continue
		}
		var one int
		err = st.write.QueryRow(`SELECT 1 FROM ` + tb + ` LIMIT 1`).Scan(&one)
		if err == nil {
			return fmt.Errorf("%w (%s has rows)", ErrMoveTargetIsHub, tb)
		}
		if !errors.Is(err, sql.ErrNoRows) {
			return err
		}
	}
	return nil
}

// MoveTargetSources is how many sources the database holds (a forward move
// into a core that already holds some asks for --yes).
func (s *Store) MoveTargetSources(ctx context.Context) (int64, error) {
	var n int64
	err := s.write.QueryRowContext(ctx, `SELECT COUNT(*) FROM fleet_credentials`).Scan(&n)
	return n, err
}

// MoveSessions is who else is connected to a move's target database.
type MoveSessions struct {
	// Others: sessions this role can read, one line each (pid, role,
	// application_name, address, state).
	Others []string
	// Hidden: sessions of another role whose details this role cannot read
	// (neither superuser nor pg_read_all_stats) — whether a hub is among them
	// cannot be told. One line each: pid, role and application_name, which
	// Postgres shows every reader; backend_type, state and the rest it hides.
	Hidden []string
}

// MoveOtherSessions is who else is connected to this database but a move's
// own sessions (application_name MoveAppName) — on Postgres, from
// pg_stat_activity: a hub replica still running, or anything else that may
// write it. A role that may not read another role's sessions sees their
// backend_type, state and query hidden (NULL, '<insufficient privilege>');
// pid, role and application_name stay visible. Such a session is listed in
// Hidden, never filtered out. A row with no role (usename NULL) is a server
// process — autovacuum, a background worker, a walsender — never a hub: it
// is skipped, so a managed Postgres's own workers do not read as unsure.
// SQLite cannot see another process holding the file: nothing (the
// operator's --hub-stopped and the /healthz probe are all there is).
func (s *Store) MoveOtherSessions(ctx context.Context) (MoveSessions, error) {
	if !s.d.pg() {
		return MoveSessions{}, nil
	}
	return moveOtherSessions(ctx, s.write)
}

// moveOtherSessions runs the query on db as it is (no placeholder: the one
// value is the constant MoveAppName).
func moveOtherSessions(ctx context.Context, db *sql.DB) (MoveSessions, error) {
	rows, err := db.QueryContext(ctx, `SELECT pid, usename::text, COALESCE(application_name, ''),
		COALESCE(client_addr::text, 'local'), COALESCE(state, ''), COALESCE(query, '') = '<insufficient privilege>'
		FROM pg_stat_activity
		WHERE datname = current_database() AND pid <> pg_backend_pid()
		AND usename IS NOT NULL
		AND COALESCE(backend_type, 'client backend') = 'client backend'
		AND COALESCE(application_name, '') <> '`+MoveAppName+`' ORDER BY pid`)
	if err != nil {
		return MoveSessions{}, err
	}
	defer rows.Close()
	var out MoveSessions
	for rows.Next() {
		var pid int64
		var role, app, addr, state string
		var hidden bool
		if err := rows.Scan(&pid, &role, &app, &addr, &state, &hidden); err != nil {
			return MoveSessions{}, err
		}
		if app == "" {
			app = "-"
		}
		if hidden {
			out.Hidden = append(out.Hidden, fmt.Sprintf("pid %d role %s app %s (details hidden from this role)", pid, role, app))
			continue
		}
		out.Others = append(out.Others, fmt.Sprintf("pid %d role %s app %s from %s (%s)", pid, role, app, addr, state))
	}
	return out, rows.Err()
}

// MoveIdentity names the database itself, not the way to it: two spellings
// of one SQLite file (a symlink, a relative path) or two URLs of one Postgres
// database answer the same.
func (s *Store) MoveIdentity(ctx context.Context) (string, error) {
	if !s.d.pg() {
		fi, err := os.Stat(s.src)
		if err != nil {
			return "", err
		}
		if id := fileIdentity(fi); id != "" {
			return "sqlite:" + id, nil
		}
		abs, err := filepath.EvalSymlinks(s.src)
		if err != nil {
			return "", err
		}
		return "sqlite:" + abs, nil
	}
	var id string
	// the server (its start and port), the database's oid on it and the
	// sources table's oid in it — no name, which a search_path or an alias
	// spells differently
	err := s.write.QueryRowContext(ctx, `SELECT pg_postmaster_start_time()::text || '|' ||
		COALESCE(inet_server_port()::text, '') || '|' ||
		(SELECT oid::text FROM pg_database WHERE datname = current_database()) || '|' ||
		COALESCE(to_regclass('fleet_credentials')::oid::text, '')`).Scan(&id)
	return "postgres:" + id, err
}

// pruneLimit is the most a prune deletes from one table without Force: a
// fifth of the target's rows, at least one, at most 50.
func pruneLimit(target int64) int64 {
	return min(50, max(1, target/5))
}

// pruneRefusal says why a prune of t needs Force ("" = it does not): more
// deletes than pruneLimit, or any delete while the source holds no source at
// all (a wrong or new database on the other side would empty the target —
// a revocations table may well empty itself, the last one lifted, so that
// alone is not the sign; no source on a side that seals some is).
func pruneRefusal(t CredMoveTable, noSources bool) string {
	switch {
	case t.Delete == 0:
		return ""
	case noSources:
		return fmt.Sprintf("the source holds no source at all and %d of the target's %s would go", t.Delete, t.Table)
	case t.Delete > pruneLimit(t.Target):
		return fmt.Sprintf("%d deletes is more than %d (a fifth of %d, at most 50)", t.Delete, pruneLimit(t.Target), t.Target)
	}
	return ""
}

// CredMove moves the core's rows from one database to the other (see the
// top of this file). A dry run writes nothing. A move that wrote checks
// itself: each table re-read in full must need nothing more, and Sample
// keyed rows re-read one by one must match. The report's OK is false on a
// conflict, a row changed under the move, a refused prune or a failed check.
//
// Every write compares what the plan read: an update or delete only lands
// while the target's row still holds the values read (cas), an insert only
// while the key is still free — a row the target wrote meanwhile is left
// and counted (Changed), never overwritten.
func CredMove(ctx context.Context, from, to *Store, o CredMoveOptions) (*CredMoveReport, error) {
	if from == nil || to == nil {
		return nil, errors.New("move: two databases")
	}
	if _, ok := ctx.Deadline(); !ok {
		var cancel context.CancelFunc
		ctx, cancel = context.WithTimeout(ctx, time.Hour)
		defer cancel()
	}
	if o.Sample == 0 {
		o.Sample = 20
	}
	if o.Batch <= 0 {
		o.Batch = 1000
	}
	out := o.Out
	if out == nil {
		out = io.Discard
	}
	// The target's data key may be replaced only while it seals nothing: a
	// core started before the move made one of its own.
	var targetCreds int64
	if err := to.write.QueryRowContext(ctx, `SELECT COUNT(*) FROM fleet_credentials`).Scan(&targetCreds); err != nil {
		return nil, fmt.Errorf("move: count the target's sources: %w", err)
	}
	var srcCreds int64
	if err := from.write.QueryRowContext(ctx, `SELECT COUNT(*) FROM fleet_credentials`).Scan(&srcCreds); err != nil {
		return nil, fmt.Errorf("move: count the source's sources: %w", err)
	}
	rep := &CredMoveReport{}
	// Where each side's data key comes from: a fleet_cred_key row (KMS) or
	// the environment (CCQUOTA_FLEET_CRED_KEY, no row). While the target
	// seals sources, the two must agree — a source sealed one way does not
	// open the other way.
	if targetCreds > 0 {
		var srcKey, dstKey int64
		if err := from.write.QueryRowContext(ctx, `SELECT COUNT(*) FROM fleet_cred_key`).Scan(&srcKey); err != nil {
			return nil, fmt.Errorf("move: read the source's data key: %w", err)
		}
		if err := to.write.QueryRowContext(ctx, `SELECT COUNT(*) FROM fleet_cred_key`).Scan(&dstKey); err != nil {
			return nil, fmt.Errorf("move: read the target's data key: %w", err)
		}
		if (srcKey > 0) != (dstKey > 0) {
			side := func(n int64) string {
				if n > 0 {
					return "a KMS-wrapped data key (fleet_cred_key)"
				}
				return "no data key row (a key from the environment)"
			}
			rep.KeyConflict = true
			rep.Failed = append(rep.Failed, "fleet_cred_key")
			fmt.Fprintf(out, "fleet_cred_key: the source has %s, the target %s and seals %d source(s) — "+
				"nothing was moved; both ends must run on the same vault key (CRED-GATEWAY.md §7 P2a)\n",
				side(srcKey), side(dstKey), targetCreds)
			return rep, nil
		}
	}
	// The target seals nothing yet but holds another data key: replacing it
	// is right only when the core can open the source's after a restart.
	if targetCreds == 0 {
		src, err := moveKeyRow(ctx, from)
		if err != nil {
			return nil, fmt.Errorf("move: read the source's data key: %w", err)
		}
		dst, err := moveKeyRow(ctx, to)
		if err != nil {
			return nil, fmt.Errorf("move: read the target's data key: %w", err)
		}
		if dst != nil && !src.same(dst) {
			what := "replaced by the source's (KMS key " + func() string {
				if src == nil {
					return ""
				}
				return src.kms
			}() + ")"
			if src == nil {
				what = "deleted (the source has none: its key comes from the environment)"
			}
			if !o.ReplaceKey {
				rep.KeyReplaceRefused = true
				rep.Failed = append(rep.Failed, "fleet_cred_key")
				fmt.Fprintf(out, "fleet_cred_key: the target seals no source yet but holds a data key of its own (KMS key %s); it would be %s.\n"+
					"  After that the core opens the moved sources only if it runs on the SAME vault key as the source — the same KMS key and its\n"+
					"  decrypt permission, or the same CCQUOTA_FLEET_CRED_KEY. Configure the core so, then add --replace-core-key (and restart the core).\n",
					dst.kms, what)
				if !o.DryRun {
					return rep, nil
				}
			}
		}
	}
	for i := range credSpecs {
		sp := &credSpecs[i]
		replace := sp.table == "fleet_cred_key" && targetCreds == 0 && (o.ReplaceKey || o.DryRun)
		t0 := time.Now()
		pl, err := planMoveTable(ctx, from, to, sp, &o, replace)
		if err != nil {
			return rep, fmt.Errorf("move %s: %w", sp.table, err)
		}
		if sp.table == "fleet_cred_key" && pl.t.Conflicts > 0 {
			// two data keys: a source copied under the other one would not
			// open — nothing sealed is written at all
			rep.KeyConflict = true
			rep.Failed = append(rep.Failed, sp.table)
			rep.Tables = append(rep.Tables, pl.t)
			printMoveTable(out, pl.t, true, replace, time.Since(t0))
			fmt.Fprintln(out, "fleet_cred_key: the two databases hold different data keys and the target's seals sources — "+
				"nothing was moved; the core must run on the hub's vault key (CRED-GATEWAY.md §7 P2a)")
			if !o.DryRun {
				return rep, nil
			}
			continue
		}
		prune := o.Prune && sp.prune
		why := ""
		if prune && !o.Force {
			why = pruneRefusal(pl.t, srcCreds == 0)
		}
		pl.t.PruneRefused = why != ""
		t := pl.t
		if o.beforeWrite != nil {
			o.beforeWrite(sp.table)
		}
		if !o.DryRun && !t.PruneRefused && pl.writes() > 0 {
			changed, err := pl.applyCredMove(ctx, to, prune || replace, o.Batch)
			if err != nil {
				return rep, fmt.Errorf("move %s: %w", sp.table, err)
			}
			t.Changed = changed
			if replace && sp.table == "fleet_cred_key" && (t.Update > 0 || t.Delete > 0) {
				rep.KeyReplaced = true
			}
		}
		if o.beforeCheck != nil {
			o.beforeCheck(sp.table)
		}
		if !o.DryRun && !t.PruneRefused {
			chk, err := planMoveTable(ctx, from, to, sp, &o, replace)
			if err != nil {
				return rep, fmt.Errorf("check %s: %w", sp.table, err)
			}
			t.Checked = true
			t.After = chk.t.Target
			t.Residual = chk.t.Insert + chk.t.Update
			if prune || replace {
				t.Residual += chk.t.Delete
			}
			t.Sampled, t.SampleBad, err = sampleMoveTable(ctx, from, to, sp, chk, o.Sample, replace)
			if err != nil {
				return rep, fmt.Errorf("check %s: %w", sp.table, err)
			}
		}
		bad := t.Conflicts > 0 || t.Changed > 0 || t.PruneRefused
		if !o.SourceLive {
			bad = bad || t.Residual > 0 || t.SampleBad > 0
		}
		if bad {
			rep.Failed = append(rep.Failed, sp.table)
		}
		rep.Tables = append(rep.Tables, t)
		printMoveTable(out, t, o.DryRun, prune || replace, time.Since(t0))
		if t.PruneRefused {
			fmt.Fprintf(out, "  prune refused: %s — nothing of %s written (--force to delete them)\n", why, t.Table)
		}
		if o.SourceLive && t.Checked && (t.Residual > 0 || t.SampleBad > 0) {
			fmt.Fprintf(out, "  (source live: %d row(s) moved on since the read — the pass with the hub stopped checks them)\n",
				max(t.Residual, int64(t.SampleBad)))
		}
	}
	if rep.KeyReplaced {
		fmt.Fprintln(out, "fleet_cred_key: the target's own data key sealed nothing and was replaced (--replace-core-key) — restart the core; "+
			"it opens the moved sources only on the source's vault key (the same KMS key and decrypt permission, or the same CCQUOTA_FLEET_CRED_KEY)")
	}
	return rep, nil
}

func printMoveTable(w io.Writer, t CredMoveTable, dry, prune bool, took time.Duration) {
	del := "only-target"
	if prune {
		del = "delete"
	}
	n := t.OnlyTarget
	if prune {
		n = t.Delete
	}
	fmt.Fprintf(w, "%-32s source %d · target %d · insert %d · update %d · %s %d · kept-newer %d · conflict %d (%s)\n",
		t.Table, t.Source, t.Target, t.Insert, t.Update, del, n, t.KeptNewer, t.Conflicts, took.Round(time.Millisecond))
	if t.Changed > 0 {
		fmt.Fprintf(w, "  changed meanwhile %d — written by the target since the read, left as it is (run again)\n", t.Changed)
	}
	for _, k := range t.ConflictKeys {
		fmt.Fprintf(w, "  conflict %s\n", k)
	}
	if t.Note != "" {
		fmt.Fprintf(w, "  (%s)\n", t.Note)
	}
	if dry || !t.Checked {
		return
	}
	verdict := "ok"
	if t.Residual > 0 || t.SampleBad > 0 {
		verdict = "DIFFER"
	}
	fmt.Fprintf(w, "  check: target rows %d · still to move %d · sample %d/%d — %s\n",
		t.After, t.Residual, t.Sampled-t.SampleBad, t.Sampled, verdict)
}

// credPlan is one table's planned writes.
type credPlan struct {
	sp      *credSpec
	cols    *credCols
	where   string
	args    []any
	inserts [][]any
	updates [][]any // the whole row; the key is in it
	olds    [][]any // updates[i]'s row on the target as read (the compare)
	deletes [][]any // the target's rows as read
	idCol   int     // moveByContent: the id column dropped on insert (-1 = none)
	srcKeys [][]any // keyed tables: a reservoir of source rows, for the sample
	t       CredMoveTable
}

func (p *credPlan) writes() int { return len(p.inserts) + len(p.updates) + len(p.deletes) }

func credMoveColumns(ctx context.Context, from, to *Store, table string) (*credCols, error) {
	sc, err := from.d.columns(from.read, table)
	if err != nil {
		return nil, err
	}
	if len(sc) == 0 {
		return nil, fmt.Errorf("the source has no table %s (is it a hub's or core's database, at this version?)", table)
	}
	dc, err := to.d.columns(to.write, table)
	if err != nil {
		return nil, err
	}
	have := map[string]bool{}
	for _, c := range dc {
		have[c.name] = true
	}
	names := make([]string, 0, len(sc))
	var lack []string
	for _, c := range sc {
		if !have[c.name] {
			lack = append(lack, c.name)
		}
		names = append(names, c.name)
	}
	if len(lack) > 0 {
		return nil, fmt.Errorf("the target lacks column(s) %s — run the same ccquota version on both", strings.Join(lack, ", "))
	}
	return newCredCols(names), nil
}

func credSelect(p *credPlan) string {
	q := "SELECT " + strings.Join(quoteAll(p.cols.names), ", ") + " FROM " + quoteIdent(p.sp.table)
	if p.where != "" {
		q += " WHERE " + p.where
	}
	return q
}

func quoteAll(names []string) []string {
	out := make([]string, len(names))
	for i, n := range names {
		out[i] = quoteIdent(n)
	}
	return out
}

// eachRow runs fn on every row q returns.
func eachRow(ctx context.Context, db *sql.DB, q string, args []any, ncol int, fn func([]any) error) error {
	rows, err := db.QueryContext(ctx, q, args...)
	if err != nil {
		return err
	}
	defer rows.Close()
	for rows.Next() {
		vals := make([]any, ncol)
		ptrs := make([]any, ncol)
		for i := range vals {
			ptrs[i] = &vals[i]
		}
		if err := rows.Scan(ptrs...); err != nil {
			return err
		}
		if err := fn(vals); err != nil {
			return err
		}
	}
	return rows.Err()
}

const moveConflictsListed = 10

func planMoveTable(ctx context.Context, from, to *Store, sp *credSpec, o *CredMoveOptions, replace bool) (*credPlan, error) {
	cols, err := credMoveColumns(ctx, from, to, sp.table)
	if err != nil {
		return nil, err
	}
	p := &credPlan{sp: sp, cols: cols, idCol: -1, t: CredMoveTable{Table: sp.table, Note: sp.note}}
	if sp.where != nil {
		if p.where, p.args, err = sp.where(ctx, from, o); err != nil {
			return nil, err
		}
	}
	q := credSelect(p)
	n := len(cols.names)
	read := func(db *sql.DB, fn func([]any) error) error {
		return eachRow(ctx, db, q, p.args, n, func(r []any) error {
			if sp.canon != nil {
				sp.canon(cols, r)
			}
			return fn(r)
		})
	}
	conflict := func(row []any) {
		p.t.Conflicts++
		if len(p.t.ConflictKeys) < moveConflictsListed {
			p.t.ConflictKeys = append(p.t.ConflictKeys, moveKeyText(cols, sp.key, row))
		}
	}
	keep := func(row []any) { // a reservoir sample of the source's keyed rows
		if len(p.srcKeys) < o.Sample {
			p.srcKeys = append(p.srcKeys, row)
		} else if j := rand.Int63n(p.t.Source); j < int64(o.Sample) {
			p.srcKeys[j] = row
		}
	}
	switch sp.kind {
	case moveByKey:
		dst := map[string][]any{}
		if err := read(to.write, func(r []any) error {
			dst[moveKey(cols, sp.key, r)] = r
			p.t.Target++
			return nil
		}); err != nil {
			return nil, err
		}
		seen := map[string]bool{}
		if err := read(from.read, func(r []any) error {
			p.t.Source++
			keep(r)
			k := moveKey(cols, sp.key, r)
			seen[k] = true
			d, ok := dst[k]
			if !ok {
				p.inserts = append(p.inserts, r)
				p.t.Insert++
				return nil
			}
			row, act := sp.decide(cols, r, d, replace)
			switch act {
			case actUpdate:
				p.updates = append(p.updates, row)
				p.olds = append(p.olds, d)
				p.t.Update++
			case actKeptNewer:
				p.t.KeptNewer++
			case actConflict:
				conflict(r)
			}
			return nil
		}); err != nil {
			return nil, err
		}
		keys := make([]string, 0)
		for k := range dst {
			if !seen[k] {
				keys = append(keys, k)
			}
		}
		sort.Strings(keys)
		for _, k := range keys {
			p.t.OnlyTarget++
			if sp.prune || replace {
				p.deletes = append(p.deletes, dst[k])
				p.t.Delete++
			}
		}
	case moveByID:
		id := cols.idx["id"]
		dst := map[string][32]byte{}
		if err := read(to.write, func(r []any) error {
			dst[moveNorm(r[id])] = moveHash(r, -1)
			p.t.Target++
			return nil
		}); err != nil {
			return nil, err
		}
		if err := read(from.read, func(r []any) error {
			p.t.Source++
			keep(r)
			k := moveNorm(r[id])
			h, ok := dst[k]
			switch {
			case !ok:
				p.inserts = append(p.inserts, r)
				p.t.Insert++
			case h != moveHash(r, -1):
				conflict(r)
			}
			delete(dst, k)
			return nil
		}); err != nil {
			return nil, err
		}
		p.t.OnlyTarget = int64(len(dst))
	case moveByContent:
		if i, ok := cols.idx["id"]; ok {
			p.idCol = i
		}
		dst := map[[32]byte]int{}
		if err := read(to.write, func(r []any) error {
			dst[moveHash(r, p.idCol)]++
			p.t.Target++
			return nil
		}); err != nil {
			return nil, err
		}
		if err := read(from.read, func(r []any) error {
			p.t.Source++
			h := moveHash(r, p.idCol)
			if dst[h] > 0 {
				dst[h]--
				return nil
			}
			p.inserts = append(p.inserts, r)
			p.t.Insert++
			return nil
		}); err != nil {
			return nil, err
		}
	}
	return p, nil
}

// casCols are the columns an update or delete of sp compares.
func (sp *credSpec) casCols(c *credCols) []string {
	switch {
	case sp.cas != nil:
		return sp.cas
	case sp.newer != nil:
		return sp.newer
	}
	isKey := map[string]bool{}
	for _, k := range sp.key {
		isKey[k] = true
	}
	var out []string
	for _, n := range c.names {
		if !isKey[n] {
			out = append(out, n)
		}
	}
	return out
}

// casWhere is "key = ? AND … AND <col> = ? | <col> IS NULL …" for row old,
// with its arguments: the row as the plan read it.
func (p *credPlan) casWhere(old []any) (string, []any) {
	var where []string
	var args []any
	for _, k := range p.sp.key {
		where = append(where, quoteIdent(k)+" = ?")
		args = append(args, old[p.cols.idx[k]])
	}
	for _, n := range p.sp.casCols(p.cols) {
		i, ok := p.cols.idx[n]
		if !ok {
			continue
		}
		if old[i] == nil {
			where = append(where, quoteIdent(n)+" IS NULL")
			continue
		}
		where = append(where, quoteIdent(n)+" = ?")
		args = append(args, old[i])
	}
	return strings.Join(where, " AND "), args
}

type credOp struct {
	kind     byte // 'i' insert, 'u' update, 'd' delete
	row, old []any
}

// applyCredMove writes the plan, batch writes to a target transaction. Each
// write compares what was read; one that finds the target changed is not
// made and is counted (changed). A move cut short has committed whole
// batches, which the next run does not repeat.
func (p *credPlan) applyCredMove(ctx context.Context, to *Store, prune bool, batch int) (changed int64, err error) {
	var ops []credOp
	for _, r := range p.inserts {
		ops = append(ops, credOp{kind: 'i', row: r})
	}
	for i, r := range p.updates {
		ops = append(ops, credOp{kind: 'u', row: r, old: p.olds[i]})
	}
	if prune {
		for _, r := range p.deletes {
			ops = append(ops, credOp{kind: 'd', old: r})
		}
	}
	names := p.cols.names
	if p.idCol >= 0 {
		names = append(append([]string(nil), names[:p.idCol]...), names[p.idCol+1:]...)
	}
	insert := "INSERT INTO " + quoteIdent(p.sp.table) + " (" + strings.Join(quoteAll(names), ", ") +
		") VALUES (" + strings.TrimSuffix(strings.Repeat("?, ", len(names)), ", ") + ")"
	if p.sp.kind != moveByContent {
		insert += " ON CONFLICT DO NOTHING"
	}
	isKey := map[string]bool{}
	for _, k := range p.sp.key {
		isKey[k] = true
	}
	var set []string
	var setIdx []int
	for i, n := range p.cols.names {
		if !isKey[n] {
			set = append(set, quoteIdent(n)+" = ?")
			setIdx = append(setIdx, i)
		}
	}
	for start := 0; start < len(ops); start += batch {
		end := min(start+batch, len(ops))
		n, err := p.applyBatch(ctx, to, ops[start:end], insert, set, setIdx)
		if err != nil {
			return changed, err
		}
		changed += n
	}
	return changed, nil
}

func (p *credPlan) applyBatch(ctx context.Context, to *Store, ops []credOp, insert string, set []string, setIdx []int) (int64, error) {
	tx, err := to.write.BeginTx(ctx, nil)
	if err != nil {
		return 0, err
	}
	defer tx.Rollback()
	var changed int64
	inserted := false
	for _, op := range ops {
		var q string
		var args []any
		switch op.kind {
		case 'i':
			q, args = insert, op.row
			if p.idCol >= 0 {
				args = append(append([]any(nil), op.row[:p.idCol]...), op.row[p.idCol+1:]...)
			}
			inserted = true
		case 'u':
			where, wargs := p.casWhere(op.old)
			q = "UPDATE " + quoteIdent(p.sp.table) + " SET " + strings.Join(set, ", ") + " WHERE " + where
			for _, i := range setIdx {
				args = append(args, op.row[i])
			}
			args = append(args, wargs...)
		case 'd':
			where, wargs := p.casWhere(op.old)
			q, args = "DELETE FROM "+quoteIdent(p.sp.table)+" WHERE "+where, wargs
		}
		res, err := tx.ExecContext(ctx, q, args...)
		if err != nil {
			r := op.row
			if r == nil {
				r = op.old
			}
			return 0, fmt.Errorf("%c %s: %w", op.kind, moveKeyText(p.cols, p.sp.key, r), err)
		}
		if n, err := res.RowsAffected(); err == nil && n == 0 {
			changed++
		}
	}
	if p.sp.kind == moveByID && inserted && to.d.pg() {
		// the identity follows the copied ids, so the next row the target
		// writes never takes one the other side already used
		if _, err := tx.ExecContext(ctx, `SELECT setval(pg_get_serial_sequence(?, 'id'), (SELECT COALESCE(MAX(id), 1) FROM `+
			quoteIdent(p.sp.table)+`), true)`, p.sp.table); err != nil {
			return 0, err
		}
	}
	return changed, tx.Commit()
}

// sampleMoveTable re-reads up to n of the source's keyed rows one by one on
// both sides: each must be on the target as it is or newer there. A content
// table has no key to read one by; its full re-read is the check.
func sampleMoveTable(ctx context.Context, from, to *Store, sp *credSpec, chk *credPlan, n int, replace bool) (int, int, error) {
	if sp.kind == moveByContent || len(chk.srcKeys) == 0 {
		return 0, 0, nil
	}
	cols := chk.cols
	where := make([]string, len(sp.key))
	for i, k := range sp.key {
		where[i] = quoteIdent(k) + " = ?"
	}
	q := "SELECT " + strings.Join(quoteAll(cols.names), ", ") + " FROM " + quoteIdent(sp.table) + " WHERE " + strings.Join(where, " AND ")
	sampled, bad := 0, 0
	for _, r := range chk.srcKeys {
		if sampled >= n {
			break
		}
		args := make([]any, len(sp.key))
		for i, k := range sp.key {
			args[i] = r[cols.idx[k]]
		}
		var s, d []any
		if err := eachRow(ctx, from.read, q, args, len(cols.names), func(v []any) error { s = v; return nil }); err != nil {
			return 0, 0, err
		}
		if s != nil && sp.canon != nil {
			sp.canon(cols, s)
		}
		if s == nil {
			continue // gone from the source since: nothing to hold the target to
		}
		if err := eachRow(ctx, to.write, q, args, len(cols.names), func(v []any) error { d = v; return nil }); err != nil {
			return 0, 0, err
		}
		if d != nil && sp.canon != nil {
			sp.canon(cols, d)
		}
		sampled++
		if d == nil {
			bad++
			continue
		}
		switch sp.kind {
		case moveByID:
			if !rowsSame(s, d) {
				bad++
			}
		default:
			if _, act := sp.decide(cols, s, d, replace); act != actSame && act != actKeptNewer {
				bad++
			}
		}
	}
	return sampled, bad, nil
}
