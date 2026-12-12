package store

import (
	"database/sql"
	"errors"
	"fmt"
	"strconv"
	"strings"
	"time"
)

// Join codes (claude-fleet#1418): the one-time credential a brand-new machine
// trades for its own enrollment token, so adding a machine is one command on
// that machine instead of `ccquota enroll` on the hub plus a copied token.
//
// Only the code's hash is kept, like an enrollment token's. A code redeems
// once, before it expires; redeeming it and enrolling the endpoint happen in
// one transaction, so a code can never mint two tokens and a failed enroll
// never burns a code.
//
// Created only with the fleet module on (EnsureNodes), like every fleet table.
const fleetJoinSchema = `
CREATE TABLE IF NOT EXISTS fleet_join_codes (
  code_hash    TEXT PRIMARY KEY,
  label        TEXT NOT NULL DEFAULT '',
  created_at   TEXT NOT NULL,
  expires_at   TEXT NOT NULL,
  used_at      TEXT,
  endpoint_id  TEXT,
  joined_host  TEXT NOT NULL DEFAULT '',
  joined_user  TEXT NOT NULL DEFAULT ''
);
CREATE INDEX IF NOT EXISTS fleet_join_codes_created ON fleet_join_codes(created_at);`

// JoinCode is one code as the operator sees it — never the code itself.
type JoinCode struct {
	Label string `json:"label"`
	// Kind is the node kind the code enrolls (claude-fleet#1428): fixed
	// since the SPOT nodes went (claude-fleet#4797).
	Kind       string     `json:"kind"`
	CreatedAt  time.Time  `json:"created_at"`
	ExpiresAt  time.Time  `json:"expires_at"`
	UsedAt     *time.Time `json:"used_at"`
	EndpointID string     `json:"endpoint_id,omitempty"`
	JoinedHost string     `json:"joined_host,omitempty"`
	JoinedUser string     `json:"joined_user,omitempty"`
	// Trust / Role are what the code hands the endpoint it enrolls
	// (claude-fleet#2214): trusted, and managed for a 托管 machine.
	Trust string `json:"trust,omitempty"`
	Role  string `json:"role,omitempty"`
}

// ErrJoinCode is a code that is unknown, already used or expired. One error
// for all three on purpose: the joining side cannot learn which.
var ErrJoinCode = errors.New("join code is unknown, used or expired")

// ErrJoinLogin is a code minted for one opened login (`<machine>-<login>`,
// loginJoinCode) redeemed as another OS login (task MPCX): the code names
// the login it enrolls, like it names the machine. Nothing is spent.
var ErrJoinLogin = errors.New("this join code is for another login")

func (s *Store) ensureFleetJoin() error {
	if _, err := s.write.Exec(s.d.ddl(fleetJoinSchema)); err != nil {
		return fmt.Errorf("create fleet_join_codes table: %w", err)
	}
	return nil
}

// CreateJoinCode stores a new code by its hash, for a fixed machine.
func (s *Store) CreateJoinCode(codeHash, label string, now time.Time, ttl time.Duration) error {
	return s.CreateJoinCodeKind(codeHash, label, NodeKindFixed, now, ttl)
}

// ExpireJoinCodes ends every unredeemed join code minted under label for
// machine (claude-fleet#3504: the codes a login's creates and resets carried,
// `<machine>-<login>`): its expiry becomes now, so it can no longer be
// redeemed and its row stays for the audit. It reports how many it ended.
func (s *Store) ExpireJoinCodes(label, machine string, now time.Time) (int, error) {
	res, err := s.write.Exec(`UPDATE fleet_join_codes SET expires_at = ?
		WHERE label = ? AND machine = ? AND used_at IS NULL AND expires_at > ?`,
		fmtTime(now), label, machine, fmtTime(now))
	if err != nil {
		return 0, err
	}
	n, _ := res.RowsAffected()
	return int(n), nil
}

// RenewPodJoinCodes keeps a cluster pod's own join code redeemable while the
// pod has not used it (claude-fleet#5808): every unspent code under label for
// pod whose expiry is less than half of ttl away — an expired one included —
// gets now+ttl, but only while fleet_cluster_pods says that pod still stands
// (provisioning or live), checked in the same statement, so a pod failed or on
// its way down (whose codes ExpireJoinCodes ended) never has one revived. A pod
// that waited Pending past its code's hour used to crash-loop on «入口不认这个
// 加入码» forever. It reports how many it renewed.
func (s *Store) RenewPodJoinCodes(label, pod string, now time.Time, ttl time.Duration) (int, error) {
	res, err := s.write.Exec(`UPDATE fleet_join_codes SET expires_at = ?
		WHERE label = ? AND machine = ? AND used_at IS NULL AND expires_at < ?
		AND EXISTS (SELECT 1 FROM fleet_cluster_pods WHERE pod = ? AND state IN (?, ?))`,
		fmtTime(now.Add(ttl)), label, pod, fmtTime(now.Add(ttl/2)), strings.ToLower(pod), PodProvisioning, PodLive)
	if err != nil {
		return 0, err
	}
	n, _ := res.RowsAffected()
	return int(n), nil
}

