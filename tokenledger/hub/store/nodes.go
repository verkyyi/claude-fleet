package store

import (
	"database/sql"
	"errors"
	"fmt"
	"time"
)

// The node roster of the fleet control channel (claude-fleet#1408): one row per
// agent connection, i.e. per (machine, login) endpoint, with its newest
// heartbeat.
//
// The table is created by EnsureNodes, never by schema.sql, because the whole
// fleet module is opt-in (CCQUOTA_FLEET=1): a hub that has not turned it on must
// leave its database exactly as it was. CREATE TABLE IF NOT EXISTS makes the
// call forward-compatible — a later version adds columns through the same
// migrate-style ALTERs, never by recreating the table.
const nodesSchema = `
CREATE TABLE IF NOT EXISTS nodes (
  endpoint_id    TEXT PRIMARY KEY REFERENCES endpoints(endpoint_id),
  hostname       TEXT NOT NULL DEFAULT '',
  os_user        TEXT NOT NULL DEFAULT '',
  machine_id     TEXT NOT NULL DEFAULT '',
  proto          INTEGER NOT NULL DEFAULT 0,
  heartbeat_ms  INTEGER NOT NULL DEFAULT 0,
  agent_version  TEXT NOT NULL DEFAULT '',
  connected_at   TEXT,
  last_heartbeat TEXT,
  status_json    TEXT NOT NULL DEFAULT '{}'
);`

// Node is one row of the roster.
type Node struct {
	EndpointID    string     `json:"endpoint_id"`
	Hostname      string     `json:"hostname"`
	OSUser        string     `json:"os_user"`
	MachineID     string     `json:"machine_id"`
	Proto         int        `json:"proto"`
	HeartbeatMS   int        `json:"heartbeat_ms"`
	AgentVersion  string     `json:"agent_version"`
	ConnectedAt   *time.Time `json:"connected_at"`
	LastHeartbeat *time.Time `json:"last_heartbeat"`
	// StatusJSON is the newest heartbeat payload, verbatim.
	StatusJSON string `json:"-"`
}

