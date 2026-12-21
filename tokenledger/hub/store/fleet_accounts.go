package store

import (
	"database/sql"
	"errors"
	"fmt"
	"strconv"
	"strings"
	"time"
)

// Principals and their per-machine OS logins (claude-fleet#1411).
//
// A principal is one person, keyed by gh:<their GitHub ID> (claude-fleet#1984). Each principal has ONE login name, generated
// here once and used on every machine — so "alice on mac-a" and "alice on mac-b" are
// the same person and a client can ssh to either without a lookup. An account
// row is (principal, machine): the hub's record of whether that login exists
// there yet.
//
// Every lookup by principal id here folds case (`COLLATE NOCASE`,
// claude-fleet#1472) while the row keeps the spelling it was first written
// with. A write that
// takes a *Principal uses its ID, the row's spelling, so a caller that
// resolved the person first never needs to fold anything itself.
//
// Like the node roster, these tables exist only when the fleet module is on
// (EnsureNodes creates them), so a hub that never turned it on is untouched.
const fleetAccountsSchema = `
CREATE TABLE IF NOT EXISTS fleet_principals (
  principal_id  TEXT PRIMARY KEY,
  login         TEXT NOT NULL UNIQUE,
  display_name  TEXT NOT NULL DEFAULT '',
  created_at    TEXT NOT NULL,
  last_login_at TEXT
);
CREATE TABLE IF NOT EXISTS fleet_accounts (
  principal_id TEXT NOT NULL REFERENCES fleet_principals(principal_id),
  hostname     TEXT NOT NULL,
  login        TEXT NOT NULL,
  state        TEXT NOT NULL,
  op           TEXT NOT NULL DEFAULT 'create',
  op_id        TEXT NOT NULL DEFAULT '',
  endpoint_id  TEXT NOT NULL DEFAULT '',
  detail       TEXT NOT NULL DEFAULT '',
  requested_at TEXT NOT NULL,
  updated_at   TEXT NOT NULL,
  PRIMARY KEY (principal_id, hostname),
  UNIQUE (hostname, login)
);
CREATE INDEX IF NOT EXISTS fleet_accounts_op ON fleet_accounts(op_id);
CREATE TABLE IF NOT EXISTS fleet_account_checks (
  op_id          TEXT PRIMARY KEY,
  op             TEXT NOT NULL DEFAULT '',
  cred_ok        TEXT NOT NULL DEFAULT '',
  home_ok        TEXT NOT NULL DEFAULT '',
  first_reply_ok TEXT NOT NULL DEFAULT '',
  why            TEXT NOT NULL DEFAULT '',
  checked_at     TEXT NOT NULL
);`

// Account states.
//
// An op is recorded BEFORE it is sent (pending → creating/removing), and a
// result is applied by op_id. A link that drops with an op in flight leaves
// the row unknown — never retried on its own, because "did the login get
// made?" has no safe default: the operator retries it, or the node's late
// result (re-sent on reconnect) settles it.
const (
	AccountPending       = "pending"        // create queued, not sent
	AccountCreating      = "creating"       // create sent, no result yet
	AccountActive        = "active"         // the login exists on the machine
	AccountFailed        = "failed"         // the last op failed; detail says why
	AccountUnknown       = "unknown"        // the link dropped with an op in flight
	AccountRemovePending = "remove_pending" // remove queued, not sent
	AccountRemoving      = "removing"       // remove sent, no result yet
	AccountRemoved       = "removed"        // the login was closed
	// A spare being washed for the next person (claude-fleet#3504 sends
	// it; claude-fleet#3501 counts it apart): held, never ready.
	AccountResetPending = "reset_pending" // reset queued, not sent
	AccountResetting    = "resetting"     // reset sent, no result yet
)

// Principal is one person.
type Principal struct {
	ID          string     `json:"principal_id"`
	Login       string     `json:"login"`
	DisplayName string     `json:"display_name"`
	CreatedAt   time.Time  `json:"created_at"`
	LastLoginAt *time.Time `json:"last_login_at,omitempty"`
}

// FleetAccount is one principal's login on one machine.
type FleetAccount struct {
	PrincipalID string    `json:"principal_id"`
	Hostname    string    `json:"hostname"`
	Login       string    `json:"login"`
	State       string    `json:"state"`
	Op          string    `json:"op"`
	OpID        string    `json:"op_id,omitempty"`
	EndpointID  string    `json:"endpoint_id,omitempty"`
	Detail      string    `json:"detail,omitempty"`
	RequestedAt time.Time `json:"requested_at"`
	UpdatedAt   time.Time `json:"updated_at"`
	// Check is its op's check before it is handed out (claude-fleet#4673):
	// filled only by the operator's spare list, never by a scan.
	Check *AccountCheck `json:"check,omitempty"`
}

// Managed reports whether the hub manages this login (it opened, adopted or
// may close it) — false for a 登录即认人 row (AccountOpLogin, claude-fleet#2212),
// which only records who uses a computer and is never a certificate principal,
// an ssh host, a trusted machine or a relay route.
func (a FleetAccount) Managed() bool { return a.Op != AccountOpLogin }