// LiveJoinCodes counts the join codes under label for machine that are still
// redeemable and were minted before cutoff — what ExpireJoinCodes should have
// ended (claude-fleet#3504's own check).
func (s *Store) LiveJoinCodes(label, machine string, cutoff, now time.Time) (int, error) {
	rows, err := s.read.Query(`SELECT created_at, expires_at FROM fleet_join_codes
		WHERE label = ? AND machine = ? AND used_at IS NULL`, label, machine)
	if err != nil {
		return 0, err
	}
	defer rows.Close()
	n := 0
	for rows.Next() {
		var c, e string
		if err := rows.Scan(&c, &e); err != nil {
			return 0, err
		}
		created, err1 := time.Parse(rfc, c)
		expires, err2 := time.Parse(rfc, e)
		if err1 != nil || err2 != nil || (created.Before(cutoff) && expires.After(now)) {
			n++ // a row it cannot read is counted, never called gone
		}
	}
	return n, rows.Err()
}

// RedeemJoinCode spends a code and enrolls an agent endpoint under it, in one
// transaction. label names the endpoint when the code carries none.
func (s *Store) RedeemJoinCode(codeHash string, now time.Time, endpointID, label, tokenHash, host, osUser string) error {
	defer s.identityChanged()
	tx, err := s.write.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	var codeLabel, kind, trust, role, machine, deviceFP string
	err = tx.QueryRow(`SELECT label, kind, trust, role, machine, device_fp FROM fleet_join_codes
		WHERE code_hash = ? AND used_at IS NULL AND expires_at > ?`, codeHash, fmtTime(now)).Scan(&codeLabel, &kind, &trust, &role, &machine, &deviceFP)
	if errors.Is(err, sql.ErrNoRows) {
		return ErrJoinCode
	}
	if err != nil {
		return err
	}
	if want, ok := openedLoginOf(codeLabel, machine, trust, role); ok && osUser != want {
		return ErrJoinLogin
	}
	if codeLabel != "" {
		label = codeLabel
	}
	res, err := tx.Exec(`UPDATE fleet_join_codes SET used_at = ?, endpoint_id = ?, joined_host = ?, joined_user = ?
		WHERE code_hash = ? AND used_at IS NULL`, fmtTime(now), endpointID, host, osUser, codeHash)
	if err != nil {
		return err
	}
	if n, _ := res.RowsAffected(); n != 1 {
		return ErrJoinCode
	}
	// hostname / os_user are what the joining side reported. The agent's own
	// usage reports overwrite them; recording them now is what lets the admin
	// gate (os_user on the hub's list, claude-fleet#1411) recognise the
	// agent's FIRST connection — before it, os_user is empty and the hello
	// would be refused the admin role until some later reconnect. Same trust
	// as that later report: both are the agent's own word.
	if kind == "" {
		kind = NodeKindFixed
	}
	// node_kind comes from the CODE, never from the joining side
	// (claude-fleet#1428): the hub minted it knowing what it was for.
	// Trust and role come from the CODE too (claude-fleet#2214): the
	// operator's word at minting (the hub puts a trusted code's word on the
	// machine — claude-fleet#3300). enrolled_host pins the machine it joined
	// as: the code's, when the hub minted it for one (a login it opened
	// there), else the name it reported; a join that named no machine gets
	// "?", so no later report can claim a trusted machine's name for it.
	source := ""
	if trust != "" {
		source = TrustSourceJoinCode
	}
	enrolled := host
	if machine != "" {
		enrolled = machine
	}
	if enrolled == "" {
		enrolled = "?"
	}
	// A device's code enrolls under a machine name no live endpoint holds
	// (task MPCX): checked and inserted in this one transaction — SQLite's
	// writer is one connection and claimWrites takes its lock up front;
	// Postgres serializes on a transaction lock for the name — so two
	// enrollments can never both take one name.
	if deviceFP != "" && enrolled != "?" {
		if err := s.d.claimWrites(tx, "endpoints"); err != nil {
			return err
		}
		name := lowerFirstLabel(enrolled)
		if err := s.d.lockKey(tx, "endpoints", "enrolled_host:"+name); err != nil {
			return err
		}
		var n int
		if err := tx.QueryRow(`SELECT COUNT(*) FROM endpoints WHERE retired_at IS NULL
			AND (LOWER(enrolled_host) = ? OR LOWER(enrolled_host) LIKE ? ESCAPE '\')`, name, likeDotted(name)).Scan(&n); err != nil {
			return err
		}
		if n > 0 {
			return ErrHostTaken
		}
	}
	// enrolled_user is the login it joined as (task MPCX), written once
	// here: the hub's authorization reads it, never a later report.
	if _, err := tx.Exec(`INSERT INTO endpoints (endpoint_id, account_uuid, label, token_hash, enrolled_at, kind, hostname, os_user, node_kind,
		  enrolled_host, enrolled_user, trust, trust_source, role)
		VALUES (?, NULL, ?, ?, ?, 'agent', ?, ?, ?, ?, ?, ?, ?, ?)`, endpointID, label, tokenHash, fmtTime(now), host, osUser, kind,
		enrolled, osUser, trust, source, role); err != nil {
		return fmt.Errorf("enroll endpoint: %w", err)
	}
	return tx.Commit()
}