// EnsureNodes creates the node roster, the fleet registry (claude-fleet#1409),
// the principal/account tables (claude-fleet#1411), the certificate audit
// (claude-fleet#1412), the credential vault (claude-fleet#1415), the issue
// leases (claude-fleet#1422) and the relay audit (claude-fleet#1413). Idempotent.
func (s *Store) EnsureNodes() error {
	defer s.settingsChanged()
	existing, err := hasColumn(s.write, "fleet_settings", "key")
	if err != nil {
		return err
	}
	if _, err := s.write.Exec(s.d.ddl(nodesSchema)); err != nil {
		return fmt.Errorf("create nodes table: %w", err)
	}
	// The Fleet Hub registry rides the same switch (claude-fleet#1409).
	if _, err := s.write.Exec(s.d.ddl(fleetSchema)); err != nil {
		return fmt.Errorf("create fleet registry tables: %w", err)
	}
	// A fresh hub requires explicit grants. Upgrades keep the old default until
	// an administrator reviews migration; reopen never resets the chosen mode.
	mode := "strict"
	if existing {
		mode = "legacy"
	}
	if _, err := s.write.Exec(`INSERT INTO fleet_settings (key,value,updated) VALUES (?, ?, ?) ON CONFLICT(key) DO NOTHING`, "fleet.cred_policy.mode", mode, time.Now().UTC().Format(rfc)); err != nil {
		return err
	}
	if err := s.ensureFleetColumns(); err != nil {
		return err
	}
	if err := s.ensureFleetRelays(); err != nil {
		return err
	}
	if err := s.ensureFleetAccounts(); err != nil {
		return err
	}
	if err := s.ensureFleetCerts(); err != nil {
		return err
	}
	// The revocation list relays and doors refuse by (claude-fleet#3560).
	if err := s.ensureFleetRevocations(); err != nil {
		return err
	}
	// Service principals and their keys (claude-fleet#4003).
	if err := s.EnsureSvc(); err != nil {
		return err
	}
	// The task runner's queue (docs/dev/TASK-RUNNER.md).
	if err := s.EnsureRunnerTasks(); err != nil {
		return err
	}
	// Machine-to-machine certificates (claude-fleet#1626).
	if err := s.ensureFleetPeerCerts(); err != nil {
		return err
	}
	// Connected agents and their OAuth (task T4DN).
	if err := s.ensureFleetAgentGrants(); err != nil {
		return err
	}
	// A client's connection events (claude-fleet T689).
	if err := s.ensureFleetClientEvents(); err != nil {
		return err
	}
	// Browser terminals' records (claude-fleet#3838).
	if err := s.ensureChatRequests(); err != nil {
		return err
	}
	if err := s.ensureFleetTermSessions(); err != nil {
		return err
	}
	// A node's own signing key and the nonces it spent (claude-fleet#3699).
	if err := s.ensureFleetNodeKeys(); err != nil {
		return err
	}
	// The task record (claude-fleet#3325).
	if err := s.ensureFleetTasks(); err != nil {
		return err
	}
	// The hub's mirror of every window's ID (EPIC T497 C2).
	if err := s.ensureFleetIDs(); err != nil {
		return err
	}
	if err := s.repairTaskPlaceholderTitles(); err != nil {
		return err
	}
	// The team configuration layer (claude-fleet#1726).
	if err := s.ensureFleetTeamBundles(); err != nil {
		return err
	}
	// Each person's own configuration layer (claude-fleet#1856).
	if err := s.ensureFleetPersonBundles(); err != nil {
		return err
	}
	// The direct door's keys, names and homes (claude-fleet#3068).
	if err := s.ensureFleetEntry(); err != nil {
		return err
	}
	// The release ledger (claude-fleet#3140).
	if err := s.ensureFleetReleaseTrains(); err != nil {
		return err
	}
	// What a worker on another machine left behind (claude-fleet#1609).
	if err := s.ensureFleetWorkerRecords(); err != nil {
		return err
	}
	// One progress stream per parent (claude-fleet#1648).
	if err := s.ensureFleetProgress(); err != nil {
		return err
	}
	// Registered devices + their audit (claude-fleet#1470).
	if err := s.ensureFleetDevices(); err != nil {
		return err
	}
	if err := s.ensureFleetCreds(); err != nil {
		return err
	}
	// Session passes for untrusted machines (claude-fleet#1969).
	if err := s.ensureFleetSessionCreds(); err != nil {
		return err
	}
	// Their account bindings, for the cluster credential proxy (claude-fleet#1973).
	if err := s.ensureFleetSessionBinds(); err != nil {
		return err
	}
	// The credential gateway core's own tables (CRED-GATEWAY.md P1 ②).
	if err := s.ensureCredgate(); err != nil {
		return err
	}
	// What a remote core must remember across a restart and its replicas
	// (CRED-GATEWAY.md §7 ⑤b): written only by `ccquota credgate serve`.
	if err := s.ensureCredgateSeen(); err != nil {
		return err
	}
	// Each person's current home session (claude-fleet#2564).
	if err := s.ensureFleetHomeCurrent(); err != nil {
		return err
	}
	// The 60-second trial's waitlist and timings (claude-fleet#3590).
	if err := s.ensureFleetTrials(); err != nil {
		return err
	}
	// A new web session's wait, press to first reply (task PNWW).
	if err := s.ensureHealth(); err != nil {
		return err
	}
	// What a person in Shanghai or California sees of the entries (vantage probes).
	if err := s.ensureVantage(); err != nil {
		return err
	}
	// Who calls the agent door, by kind of network (admin health).
	if err := s.ensureCallerNet(); err != nil {
		return err
	}
	if err := s.ensureChatTimings(); err != nil {
		return err
	}
	// A home link's latency and drops, measured from the hub (task PNWW).
	if err := s.ensureLinkStats(); err != nil {
		return err
	}
	// What the views see of reaching their sessions and links (task FQAR).
	if err := s.ensureReachStats(); err != nil {
		return err
	}
	// Per-person usage against a person's budget (claude-fleet#1977).
	if err := s.ensureFleetPersonUsage(); err != nil {
		return err
	}
	// Every subscription-pool request, filed under its person (claude-fleet#3226).
	if err := s.ensurePoolUsage(); err != nil {
		return err
	}
	// Tokenman's 收银: orders, the token grants they buy, the usage cursor.
	if err := s.ensureTmPay(); err != nil {
		return err
	}
	// The vault's KMS-wrapped data key (claude-fleet#1417).
	if err := s.ensureFleetCredKey(); err != nil {
		return err
	}
	// Session moves through the hub (claude-fleet#1426).
	if err := s.ensureFleetMoves(); err != nil {
		return err
	}
	// Each person's home base, one git bundle (claude-fleet#5715).
	if err := s.ensureFleetHomeBases(); err != nil {
		return err
	}
	// Each person's own sealed secrets (fleet secrets).
	if err := s.ensureHubPersonSecrets(); err != nil {
		return err
	}
	// Writing-area attachments in transit (claude-fleet#2393).
	if err := s.ensureFleetAttachments(); err != nil {
		return err
	}
	// Issue leases (claude-fleet#1422).
	if err := s.ensureFleetLeases(); err != nil {
		return err
	}
	// Join codes (claude-fleet#1418).
	if err := s.ensureFleetJoin(); err != nil {
		return err
	}
	// Node kinds (claude-fleet#1428) and a login node's device
	// (claude-fleet#2212) — after the join codes, whose table it widens.
	if err := s.ensureNodeKind(); err != nil {
		return err
	}
	// A cluster's pods (claude-fleet#3553).
	if err := s.ensureFleetClusterPods(); err != nil {
		return err
	}
	// …and each one's last reading, from its cluster's fleet-ops (claude-fleet#3734).
	if err := s.ensureFleetClusterReadings(); err != nil {
		return err
	}
	// Trust on the endpoint, join codes that carry it, and each machine's
	// desired state (claude-fleet#2214) — after the join codes, too.
	if err := s.ensureFleetIdentity(); err != nil {
		return err
	}
	// Node-lost / lease-conflict alerts (claude-fleet#1630).
	if err := s.ensureFleetAlerts(); err != nil {
		return err
	}
	// The relay audit (claude-fleet#1413).
	if err := s.ensureFleetPreviews(); err != nil {
		return err
	}
	// Organizations and subscription pools (task PNWW) — after the vault
	// and the people, whose rows its bootstrap files.
	if err := s.ensureFleetOrgs(); err != nil {
		return err
	}
	if err := s.ensureFleetSSHRelays(); err != nil {
		return err
	}
	if err := s.ensureOperationSessions(); err != nil {
		return err
	}
	if err := s.ensureSessionArchives(); err != nil {
		return err
	}
	// 快速物料台: generations, by person and organization.
	if err := s.ensureMaterials(); err != nil {
		return err
	}
	return s.ensureSessionListRevision()
}