// ErrAccountState is returned when an account is not in a state the requested
// change can start from.
var ErrAccountState = errors.New("account is not in a state that allows this")

// ErrNoPrincipal is returned for an unknown principal.
var ErrNoPrincipal = errors.New("no such principal")

func (s *Store) ensureFleetAccounts() error {
	if _, err := s.write.Exec(s.d.ddl(fleetAccountsSchema)); err != nil {
		return fmt.Errorf("create fleet account tables: %w", err)
	}
	// A hub that restarted has no open links, so nothing it sent is still
	// in flight: an op it never heard back on is unknown, not "running".
	now := time.Now().UTC().Format(rfc)
	_, err := s.write.Exec(`UPDATE fleet_accounts SET state = ?, updated_at = ?,
		detail = 'hub restarted before the node answered'
		WHERE state IN (?, ?, ?)`, AccountUnknown, now, AccountCreating, AccountRemoving, AccountResetting)
	return err
}

// LoginBase turns a principal into a login stem: lowercase letters and
// digits only, starting with a letter, at most maxLoginLen.
func LoginBase(userid string, maxLen int) string {
	var b strings.Builder
	for _, c := range strings.ToLower(userid) {
		if (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') {
			b.WriteRune(c)
		}
	}
	s := b.String()
	if s == "" || s[0] < 'a' || s[0] > 'z' {
		s = "u" + s
	}
	if len(s) > maxLen {
		s = s[:maxLen]
	}
	if len(s) < 2 {
		s += "0"
	}
	return s
}

// EnsurePrincipal records a person, minting their login the first time.
//
// valid is the login whitelist the nodes enforce; a candidate it refuses (a
// reserved name) is skipped like a taken one. The login never changes after
// the first call: it is what every machine has, or will have, under that name.
func (s *Store) EnsurePrincipal(id, displayName string, maxLen int, valid func(string) bool, at time.Time) (*Principal, error) {
	return s.EnsurePrincipalAs(id, displayName, "", maxLen, valid, at)
}

// EnsurePrincipalAs is EnsurePrincipal with a preferred login for the first
// call (claude-fleet#2069: a GitHub person's username): tried before the
// name minted from id, and skipped — never suffixed — when valid refuses it
// or another principal holds it. An existing principal keeps its login.
func (s *Store) EnsurePrincipalAs(id, displayName, preferred string, maxLen int, valid func(string) bool, at time.Time) (*Principal, error) {
	defer s.identityChanged()
	if id == "" {
		return nil, errors.New("empty principal id")
	}
	if p, err := s.Principal(id); err == nil {
		_, err := s.write.Exec(`UPDATE fleet_principals SET last_login_at = ?,
			display_name = CASE WHEN ? <> '' THEN ? ELSE display_name END
			WHERE principal_id = ?`, at.UTC().Format(rfc), displayName, displayName, p.ID)
		if err != nil {
			return nil, err
		}
		return s.Principal(p.ID)
	} else if !errors.Is(err, ErrNoPrincipal) {
		return nil, err
	}
	if preferred != "" && len(preferred) <= maxLen && valid(preferred) {
		if err := s.insertPrincipal(id, preferred, displayName, at); err == nil {
			return s.Principal(id)
		} else if !isUniqueViolation(err) {
			return nil, err
		}
		if p, err := s.Principal(id); err == nil {
			return p, nil // a concurrent first login won the insert
		}
	}
	base := LoginBase(id, maxLen)
	for i := 0; i < 100; i++ {
		login := base
		if i > 0 {
			suf := strconv.Itoa(i + 1)
			stem := base
			if len(stem)+len(suf) > maxLen {
				stem = stem[:maxLen-len(suf)]
			}
			login = stem + suf
		}
		if !valid(login) {
			continue
		}
		if err := s.insertPrincipal(id, login, displayName, at); err == nil {
			return s.Principal(id)
		} else if !isUniqueViolation(err) {
			return nil, err
		}
		if p, err := s.Principal(id); err == nil {
			return p, nil // a concurrent first login won the insert
		}
	}
	return nil, fmt.Errorf("no free login for principal %q", id)
}

// NamePrincipal records the name a person's sign-in brought (their GitHub
// login) on their row when it differs — what a certificate names its holder
// by (claude-fleet#2577). A row the operator adopted before the first sign-in
// has none; no row is no error (nothing to name yet).
func (s *Store) NamePrincipal(id, displayName string) error {
	defer s.identityChanged()
	if id == "" || displayName == "" {
		return nil
	}
	_, err := s.write.Exec(`UPDATE fleet_principals SET display_name = ?
		WHERE `+s.d.eqNocase("principal_id")+` AND display_name <> ?`, displayName, id, displayName)
	return err
}