// ErrHostTaken: a device's code named a machine a live endpoint already
// enrolled as (task MPCX); nothing is spent.
var ErrHostTaken = errors.New("this machine name is taken")

// openedLoginOf is the login a code minted for one opened login names
// (api loginJoinCode: label `<machine>-<login>`, the machine pinned, managed,
// no trust of its own); ok=false for every other code.
func openedLoginOf(label, machine, trust, role string) (string, bool) {
	if machine == "" || trust != "" || role != NodeRoleManaged || len(label) <= len(machine)+1 ||
		label[:len(machine)+1] != machine+"-" {
		return "", false
	}
	return label[len(machine)+1:], true
}

// JoinCodes lists codes, newest first.
func (s *Store) JoinCodes(limit int) ([]JoinCode, error) {
	if limit <= 0 {
		limit = 20
	}
	rows, err := s.read.Query(`SELECT label, kind, created_at, expires_at, used_at, endpoint_id, joined_host, joined_user, trust, role
		FROM fleet_join_codes ORDER BY created_at DESC LIMIT ` + strconv.Itoa(limit))
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []JoinCode{}
	for rows.Next() {
		var c JoinCode
		var created, expires string
		var used, ep sql.NullString
		if err := rows.Scan(&c.Label, &c.Kind, &created, &expires, &used, &ep, &c.JoinedHost, &c.JoinedUser, &c.Trust, &c.Role); err != nil {
			return nil, err
		}
		c.CreatedAt, _ = time.Parse(rfc, created)
		c.ExpiresAt, _ = time.Parse(rfc, expires)
		c.UsedAt = parseNullTime(used)
		c.EndpointID = ep.String
		out = append(out, c)
	}
	return out, rows.Err()
}

// CreateJoinCodeForDevice stores a fixed-kind code the hub mints for a
// login-registered node (claude-fleet#2212), tagged with the device key that
// asked — the dedup key DeviceNodeEndpoint reads.
func (s *Store) CreateJoinCodeForDevice(codeHash, deviceFP string, now time.Time, ttl time.Duration) error {
	// A device's own login is a person's terminal: it enrolls as a client
	// (claude-fleet#4886) — it connects and looks, it runs no task.
	_, err := s.write.Exec(`INSERT INTO fleet_join_codes (code_hash, label, kind, created_at, expires_at, device_fp, role)
		VALUES (?, '', ?, ?, ?, ?, ?)`, codeHash, NodeKindFixed, fmtTime(now), fmtTime(now.Add(ttl)), deviceFP, NodeRoleClient)
	return err
}

// DeviceNodeEndpoint is the live (not retired) endpoint a device's login
// registered, newest first; ErrNoSuchEndpoint when it has none — never
// registered, or retired since (`fleet node leave`, the /nodes card).
func (s *Store) DeviceNodeEndpoint(deviceFP string) (string, error) {
	var id string
	err := s.read.QueryRow(`SELECT c.endpoint_id FROM fleet_join_codes c
		JOIN endpoints e ON e.endpoint_id = c.endpoint_id
		WHERE c.device_fp = ? AND c.used_at IS NOT NULL AND e.retired_at IS NULL
		ORDER BY c.used_at DESC LIMIT 1`, deviceFP).Scan(&id)
	if errors.Is(err, sql.ErrNoRows) || (err == nil && id == "") {
		return "", ErrNoSuchEndpoint
	}
	return id, err
}