// NodeConnected records that endpointID opened a control channel speaking
// proto, and will send a heartbeat every heartbeatMS milliseconds.
//
// last_heartbeat is set too: a node that has just said hello is alive by
// definition, and leaving it NULL would show a fresh connection as lost until
// its first heartbeat lands.
func (s *Store) NodeConnected(endpointID, hostname, osUser, agentVersion string, proto, heartbeatMS int, at time.Time) error {
	ts := at.UTC().Format(rfc)
	_, err := s.write.Exec(`
		INSERT INTO nodes (endpoint_id, hostname, os_user, proto, heartbeat_ms, agent_version, connected_at, last_heartbeat)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?)
		ON CONFLICT(endpoint_id) DO UPDATE SET
		  hostname = excluded.hostname, os_user = excluded.os_user,
		  proto = excluded.proto, heartbeat_ms = excluded.heartbeat_ms,
		  agent_version = excluded.agent_version,
		  connected_at = excluded.connected_at, last_heartbeat = excluded.last_heartbeat`,
		endpointID, hostname, osUser, proto, heartbeatMS, agentVersion, ts, ts)
	return err
}

// NodeHeartbeat stores a heartbeat. The row must exist (NodeConnected first):
// a heartbeat with no hello is refused rather than inventing a node whose
// protocol version nobody stated.
func (s *Store) NodeHeartbeat(endpointID, hostname, osUser, machineID string, proto int, statusJSON string, at time.Time) error {
	res, err := s.write.Exec(`
		UPDATE nodes SET hostname = ?, os_user = ?, machine_id = ?, proto = ?,
		       status_json = ?, last_heartbeat = ?
		 WHERE endpoint_id = ?`,
		hostname, osUser, machineID, proto, statusJSON, at.UTC().Format(rfc), endpointID)
	if err != nil {
		return err
	}
	if n, _ := res.RowsAffected(); n == 0 {
		return errors.New("heartbeat from a node that never said hello")
	}
	// An endpoint enrolled with no machine name (`ccquota enroll`, the
	// operator's) enrolls under the first one it reports (claude-fleet#2214);
	// a join always names one, and a stamped name is never moved.
	if hostname != "" {
		res, err := s.write.Exec(`UPDATE endpoints SET enrolled_host = ? WHERE endpoint_id = ? AND enrolled_host = ''`,
			hostname, endpointID)
		if err != nil {
			return fmt.Errorf("stamp enrolled host: %w", err)
		}
		if n, _ := res.RowsAffected(); n > 0 {
			s.identityChanged()
		}
	}
	// Its login likewise (task MPCX): the login its join recorded when there
	// was one (a row an older replica enrolled), else the first it reports —
	// never root or the admin role account on an endpoint a device enrolled
	// or was linked to (it stays unstamped). One statement, no extra read.
	if osUser != "" {
		res, err := s.write.Exec(`UPDATE endpoints SET enrolled_user = CASE WHEN os_user <> '' THEN os_user ELSE ? END
			WHERE endpoint_id = ? AND enrolled_user = ''
			  AND NOT ((CASE WHEN os_user <> '' THEN os_user ELSE ? END) IN ('root', '_fleetadmin', 'fleetadmin')
			    AND EXISTS (SELECT 1 FROM fleet_join_codes c WHERE c.endpoint_id = endpoints.endpoint_id
			      AND c.device_fp <> '' AND c.used_at IS NOT NULL))`, osUser, endpointID, osUser)
		if err != nil {
			return fmt.Errorf("stamp enrolled user: %w", err)
		}
		if n, _ := res.RowsAffected(); n > 0 {
			s.identityChanged()
		}
	}
	return nil
}