// AdoptPrincipal records a person whose login already exists somewhere (a
// colleague onboarded by hand before the hub knew them). It refuses to change
// the login of a principal that already has one.
func (s *Store) AdoptPrincipal(id, login, displayName string, at time.Time) (*Principal, error) {
	defer s.credDocsChanged()
	p, err := s.Principal(id)
	switch {
	case err == nil:
		if p.Login != login {
			return nil, fmt.Errorf("principal %q already has login %q", id, p.Login)
		}
		return p, nil
	case !errors.Is(err, ErrNoPrincipal):
		return nil, err
	}
	if err := s.insertPrincipal(id, login, displayName, at); err != nil {
		if isUniqueViolation(err) {
			return nil, fmt.Errorf("login %q belongs to another principal", login)
		}
		return nil, err
	}
	return s.Principal(id)
}

func (s *Store) insertPrincipal(id, login, displayName string, at time.Time) error {
	if id == PoolPrincipal {
		// The shared-pool credential sentinel (claude-fleet#1463) is not a
		// person and must never become one.
		return fmt.Errorf("principal id %q is reserved for shared-pool credentials", id)
	}
	ts := at.UTC().Format(rfc)
	_, err := s.write.Exec(`INSERT INTO fleet_principals (principal_id, login, display_name, created_at, last_login_at)
		VALUES (?, ?, ?, ?, ?)`, id, login, displayName, ts, ts)
	return err
}

// Principal reads one person. id is matched case-insensitively; the row's
// own spelling comes back in p.ID.
func (s *Store) Principal(id string) (*Principal, error) {
	var p Principal
	var created string
	var last sql.NullString
	err := s.read.QueryRow(`SELECT principal_id, login, display_name, created_at, last_login_at
		FROM fleet_principals WHERE `+s.d.eqNocase("principal_id"), id).Scan(&p.ID, &p.Login, &p.DisplayName, &created, &last)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, ErrNoPrincipal
	}
	if err != nil {
		return nil, err
	}
	p.CreatedAt, _ = time.Parse(rfc, created)
	p.LastLoginAt = parseNullTime(last)
	return &p, nil
}

// Principals lists everyone, by login. A spare login (claude-fleet#2263) is
// nobody yet and is left out.
func (s *Store) Principals() ([]Principal, error) {
	rows, err := s.read.Query(`SELECT principal_id, login, display_name, created_at, last_login_at
		FROM fleet_principals WHERE principal_id NOT LIKE ? ORDER BY login`, spareLikePattern)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []Principal{}
	for rows.Next() {
		var p Principal
		var created string
		var last sql.NullString
		if err := rows.Scan(&p.ID, &p.Login, &p.DisplayName, &created, &last); err != nil {
			return nil, err
		}
		p.CreatedAt, _ = time.Parse(rfc, created)
		p.LastLoginAt = parseNullTime(last)
		out = append(out, p)
	}
	return out, rows.Err()
}

const fleetAccountColumns = `SELECT principal_id, hostname, login, state, op, op_id, endpoint_id, detail, requested_at, updated_at FROM fleet_accounts`

func scanFleetAccounts(rows *sql.Rows) ([]FleetAccount, error) {
	defer rows.Close()
	out := []FleetAccount{}
	for rows.Next() {
		var a FleetAccount
		var req, upd string
		if err := rows.Scan(&a.PrincipalID, &a.Hostname, &a.Login, &a.State, &a.Op, &a.OpID,
			&a.EndpointID, &a.Detail, &req, &upd); err != nil {
			return nil, err
		}
		a.RequestedAt, _ = time.Parse(rfc, req)
		a.UpdatedAt, _ = time.Parse(rfc, upd)
		out = append(out, a)
	}
	return out, rows.Err()
}

// FleetAccounts lists accounts; principalID "" means everyone's, any other
// spelling of a person's id theirs.
func (s *Store) FleetAccounts(principalID string) ([]FleetAccount, error) {
	q, args := fleetAccountColumns+` ORDER BY principal_id, hostname`, []any{}
	if principalID != "" {
		q, args = fleetAccountColumns+` WHERE `+s.d.eqNocase("principal_id")+` ORDER BY hostname`, []any{principalID}
	}
	rows, err := s.read.Query(q, args...)
	if err != nil {
		return nil, err
	}
	return scanFleetAccounts(rows)
}

// FleetAccountsInState lists every account in one of states, oldest first.
func (s *Store) FleetAccountsInState(states ...string) ([]FleetAccount, error) {
	if len(states) == 0 {
		return []FleetAccount{}, nil
	}
	args := make([]any, len(states))
	for i, st := range states {
		args[i] = st
	}
	rows, err := s.read.Query(fleetAccountColumns+` WHERE state IN (?`+strings.Repeat(",?", len(states)-1)+
		`) ORDER BY requested_at, principal_id, hostname`, args...)
	if err != nil {
		return nil, err
	}
	return scanFleetAccounts(rows)
}

// ActiveAccountsOn is every login the hub manages on hostname that is up
// (claude-fleet#4290): state active, not a 登录即认人 row, newest first — a
// person's pod has one, its owner's.
func (s *Store) ActiveAccountsOn(hostname string) ([]FleetAccount, error) {
	rows, err := s.read.Query(fleetAccountColumns+` WHERE `+s.d.eqNocase("hostname")+` AND state = ? AND op <> ?
		ORDER BY updated_at DESC`, hostname, AccountActive, AccountOpLogin)
	if err != nil {
		return nil, err
	}
	return scanFleetAccounts(rows)
}