// LiveSeatOn is the newest live admin-role endpoint whose ENROLLED machine is
// host — the full name, any case (task MPCX): the seat a machine's program
// enrolled as host may reuse. Never a reported name, never another machine
// that shares a first label (`mac-a.home` is not `mac-a.office`), and never
// one a person's DEVICE enrolled (a `fleet login` node pass, a scan): that
// endpoint is the person's, and a machine reissuing its token would cut their
// node off after the grace (BREAK-IT machine-login-token-misissued);
// ErrNoSuchEndpoint when none.
func (s *Store) LiveSeatOn(host, login string) (string, error) {
	if host == "" || host == "?" {
		return "", ErrNoSuchEndpoint
	}
	var id string
	err := s.read.QueryRow(`SELECT e.endpoint_id FROM endpoints e
		WHERE e.enrolled_user = ? AND e.retired_at IS NULL AND LOWER(e.enrolled_host) = LOWER(?)
		  AND NOT EXISTS (SELECT 1 FROM fleet_join_codes c WHERE c.endpoint_id = e.endpoint_id
		      AND c.device_fp <> '' AND c.used_at IS NOT NULL)
		ORDER BY e.enrolled_at DESC LIMIT 1`, login, host).Scan(&id)
	if errors.Is(err, sql.ErrNoRows) || (err == nil && id == "") {
		return "", ErrNoSuchEndpoint
	}
	return id, err
}

// LoginsEnrolledOn counts the live endpoints enrolled on host (the full
// name, any case) as some login other than root, by any road but a device's —
// the logins a machine already holds there (the login-token door's cap).
func (s *Store) LoginsEnrolledOn(host string) (int, error) {
	var n int
	err := s.read.QueryRow(`SELECT COUNT(*) FROM endpoints e
		WHERE e.retired_at IS NULL AND LOWER(e.enrolled_host) = LOWER(?) AND e.enrolled_user <> 'root' AND e.enrolled_user <> ''
		  AND NOT EXISTS (SELECT 1 FROM fleet_join_codes c WHERE c.endpoint_id = e.endpoint_id
		      AND c.device_fp <> '' AND c.used_at IS NOT NULL)`, host).Scan(&n)
	return n, err
}

// LiveEndpointOn is the newest live endpoint that ENROLLED as OS user osUser
// on machine host — the enrolled login and name only, never a reported one
// (task MPCX); ErrNoSuchEndpoint when none.
func (s *Store) LiveEndpointOn(host, osUser string) (string, error) {
	var id string
	err := s.read.QueryRow(`SELECT endpoint_id FROM endpoints
		WHERE enrolled_user = ? AND retired_at IS NULL AND enrolled_host = ?
		ORDER BY enrolled_at DESC LIMIT 1`, osUser, host).Scan(&id)
	if errors.Is(err, sql.ErrNoRows) || (err == nil && id == "") {
		return "", ErrNoSuchEndpoint
	}
	return id, err
}

// RotateEndpointToken gives a live endpoint a new enrollment token. The old
// one keeps resolving for grace (claude-fleet#2501: a machine's node program
// may hold it while the login re-registers), then stops; grace 0 stops it at
// once. ErrNoSuchEndpoint when the endpoint is unknown or retired.
func (s *Store) RotateEndpointToken(endpointID, tokenHash string, now time.Time, grace time.Duration) error {
	var until any
	if grace > 0 {
		until = fmtTime(now.Add(grace))
	}
	res, err := s.write.Exec(`UPDATE endpoints SET prev_token_hash = token_hash, prev_token_until = ?, token_rotated_at = ?,
		token_hash = ? WHERE endpoint_id = ? AND retired_at IS NULL`,
		until, fmtTime(now), tokenHash, endpointID)
	if err != nil {
		return err
	}
	if n, _ := res.RowsAffected(); n != 1 {
		return ErrNoSuchEndpoint
	}
	return nil
}

// EndReissueGrace stops a reissued endpoint's previous token now, grace or no
// grace; the record of it stays for the refusal that names the reissue.
func (s *Store) EndReissueGrace(endpointID string) error {
	_, err := s.write.Exec(`UPDATE endpoints SET prev_token_until = NULL WHERE endpoint_id = ?`, endpointID)
	return err
}

// LinkDeviceEndpoint ties a device to a node it already is (claude-fleet#2212):
// a node joined before 登录即登记 (by a scan or a code) presents its own token
// once, and from then on DeviceNodeEndpoint finds it — a used code row, the
// same audit trail every enrollment leaves.
func (s *Store) LinkDeviceEndpoint(codeHash, deviceFP, endpointID string, now time.Time) error {
	defer s.identityChanged()
	ts := fmtTime(now)
	_, err := s.write.Exec(`INSERT INTO fleet_join_codes (code_hash, label, kind, created_at, expires_at, used_at, endpoint_id, device_fp)
		VALUES (?, '', ?, ?, ?, ?, ?, ?)`, codeHash, NodeKindFixed, ts, ts, ts, endpointID, deviceFP)
	return err
}