// Nodes lists the roster, by hostname then login. Lost nodes are listed too:
// a lost node is reported as lost, never dropped and never read as idle.
func (s *Store) Nodes() ([]Node, error) {
	return s.nodesWhere(``)
}

// Node is one endpoint's roster row — Nodes' row for it, by its key — nil
// when it never connected (or is retired). A caller that wants one node reads
// one row (claude-fleet#5749): the whole roster carries every node's status
// document, and was read once per request on a node's own routes.
func (s *Store) Node(endpointID string) (*Node, error) {
	rows, err := s.nodesWhere(` AND endpoint_id = ?`, endpointID)
	if err != nil || len(rows) == 0 {
		return nil, err
	}
	return &rows[0], nil
}

// NodesOf is Nodes' rows for one login on one machine (exact names), in
// Nodes' order.
func (s *Store) NodesOf(hostname, osUser string) ([]Node, error) {
	return s.nodesWhere(` AND hostname = ? AND os_user = ?`, hostname, osUser)
}

func (s *Store) nodesWhere(and string, args ...any) ([]Node, error) {
	rows, err := s.read.Query(`
		SELECT endpoint_id, hostname, os_user, machine_id, proto, heartbeat_ms,
		       agent_version, connected_at, last_heartbeat, status_json
		  FROM nodes WHERE NOT EXISTS
		  (SELECT 1 FROM endpoints e WHERE e.endpoint_id = nodes.endpoint_id AND e.retired_at IS NOT NULL)`+and+`
		 ORDER BY hostname, os_user, endpoint_id`, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []Node{}
	for rows.Next() {
		var n Node
		var conn, last sql.NullString
		if err := rows.Scan(&n.EndpointID, &n.Hostname, &n.OSUser, &n.MachineID, &n.Proto,
			&n.HeartbeatMS, &n.AgentVersion, &conn, &last, &n.StatusJSON); err != nil {
			return nil, err
		}
		n.ConnectedAt = parseNullTime(conn)
		n.LastHeartbeat = parseNullTime(last)
		out = append(out, n)
	}
	return out, rows.Err()
}