// RecentCreates is up to n of the latest logins the hub opened on hostname
// that went active (claude-fleet#2696): op create, newest first — how long
// opening one takes there is each row's UpdatedAt - RequestedAt.
func (s *Store) RecentCreates(hostname string, n int) ([]FleetAccount, error) {
	rows, err := s.read.Query(fleetAccountColumns+` WHERE hostname = ? AND state = ? AND op = 'create'
		ORDER BY updated_at DESC LIMIT ?`, hostname, AccountActive, n)
	if err != nil {
		return nil, err
	}
	return scanFleetAccounts(rows)
}

// HostOpenRecord is what the hub knows of opening logins on hostname
// (claude-fleet#3294): opened — a login it opened there ever went up (one is
// active, or one was closed after it came up); lastFailed — the newest create
// it sent there ended failed or unknown. A machine that never opened one, or
// whose last try rolled back, is not where a newcomer's first minute goes
// while another machine has proven it can.
func (s *Store) HostOpenRecord(hostname string) (opened, lastFailed bool, err error) {
	var n int
	if err := s.read.QueryRow(`SELECT COUNT(*) FROM fleet_accounts WHERE hostname = ?
		AND (state = ? OR (op = 'remove' AND state = ?))`, hostname, AccountActive, AccountRemoved).Scan(&n); err != nil {
		return false, false, err
	}
	var state string
	switch err := s.read.QueryRow(`SELECT state FROM fleet_accounts WHERE hostname = ? AND op = 'create'
		AND state IN (?, ?, ?) ORDER BY updated_at DESC LIMIT 1`,
		hostname, AccountActive, AccountFailed, AccountUnknown).Scan(&state); {
	case errors.Is(err, sql.ErrNoRows):
	case err != nil:
		return false, false, err
	}
	return n > 0, state == AccountFailed || state == AccountUnknown, nil
}

// RequestAccount queues the creation of p's login on hostname. A row that
// already exists is left alone unless retry is set and it ended badly
// (failed / unknown / removed) — so a second assignment never re-runs a
// creation that worked, and a create that may have half-run is re-run only
// on an explicit retry. created reports whether anything was queued.
func (s *Store) RequestAccount(p *Principal, hostname string, retry bool, at time.Time) (created bool, err error) {
	defer s.identityChanged()
	ts := at.UTC().Format(rfc)
	res, err := s.write.Exec(`INSERT INTO fleet_accounts (principal_id, hostname, login, state, op, requested_at, updated_at)
		VALUES (?, ?, ?, ?, 'create', ?, ?) ON CONFLICT(principal_id, hostname) DO NOTHING`,
		p.ID, hostname, p.Login, AccountPending, ts, ts)
	if err != nil {
		if isUniqueViolation(err) {
			return false, fmt.Errorf("login %q is already assigned to someone else on %s", p.Login, hostname)
		}
		return false, err
	}
	if n, _ := res.RowsAffected(); n == 1 {
		return true, nil
	}
	if !retry {
		return false, nil
	}
	res, err = s.write.Exec(`UPDATE fleet_accounts SET state = ?, op = 'create', op_id = '', endpoint_id = '',
		detail = '', requested_at = ?, updated_at = ?
		WHERE principal_id = ? AND hostname = ? AND state IN (?, ?, ?)`,
		AccountPending, ts, ts, p.ID, hostname, AccountFailed, AccountUnknown, AccountRemoved)
	if err != nil {
		return false, err
	}
	if n, _ := res.RowsAffected(); n == 0 {
		return false, ErrAccountState
	}
	return true, nil
}

// AdoptAccount records a login that already exists on hostname as active,
// without running anything there.
func (s *Store) AdoptAccount(p *Principal, hostname string, at time.Time) error {
	defer s.identityChanged()
	ts := at.UTC().Format(rfc)
	_, err := s.write.Exec(`INSERT INTO fleet_accounts (principal_id, hostname, login, state, op, detail, requested_at, updated_at)
		VALUES (?, ?, ?, ?, 'adopt', 'adopted: existed before the hub', ?, ?)
		ON CONFLICT(principal_id, hostname) DO UPDATE SET login = excluded.login, state = excluded.state, op = excluded.op,
		  detail = excluded.detail, op_id = '', updated_at = excluded.updated_at`,
		p.ID, hostname, p.Login, AccountActive, ts, ts)
	if isUniqueViolation(err) {
		return fmt.Errorf("login %q is already assigned to someone else on %s", p.Login, hostname)
	}
	return err
}

// RequestRelogin moves p's row on hostname to a NEW login and queues its
// creation there (claude-fleet#2210): the person keeps their record, the
// machine gets a fresh standard login, and the old one is left exactly as it
// is on the machine — nothing is removed. Only a settled row moves (active,
// failed, removed, unknown); an op in flight refuses with ErrAccountState, and
// so does a person with no row there (assign them instead). Undo is `adopt`
// of the old login, which writes the row back without running anything.
func (s *Store) RequestRelogin(principalID, hostname, login string, at time.Time) (from string, err error) {
	defer s.identityChanged()
	ts := at.UTC().Format(rfc)
	tx, err := s.write.Begin()
	if err != nil {
		return "", err
	}
	defer tx.Rollback()
	var st string
	err = tx.QueryRow(`SELECT login, state FROM fleet_accounts WHERE `+s.d.eqNocase("principal_id")+` AND hostname = ?`,
		principalID, hostname).Scan(&from, &st)
	if errors.Is(err, sql.ErrNoRows) {
		return "", fmt.Errorf("%w: no account on %s", ErrAccountState, hostname)
	}
	if err != nil {
		return "", err
	}
	switch st {
	case AccountActive, AccountFailed, AccountRemoved, AccountUnknown:
	default:
		return from, fmt.Errorf("%w: login on %s is %s", ErrAccountState, hostname, st)
	}
	if from == login {
		return from, fmt.Errorf("%w: the login on %s is already %s", ErrAccountState, hostname, login)
	}
	_, err = tx.Exec(`UPDATE fleet_accounts SET login = ?, state = ?, op = 'create', op_id = '', endpoint_id = '',
		detail = ?, requested_at = ?, updated_at = ?
		WHERE `+s.d.eqNocase("principal_id")+` AND hostname = ?`,
		login, AccountPending, "relogin: was "+from, ts, ts, principalID, hostname)
	if isUniqueViolation(err) {
		return from, fmt.Errorf("login %q is already assigned to someone else on %s", login, hostname)
	}
	if err != nil {
		return from, err
	}
	return from, tx.Commit()
}

// ErrRenameTaken: the login a rename would give the person record is another
// person's (fleet_principals.login is UNIQUE).
var ErrRenameTaken = errors.New("login is another person's")

// AlignPrincipalLogin is the supported rename (claude-fleet#2456): it sets the
// person record's login (fleet_principals.login) to the login of their ACTIVE
// account on hostname — the way back to one name after a relogin (#2210) left
// the record on the old one — without a forget + adopt, so no account row,
// certificate, device or lease is touched. The account rows stay the source a
// certificate is minted from (managedLoginsOf); this only stops the record
// disagreeing with them. from == to is a no-op (no error). ErrAccountState: no
// active account on hostname; ErrRenameTaken: another person holds that login.
func (s *Store) AlignPrincipalLogin(principalID, hostname string) (from, to string, err error) {
	defer s.identityChanged()
	tx, err := s.write.Begin()
	if err != nil {
		return "", "", err
	}
	defer tx.Rollback()
	var pid string
	err = tx.QueryRow(`SELECT principal_id, login FROM fleet_principals WHERE `+s.d.eqNocase("principal_id"), principalID).Scan(&pid, &from)
	if errors.Is(err, sql.ErrNoRows) {
		return "", "", ErrNoPrincipal
	}
	if err != nil {
		return "", "", err
	}
	err = tx.QueryRow(`SELECT login FROM fleet_accounts WHERE principal_id = ? AND hostname = ? AND state = ?`,
		pid, hostname, AccountActive).Scan(&to)
	if errors.Is(err, sql.ErrNoRows) {
		return from, "", fmt.Errorf("%w: %s has no active account on %s", ErrAccountState, principalID, hostname)
	}
	if err != nil {
		return from, "", err
	}
	if from == to {
		return from, to, nil
	}
	var other string
	err = tx.QueryRow(`SELECT principal_id FROM fleet_principals WHERE login = ? AND principal_id <> ?`, to, pid).Scan(&other)
	if err == nil {
		return from, to, fmt.Errorf("%w: %q is %s's", ErrRenameTaken, to, other)
	}
	if !errors.Is(err, sql.ErrNoRows) {
		return from, to, err
	}
	if _, err := tx.Exec(`UPDATE fleet_principals SET login = ? WHERE principal_id = ?`, to, pid); err != nil {
		if isUniqueViolation(err) {
			return from, to, fmt.Errorf("%w: %q", ErrRenameTaken, to)
		}
		return from, to, err
	}
	return from, to, tx.Commit()
}

// AdoptReloginAccount settles a relogin'd row (claude-fleet#2210) as active
// without running anything: the row on hostname must already carry login (the
// relogin's new name, not the person's own) and be unsent, settled or failed.
// An admin may have created it locally before dispatch. The pending transition
// is atomic against MarkAccountSent; in-flight operations stay refused. Any other
// row refuses with ErrAccountState: adopt never invents a second login.
func (s *Store) AdoptReloginAccount(principalID, hostname, login string, at time.Time) error {
	defer s.identityChanged()
	ts := at.UTC().Format(rfc)
	res, err := s.write.Exec(`UPDATE fleet_accounts SET state = ?, op = 'adopt', detail = ?, op_id = '', endpoint_id = '', updated_at = ?
		WHERE `+s.d.eqNocase("principal_id")+` AND hostname = ? AND login = ? AND state IN (?, ?, ?, ?, ?)`,
		AccountActive, "adopted: relogin "+login+" finished by hand", ts, principalID, hostname, login,
		AccountPending, AccountActive, AccountFailed, AccountRemoved, AccountUnknown)
	if err != nil {
		return err
	}
	if n, _ := res.RowsAffected(); n == 0 {
		return fmt.Errorf("%w: no settled row with login %s on %s", ErrAccountState, login, hostname)
	}
	return nil
}

// AdoptAccountIfOpen is AdoptAccount for the roster-driven path
// (claude-fleet#1458): it records p's login on hostname as active only when
// the hub holds no row there yet, or a row that never reached the machine
// (pending / failed / removed — a queued create that must now NOT run, a
// create the node refused, a login the operator once closed that an agent
// is nevertheless running as). An op in flight (creating / removing /
// remove_pending), an unknown, and an active row are left exactly as they
// are. adopted reports whether a row was written.
func (s *Store) AdoptAccountIfOpen(p *Principal, hostname string, at time.Time) (adopted bool, err error) {
	defer s.identityChanged()
	ts := at.UTC().Format(rfc)
	res, err := s.write.Exec(`INSERT INTO fleet_accounts (principal_id, hostname, login, state, op, detail, requested_at, updated_at)
		VALUES (?, ?, ?, ?, 'adopt', 'adopted: an agent runs as this login', ?, ?)
		ON CONFLICT(principal_id, hostname) DO UPDATE SET state = excluded.state, op = excluded.op,
		  detail = excluded.detail, op_id = '', endpoint_id = '', updated_at = excluded.updated_at
		  WHERE fleet_accounts.state IN (?, ?, ?)`,
		p.ID, hostname, p.Login, AccountActive, ts, ts, AccountPending, AccountFailed, AccountRemoved)
	if isUniqueViolation(err) {
		return false, fmt.Errorf("login %q is already assigned to someone else on %s", p.Login, hostname)
	}
	if err != nil {
		return false, err
	}
	n, _ := res.RowsAffected()
	return n > 0, nil
}

// ForgetPrincipal drops the hub's record of an account that never reached a
// machine — or, with hostname "", of the person and every such row of theirs
// (claude-fleet#1458: a principal filed under the wrong identity, with a
// create still queued for a node that never connected). It runs nothing and
// sends nothing. Any row in another state refuses the whole call with
// ErrAccountState: an active login is removed, not forgotten; an op in
// flight or unknown is settled first.
func (s *Store) ForgetPrincipal(principalID, hostname string) error {
	defer s.identityChanged()
	if principalID == "" {
		return errors.New("empty principal id")
	}
	tx, err := s.write.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	q, args := `SELECT hostname, state FROM fleet_accounts WHERE `+s.d.eqNocase("principal_id"), []any{principalID}
	if hostname != "" {
		q, args = q+` AND hostname = ?`, append(args, hostname)
	}
	rows, err := tx.Query(q, args...)
	if err != nil {
		return err
	}
	found := 0
	for rows.Next() {
		var h, st string
		if err := rows.Scan(&h, &st); err != nil {
			rows.Close()
			return err
		}
		found++
		switch st {
		case AccountPending, AccountFailed, AccountRemoved:
		default:
			rows.Close()
			return fmt.Errorf("%w: login on %s is %s", ErrAccountState, h, st)
		}
	}
	rows.Close()
	if err := rows.Err(); err != nil {
		return err
	}
	if hostname != "" {
		if found == 0 {
			return fmt.Errorf("%w: no account on %s", ErrAccountState, hostname)
		}
		if _, err := tx.Exec(`DELETE FROM fleet_accounts WHERE `+s.d.eqNocase("principal_id")+` AND hostname = ?`, principalID, hostname); err != nil {
			return err
		}
		return tx.Commit()
	}
	if _, err := tx.Exec(`DELETE FROM fleet_accounts WHERE `+s.d.eqNocase("principal_id"), principalID); err != nil {
		return err
	}
	res, err := tx.Exec(`DELETE FROM fleet_principals WHERE `+s.d.eqNocase("principal_id"), principalID)
	if err != nil {
		return err
	}
	if n, _ := res.RowsAffected(); n == 0 {
		return ErrNoPrincipal
	}
	// the person's home base goes with them (claude-fleet#5715)
	if _, err := tx.Exec(`DELETE FROM fleet_home_bases WHERE `+s.d.eqNocase("principal"), principalID); err != nil {
		return err
	}
	// and so do their own sealed secrets (fleet secrets)
	if _, err := tx.Exec(`DELETE FROM hub_person_secrets WHERE `+s.d.eqNocase("principal"), principalID); err != nil {
		return err
	}
	return tx.Commit()
}

// CloseAccountMachineGone settles a remove that can never reach its machine
// (claude-fleet#3957: the source was scaled away before the remove was sent,
// and its node identity went with it): a remove_pending row — or an unknown
// one whose op was a remove — becomes removed with detail(from) saying what
// did NOT happen there. It runs nothing and sends nothing; the caller checks the
// machine has no live admin and audits. from is the state it left.
func (s *Store) CloseAccountMachineGone(principalID, hostname string, detail func(from string) string, at time.Time) (from string, err error) {
	defer s.identityChanged()
	tx, err := s.write.Begin()
	if err != nil {
		return "", err
	}
	defer tx.Rollback()
	var op string
	err = tx.QueryRow(`SELECT state, op FROM fleet_accounts WHERE `+s.d.eqNocase("principal_id")+` AND hostname = ?`,
		principalID, hostname).Scan(&from, &op)
	if errors.Is(err, sql.ErrNoRows) {
		return "", fmt.Errorf("%w: no account on %s", ErrAccountState, hostname)
	}
	if err != nil {
		return "", err
	}
	if from != AccountRemovePending && !(from == AccountUnknown && op == "remove") {
		return from, fmt.Errorf("%w: login on %s is %s (only a remove that never landed: remove_pending, or unknown after a remove)",
			ErrAccountState, hostname, from)
	}
	if _, err := tx.Exec(`UPDATE fleet_accounts SET state = ?, op_id = '', endpoint_id = '', detail = ?, updated_at = ?
		WHERE `+s.d.eqNocase("principal_id")+` AND hostname = ? AND state = ?`,
		AccountRemoved, detail(from), at.UTC().Format(rfc), principalID, hostname, from); err != nil {
		return from, err
	}
	return from, tx.Commit()
}

// RequestAccountRemoval queues closing p's login on hostname.
func (s *Store) RequestAccountRemoval(principalID, hostname string, at time.Time) error {
	defer s.identityChanged()
	ts := at.UTC().Format(rfc)
	res, err := s.write.Exec(`UPDATE fleet_accounts SET state = ?, op = 'remove', op_id = '', endpoint_id = '',
		detail = '', requested_at = ?, updated_at = ?
		WHERE `+s.d.eqNocase("principal_id")+` AND hostname = ? AND state IN (?, ?, ?)`,
		AccountRemovePending, ts, ts, principalID, hostname, AccountActive, AccountFailed, AccountUnknown)
	if err != nil {
		return err
	}
	if n, _ := res.RowsAffected(); n == 0 {
		return ErrAccountState
	}
	return nil
}

// MarkAccountSent records that an op left (or is about to leave) for a node:
// written BEFORE the send, so a hub that dies mid-send restarts into unknown,
// never into a silent pending that would run the op a second time.
func (s *Store) MarkAccountSent(principalID, hostname, fromState, toState, opID, endpointID string, at time.Time) (bool, error) {
	defer s.identityChanged()
	res, err := s.write.Exec(`UPDATE fleet_accounts SET state = ?, op_id = ?, endpoint_id = ?, detail = '', updated_at = ?
		WHERE principal_id = ? AND hostname = ? AND state = ?`,
		toState, opID, endpointID, at.UTC().Format(rfc), principalID, hostname, fromState)
	if err != nil {
		return false, err
	}
	n, _ := res.RowsAffected()
	return n == 1, nil
}

// RevertAccountSent puts an op that provably never left the hub back in the
// queue.
func (s *Store) RevertAccountSent(opID, toState, detail string, at time.Time) error {
	defer s.identityChanged()
	_, err := s.write.Exec(`UPDATE fleet_accounts SET state = ?, op_id = '', endpoint_id = '', detail = ?, updated_at = ?
		WHERE op_id = ?`, toState, detail, at.UTC().Format(rfc), opID)
	return err
}

// AccountByOp reads the account an op_id was sent for.
func (s *Store) AccountByOp(opID string) (*FleetAccount, error) {
	rows, err := s.read.Query(fleetAccountColumns+` WHERE op_id = ? AND op_id <> ''`, opID)
	if err != nil {
		return nil, err
	}
	out, err := scanFleetAccounts(rows)
	if err != nil {
		return nil, err
	}
	if len(out) == 0 {
		return nil, sql.ErrNoRows
	}
	return &out[0], nil
}

// FinishAccountOp applies a node's result to the op it answers. It matches the
// op_id only, and only while the row is still waiting for it (in flight or
// unknown): a duplicate or stale result changes nothing. applied reports
// whether a row moved.
//
// endpointID must be the node the op was sent to: an answer from any other
// connection is not an answer.
func (s *Store) FinishAccountOp(opID, endpointID, state, detail string, at time.Time) (applied bool, err error) {
	defer s.identityChanged()
	if opID == "" {
		return false, nil
	}
	res, err := s.write.Exec(`UPDATE fleet_accounts SET state = ?, detail = ?, updated_at = ?
		WHERE op_id = ? AND endpoint_id = ? AND state IN (?, ?, ?, ?)`,
		state, detail, at.UTC().Format(rfc), opID, endpointID, AccountCreating, AccountRemoving, AccountResetting, AccountUnknown)
	if err != nil {
		return false, err
	}
	n, _ := res.RowsAffected()
	return n > 0, nil
}

// SpareOpInFlight is a spare principal's account row while its create or
// reset is in flight (creating / resetting, sent: an op_id and the node it
// went to), its UpdatedAt the moment it was sent — claude-fleet NKTP: the
// readiness check's subscription allowance lasts exactly that long.
// ErrNoPrincipal when principalID is no spare or no such op is in flight.
func (s *Store) SpareOpInFlight(principalID string) (*FleetAccount, error) {
	if !IsSparePrincipal(principalID) {
		return nil, ErrNoPrincipal
	}
	rows, err := s.read.Query(fleetAccountColumns+` WHERE `+s.d.eqNocase("principal_id")+` AND state IN (?, ?)
		AND op IN ('create', 'reset') AND op_id <> '' AND endpoint_id <> ''`,
		principalID, AccountCreating, AccountResetting)
	if err != nil {
		return nil, err
	}
	out, err := scanFleetAccounts(rows)
	if err != nil {
		return nil, err
	}
	if len(out) == 0 {
		return nil, ErrNoPrincipal
	}
	return &out[0], nil
}

// LoseAccountOps marks every op in flight through endpointID unknown: its link
// is gone and nobody can say whether the op ran.
func (s *Store) LoseAccountOps(endpointID string, at time.Time) error {
	defer s.identityChanged()
	_, err := s.write.Exec(`UPDATE fleet_accounts SET state = ?, detail = 'control channel closed before the node answered',
		updated_at = ? WHERE endpoint_id = ? AND state IN (?, ?, ?)`,
		AccountUnknown, at.UTC().Format(rfc), endpointID, AccountCreating, AccountRemoving, AccountResetting)
	return err
}

// AccountOpLogin marks an account row written by 登录即认人 (claude-fleet#2212):
// the computer the person confirmed `fleet login` on, as the system login they
// ran it under. It records who uses THIS computer — for the hub's per-node
// reads (PrincipalForLogin, PrincipalForEndpointLogin) — and is never a login
// the hub manages: no op is ever sent for it, and it is never a principal on
// a connection certificate (the hub's fleetLoginsOf skips it).
const AccountOpLogin = "login"

// AccountOpAdopt marks a row recorded for a login that already exists on the
// machine — nothing was run there.
const AccountOpAdopt = "adopt"

// RecordLoginAccount writes p's system login osUser on hostname as active,
// bound to the node endpointID its login registered. It never takes a row
// another person holds (that is an error), never overwrites p's own row there
// unless that row is itself a login row or never reached the machine, and
// reports whether it wrote.
func (s *Store) RecordLoginAccount(p *Principal, hostname, osUser, endpointID, detail string, at time.Time) (bool, error) {
	defer s.identityChanged()
	ts := at.UTC().Format(rfc)
	res, err := s.write.Exec(`INSERT INTO fleet_accounts (principal_id, hostname, login, state, op, endpoint_id, detail, requested_at, updated_at)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
		ON CONFLICT(principal_id, hostname) DO UPDATE SET login = excluded.login, state = excluded.state, op = excluded.op,
		  op_id = '', endpoint_id = excluded.endpoint_id, detail = excluded.detail, updated_at = excluded.updated_at
		  WHERE fleet_accounts.op = ? OR fleet_accounts.state IN (?, ?, ?)`,
		p.ID, hostname, osUser, AccountActive, AccountOpLogin, endpointID, detail, ts, ts,
		AccountOpLogin, AccountPending, AccountFailed, AccountRemoved)
	if isUniqueViolation(err) {
		return false, fmt.Errorf("login %q on %s already belongs to someone else", osUser, hostname)
	}
	if err != nil {
		return false, err
	}
	n, _ := res.RowsAffected()
	return n > 0, nil
}

// PrincipalForEndpointLogin is the person a login row binds to one node's
// system login (claude-fleet#2212): the node's own answer when the machine name
// it reports now is not the one it was registered under (a hostname is the
// agent's word, `m.local` vs `m`). ErrNoPrincipal when there is none.
func (s *Store) PrincipalForEndpointLogin(endpointID, login string) (string, error) {
	if endpointID == "" {
		return "", ErrNoPrincipal
	}
	var id string
	err := s.write.QueryRow(`SELECT principal_id FROM fleet_accounts WHERE endpoint_id = ? AND login = ? AND op = ? AND state = ?`,
		endpointID, login, AccountOpLogin, AccountActive).Scan(&id)
	if errors.Is(err, sql.ErrNoRows) {
		return "", ErrNoPrincipal
	}
	return id, err
}

// AccountOpInFlight is hostname's account row for login while a create or a
// reset is in flight for it (creating / resetting, sent: an op_id and the node
// it went to), its UpdatedAt the moment it was sent (MarkAccountSent) —
// claude-fleet D0JC: the login's readiness check leases inside that op.
// ErrNoPrincipal when no such op is in flight.
func (s *Store) AccountOpInFlight(hostname, login string) (*FleetAccount, error) {
	rows, err := s.read.Query(fleetAccountColumns+` WHERE hostname = ? AND login = ? AND state IN (?, ?)
		AND op IN ('create', 'reset') AND op_id <> '' AND endpoint_id <> ''`,
		hostname, login, AccountCreating, AccountResetting)
	if err != nil {
		return nil, err
	}
	out, err := scanFleetAccounts(rows)
	if err != nil {
		return nil, err
	}
	if len(out) == 0 {
		return nil, ErrNoPrincipal
	}
	return &out[0], nil
}
