package api

import (
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"math"
	"net/http"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/control"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/fleetid"
)

// The read-only half of the Fleet Hub, in the hub (claude-fleet#1409).
//
// bin/fleet_hub.py answers "which fleets exist and what are their windows" by
// SSHing into every registered machine. Here the machines have already told
// us: each heartbeat carries this login's fleets and their window lists, and
// RecordFleetSnapshot keeps them as a registry. A query is answered from that
// registry, and — for fleet_status / config_get / operation_get — asked once
// more of the node itself over the control channel when it is connected and
// says it serves reads (control.CapRead). The node runs the same
// fleet-control.py rpc the SSH path ran, so the answer is the same object.
//
// Identity is the Python scheme, byte for byte (shared/fleetid): a fleet UUID
// or worker_id a caller learned from the SSH hub is the same one here.
//
// Every query is scoped to the caller (EPIC #1407 共同约定 5) through ONE seam,
// fleetScope, which is C4's Server.FleetScope (claude-fleet#1411): the
// operator's doors (viewer token, --no-auth) see every machine; a person
// signed in with GitHub sees only their own logins.

// FleetFault is a refusal with a Fleet Hub code (the same codes the Python
// hub returns, so a client written against one reads the other).
type FleetFault struct {
	Code    string `json:"code"`
	Message string `json:"message"`
	// Scope is set only when a connected agent's grant lacks the scope the
	// call needs (authorize): the one refusal the person can cure by granting
	// more, which /mcp answers with an insufficient_scope challenge
	// (MCPInsufficientScope, task T4DN). Never sent on the wire.
	Scope string `json:"-"`
}

func (f *FleetFault) Error() string { return f.Code + ": " + f.Message }

func fault(code, msg string) *FleetFault { return &FleetFault{Code: code, Message: msg} }

// fleetReadTimeout bounds one live read over the control channel. Past it the
// answer comes from the last heartbeat, labelled as such.
const fleetReadTimeout = 8 * time.Second

// fleetPrincipal is who is asking, and what they may see.
type fleetPrincipal struct {
	// Actor names the caller in the journal and the audit log: the viewer,
	// or "operator" for the shared token (which names nobody).
	Actor string
	// TaskOwner uses the task-record door's owner for a node placement. Actor
	// remains the node/session identity in the dispatch journal and audit.
	TaskOwner string
	// Person is the signed-in principal behind the call, "" for the operator's
	// doors. It picks the grant (claude-fleet#1410): the operator holds every
	// scope, a person holds Server.FleetPersonScopes.
	Person string
	// scope is nil for the operator (sees everything), else the (machine,
	// login) pairs this caller may see.
	scope func(hostname, osUser string) bool
	// From is the machine a node's own request came from (its roster
	// hostname, /v1/node/place and /v1/node/move): a personal machine takes
	// work asked from itself only (claude-fleet#1721). "" for a person's or
	// the operator's door — their client lease's host stands in.
	From string
	// Worker is the session a node's call was made for (claude-fleet#1810):
	// a verified worker assertion, nil when the node spoke for itself. It
	// never widens scope — the node's own rules still hold — it narrows what
	// the call may name to that session, and the journal and audit carry it.
	Worker *workerClaims
	// API is a caller that came with an Authorization bearer (a script, the
	// hub MCP), not a browser's cookie (task DDBQ): what it starts is listed
	// apart, as API 派发.
	API bool
	// Grant is a connected agent's scopes (task T4DN): nil for every other
	// door. A write needs its scope here as well as in the person's own.
	Grant []string
}

// All reports whether the caller sees every machine.
func (p fleetPrincipal) All() bool { return p.scope == nil }

func (p fleetPrincipal) sees(hostname, osUser string) bool {
	return p.scope == nil || p.scope(hostname, osUser)
}

// fleetScope is the one place a fleet read asks "what may this caller see":
// C4's Server.FleetScope (claude-fleet#1411) — nil for the operator's doors
// (viewer token), else exactly the signed-in person's ACTIVE
// (machine, login) accounts.
func (s *Server) fleetScope(r *http.Request) (func(hostname, osUser string) bool, error) {
	if s.fleetScopeHook != nil {
		return s.fleetScopeHook(r)
	}
	return s.FleetScope(r)
}

// FleetPrincipal resolves the caller of r.
func (s *Server) FleetPrincipal(r *http.Request) (fleetPrincipal, error) {
	scope, err := s.fleetScope(r)
	if err != nil {
		return fleetPrincipal{}, err
	}
	// A person is journalled as their principal, whatever the access
	// log calls them: it is the key their idempotency and operations are
	// scoped by.
	person := principalOf(r.Context())
	actor := person
	if actor == "" {
		actor = viewerOf(r.Context())
	}
	if actor == "" {
		actor = "operator"
	}
	p := fleetPrincipal{Actor: actor, Person: person, scope: scope, API: bearer(r) != ""}
	if g := agentGrantOf(r.Context()); g != nil {
		p.Grant = append([]string{}, g.Scopes...)
	}
	return p, nil
}

// --- registry feed (heartbeats) -----------------------------------------

// recordFleets turns one heartbeat into registry rows. verify is true for an
// agent that reports each fleet's checkout (one that said CapRead): then every
// fleet UUID is re-derived from (machine, name, repo, checkout) and a fleet
// whose UUID does not add up is dropped, never registered under a wrong id.
// reconnect is the connection's first beat: its sessions are checked against
// the leases other workers hold (claude-fleet#1630).
func (s *Server) recordFleets(ep store.Endpoint, hb control.Heartbeat, verify, reconnect bool, at time.Time) {
	if hb.MachineID == "" || hb.FleetError != "" {
		// No claude-fleet, or this beat could not read it: keep what the
		// registry knew rather than marking every fleet gone.
		return
	}
	if !fleetid.IsUUID(hb.MachineID) {
		log.Printf("node %s: heartbeat machine_id %q is not a canonical UUID; fleets not registered", ep.ID, hb.MachineID)
		return
	}
	host, user := hb.Hostname, hb.OSUser
	if host == "" {
		host = ep.Hostname
	}
	if user == "" {
		user = ep.OSUser
	}
	// The registry row names the machine and login the hub holds this node
	// to (task MPCX) — what its links are routed to by — never a report
	// that differs from its enrollment: every reader of the row (who sees a
	// fleet, whose relay, pass or ticket it is, where a start may go) reads
	// the hub's word.
	host, user = s.routeSelf(&ep, s.nodeSelfFrom(&ep, host, user))
	reports := make([]store.FleetReport, 0, len(hb.Fleets))
	selected, checkClaude := s.setting(NativeHandoffKey), s.setting(NativeClaudeHandoffKey)
	underived := map[string]bool{}
	for _, f := range hb.Fleets {
		if !fleetid.IsUUID(f.FleetID) {
			log.Printf("node %s: fleet %q has no canonical UUID; skipped", ep.ID, f.Name)
			continue
		}
		if verify {
			want, _ := fleetid.FleetID(hb.MachineID, f.Name, f.Repo, f.Checkout)
			if want != f.FleetID {
				// Once a window per (endpoint, fleet), and an alert: its
				// sessions are off the hub's list (T906).
				underived[ep.ID+"/"+f.FleetID] = true
				s.fleetUnderived(ep, host, user, hb.MachineID, f, at)
				continue
			}
		}
		workers := consistentWorkers(f.FleetID, f.Workers, selected, checkClaude)
		reports = append(reports, store.FleetReport{
			FleetID: f.FleetID, Name: f.Name, Repo: f.Repo, Checkout: f.Checkout, Agent: f.Agent,
			Repos: reportedRepos(f.Repos), State: f.State, WorkerCount: f.Count, WorkersJSON: string(workers),
		})
	}
	if verify {
		s.settleUnderived(ep, underived, reconnect, at)
	}
	rejected, err := s.Store.RecordFleetSnapshot(ep.ID, host, user, hb.MachineID, reports, at)
	if errors.Is(err, store.ErrMachineHeld) {
		s.fleetMachineHeld(ep, hb.MachineID, at)
		return
	}
	s.machineHeld.Delete(ep.ID)
	if err != nil {
		log.Printf("node %s: record fleets: %v", ep.ID, err)
		return
	}
	for _, id := range rejected {
		log.Printf("node %s: fleet %s is registered to another machine; refused", ep.ID, id)
	}
	// A held fleet_sessions long poll reads again (claude-fleet#1526) — at
	// once when the caller sees this login.
	s.sessionsChanged.fireFor(loginKey(host, user))
	// Issue leases ride the same beat (claude-fleet#1422): a session it
	// shows renews its lease, a session it no longer shows releases it.
	s.renewLeases(ep, host, user, reports, rejected, reconnect, s.leaseClock())
}

// fleetMachineHeld logs, once a window per endpoint, a heartbeat whose
// machine id another live node holds (store.ErrMachineHeld, task MPCX).
func (s *Server) fleetMachineHeld(ep store.Endpoint, machineID string, at time.Time) {
	s.machineHeld.Store(ep.ID, machineID+" is registered to another live node; retire that node (or wait "+
		store.MachineHolderQuiet.String()+" of its silence) and this one's fleets register")
	if ok, _ := s.logQuiet.allow("machine-held/"+ep.ID, at); !ok {
		return
	}
	log.Printf("node %s: heartbeat machine_id %s is registered to another node; fleets not registered", ep.ID, machineID)
	s.leaseAudit("node:"+ep.ID, "node_identity", "endpoint:"+ep.ID,
		"MACHINE ID HELD — "+machineID+" is registered to another node: its fleets were not registered", at)
}

// maxFleetRepos bounds the repo list one fleet may report.
const maxFleetRepos = 64

// reportedRepos keeps the owner/name entries of a heartbeat's repo list
// (claude-fleet#1512), each once, in the agent's order. nil when there are
// none — the row then reads as an older agent's: its one repo.
func reportedRepos(in []string) []string {
	var out []string
	for _, r := range in {
		if len(out) == maxFleetRepos {
			break
		}
		if leaseRepoRE.MatchString(r) && !hasString(out, r) {
			out = append(out, r)
		}
	}
	return out
}

// consistentWorkers returns a fleet's window list with every worker_id checked
// against the fleet it came with: <fleet UUID>/<key>, key well-formed. A
// window whose id does not add up keeps its row but loses the id — it is
// listed, never routable under a borrowed identity.
func consistentWorkers(fleetID string, raw json.RawMessage, selected, checkClaude string) json.RawMessage {
	var ws []map[string]any
	if len(raw) == 0 || json.Unmarshal(raw, &ws) != nil {
		return json.RawMessage("[]")
	}
	for _, w := range ws {
		// Only this ingestion step can retain the original cold worker.
		delete(w, nativeColdWorker)
		id, _ := w["worker_id"].(string)
		key, _ := w["key"].(string)
		if id == "" {
			continue
		}
		fid, k, err := fleetid.ParseWorkerID(id)
		// A keyless window (a no-repo session, claude-fleet#1749) is listed under
		// its identity: <fleet UUID>/<fleet_id>, the id half its own "identity".
		ident, _ := w["identity"].(string)
		byIdent := key == "" && ident != "" && k == ident && fleetid.IsUUID(k)
		if err != nil || fid != fleetID || (k != key && !byIdent) {
			w["worker_id"] = nil
			// A cold park may have a display key and a different identity
			// address. Preserve the latter separately for the selected task.
			// It remains unroutable through the Classic worker_id.
			if err == nil && fid == fleetID && k == ident &&
				((k == selected && keyedColdWorker(w, "codex")) || (k == checkClaude && keyedColdWorker(w, "claude"))) {
				w[nativeColdWorker] = id
			}
		}
	}
	out, err := json.Marshal(ws)
	if err != nil {
		return json.RawMessage("[]")
	}
	return out
}

// --- live reads over the control channel --------------------------------

// pendingReads routes TypeResult / TypeError replies back to the request that
// is waiting for them, by op_id.
type pendingReads struct {
	mu   sync.Mutex
	wait map[string]chan control.Message
}

func (p *pendingReads) add(op string) chan control.Message {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.wait == nil {
		p.wait = map[string]chan control.Message{}
	}
	ch := make(chan control.Message, 1)
	p.wait[op] = ch
	return ch
}

func (p *pendingReads) remove(op string) {
	p.mu.Lock()
	defer p.mu.Unlock()
	delete(p.wait, op)
}

// deliver hands a reply to its waiter; false when nobody is waiting (it timed
// out, or the op_id was never ours).
func (p *pendingReads) deliver(m control.Message) bool {
	p.mu.Lock()
	ch := p.wait[m.OpID]
	delete(p.wait, m.OpID)
	p.mu.Unlock()
	if ch == nil {
		return false
	}
	ch <- m
	return true
}

// NodeRead asks endpointID's node for one fleet-control.py read method and
// returns its result. It refuses before sending when the node is offline,
// speaks an incompatible protocol, or never said it serves reads.
func (s *Server) NodeRead(ctx context.Context, endpointID, method string, params any) (json.RawMessage, string, error) {
	if !control.ReadMethods[method] {
		return nil, "", fault("INVALID_ARGUMENT", "not a read method: "+method)
	}
	timeout := fleetReadTimeout
	if fleetGHReads[method] {
		timeout = ghReadTimeout
	}
	if method == "id_presence" {
		timeout = idPresenceTimeout // every fleet's windows (EPIC T497 C6)
	}
	c := s.nodes.get(endpointID)
	if c == nil {
		// Held by another replica (claude-fleet#2124): its NodeRead answers.
		if peer, ok := s.peerOf(ctx, endpointID); ok {
			return s.forwardRead(ctx, peer, method, params)
		}
		return nil, "", ErrNodeOffline
	}
	if !control.Compatible(int(c.proto.Load())) {
		return nil, "", control.ErrIncompatible
	}
	if !c.canRead {
		return nil, "", fault("UNAVAILABLE", "this node's agent predates live reads; upgrade ccquota there")
	}
	p, err := json.Marshal(params)
	if err != nil {
		return nil, "", err
	}
	msg, err := control.New(control.TypeRequest, control.Request{Method: method, Params: p})
	if err != nil {
		return nil, "", err
	}
	ch := c.pending.add(msg.OpID)
	defer c.pending.remove(msg.OpID)
	ctx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	if err := c.wire.write(ctx, msg); err != nil {
		return nil, "", fault("UNAVAILABLE", "control channel write failed: "+err.Error())
	}
	select {
	case <-ctx.Done():
		return nil, "", fault("TIMEOUT", "the node did not answer in time")
	case reply := <-ch:
		if reply.Type == control.TypeError {
			if reply.Error != nil {
				return nil, "", fault(reply.Error.Code, reply.Error.Message)
			}
			return nil, "", fault("REMOTE_ERROR", "the node refused the request")
		}
		var r control.Result
		if err := json.Unmarshal(reply.Payload, &r); err != nil {
			return nil, "", fault("PROTOCOL_ERROR", "malformed result from the node")
		}
		return r.Result, r.MachineID, nil
	}
}

// --- the tools ------------------------------------------------------------

// FleetView is one registered fleet as fleet_list presents it: the Python
// hub's snapshot fields, plus where it lives and how fresh it is.
type FleetView struct {
	FleetID      string    `json:"fleet_id"`
	MachineID    string    `json:"machine_id"`
	Name         string    `json:"name"`
	Repo         string    `json:"repo"`
	Repos        []string  `json:"repos,omitempty"` // claude-fleet#1512; absent from an older agent
	Checkout     string    `json:"checkout"`
	Agent        string    `json:"agent"`
	MachineName  string    `json:"machine_name"`
	OSUser       string    `json:"os_user"`
	EndpointID   string    `json:"endpoint_id"`
	Registered   bool      `json:"registered"`
	State        string    `json:"state"`
	Count        int       `json:"count"`
	Availability string    `json:"availability"` // online | lost
	Disabled     string    `json:"disabled,omitempty"`
	ObservedAt   time.Time `json:"observed_at"`
	AgeSec       float64   `json:"age_sec"`
}

// FleetSession is one window of one fleet on one machine — the row of "my
// sessions". The worker fields are fleet-control.py's, verbatim.
type FleetSession struct {
	WorkerID     *string `json:"worker_id"`
	MachineName  string  `json:"machine_name"`
	OSUser       string  `json:"os_user"`
	FleetID      string  `json:"fleet_id"`
	FleetName    string  `json:"fleet_name"`
	Availability string  `json:"availability"`
	// Disabled is why the person's machine allowlist leaves this machine
	// out (claude-fleet#3824; Availability "disabled"): the session is kept,
	// it cannot be used — 已停用（管理员限制）.
	Disabled string         `json:"disabled,omitempty"`
	Worker   map[string]any `json:"worker"`
	// ObservedAt is when the hub last heard this fleet's window list, so a
	// lost machine's rows can say how old they are (claude-fleet#1429).
	ObservedAt time.Time `json:"observed_at"`
	AgeSec     float64   `json:"age_sec"`
	// TokensToday is the session's pool tokens since this UTC midnight
	// (pool_usage by worker_id, claude-fleet#3377) — what the session page,
	// the ⌘P list and the top line show. Absent = none recorded, never 0.
	TokensToday int64 `json:"tokens_today,omitempty"`
}

// FleetNode is one machine in a fleet_sessions answer (claude-fleet#1475):
// the sidebar's machine status line draws one per machine — online, 维护中 or lost,
// how many of the caller's sessions it runs, and when the hub last heard it,
// so a lost machine's line can say how long ago. A machine the caller may see
// is listed even with no session on it.
type FleetNode struct {
	MachineName  string `json:"machine_name"`
	Availability string `json:"availability"`
	// Disabled: as FleetSession's (claude-fleet#3824).
	Disabled string `json:"disabled,omitempty"`
	// Sessions is nil when a fleet of the caller's on this machine could not
	// be read (state "unknown", claude-fleet#1465): its rows are missing, so
	// the count is unknown — the status line draws "?", never 0.
	// SessionsUnknown names those fleets as "<login>/<fleet>".
	Sessions        *int      `json:"sessions"`
	SessionsUnknown []string  `json:"sessions_unknown,omitempty"`
	ObservedAt      time.Time `json:"observed_at"`
	AgeSec          float64   `json:"age_sec"`
}

// nodeAvailability maps endpoint → online|maintenance|lost from the roster
// (maintenance: the operator's 维护中 flag over a heard node, claude-fleet#1427).
func (s *Server) nodeAvailability(now time.Time) map[string]string {
	out := map[string]string{}
	rows, err := s.Store.Nodes()
	if err != nil {
		return out
	}
	settings, _ := s.Store.FleetSettings()
	for _, n := range rows {
		out[n.EndpointID] = nodeAvail(n.Hostname, n.LastHeartbeat, n.HeartbeatMS, settings, now)
	}
	return out
}

func (s *Server) visibleFleets(p fleetPrincipal, now time.Time) ([]FleetView, []store.FleetRow, error) {
	rows, err := s.Store.Fleets()
	if err != nil {
		return nil, nil, err
	}
	avail := s.nodeAvailability(now)
	views, kept := []FleetView{}, []store.FleetRow{}
	for _, r := range rows {
		if !p.sees(r.Hostname, r.OSUser) {
			continue
		}
		// A person sees, and places on, another device's fleet never — even
		// one enrolled under their machine and login (task MPCX).
		if p.Person != "" && !s.linkServes(r.EndpointID, p.Person) {
			continue
		}
		a := avail[r.EndpointID]
		if a == "" {
			a = "lost"
		}
		views = append(views, FleetView{
			FleetID: r.FleetID, MachineID: r.MachineID, Name: r.Name, Repo: r.Repo, Repos: r.Repos, Checkout: r.Checkout,
			Agent: r.Agent, MachineName: r.Hostname, OSUser: r.OSUser, EndpointID: r.EndpointID,
			Registered: r.Present, State: r.State, Count: r.WorkerCount, Availability: a,
			ObservedAt: r.ObservedAt, AgeSec: now.Sub(r.ObservedAt).Seconds(),
		})
		kept = append(kept, r)
	}
	return views, kept, nil
}

// FleetList is fleet_list: every fleet the caller may see, on every machine.
// With refresh, each one on a connected node is re-read live first (in
// parallel, bounded); without it the answer is the heartbeat registry, which
// is never older than a few seconds for an online node.
func (s *Server) FleetList(req *http.Request, refresh bool) (map[string]any, error) {
	p, err := s.FleetPrincipal(req)
	if err != nil {
		return nil, err
	}
	ctx := req.Context()
	now := time.Now()
	if refresh {
		_, rows, err := s.visibleFleets(p, now)
		if err != nil {
			return nil, err
		}
		var wg sync.WaitGroup
		for _, r := range rows {
			if !r.Present {
				continue
			}
			wg.Add(1)
			go func(r store.FleetRow) {
				defer wg.Done()
				_, _ = s.liveStatus(ctx, r)
			}(r)
		}
		wg.Wait()
		now = time.Now()
	}
	views, _, err := s.visibleFleets(p, now)
	if err != nil {
		return nil, err
	}
	return map[string]any{"fleets": views}, nil
}

// FleetSessions flattens every visible fleet's windows into one list: "my
// sessions", across machines. Ordered by machine, login, fleet, then key.
func (s *Server) buildFleetSessions(req *http.Request, p fleetPrincipal) (map[string]any, error) {
	now := time.Now()
	views, rows, err := s.visibleFleets(p, now)
	if err != nil {
		return nil, err
	}
	out := []FleetSession{}
	machines := map[string]bool{}
	// One FleetNode per machine (claude-fleet#1475): the newest observation
	// wins the timestamp, any online fleet makes the machine online, and the
	// session count is this answer's rows on it.
	nodes := map[string]*FleetNode{}
	// Beside the validator's digest (claude-fleet#1481, fleetSessionsETag);
	// the tokens moved too (claude-fleet#3377), so a session's count is never
	// held behind a 304.
	lost := 0
	var tokens int64
	used, err := s.cred().UsageByWorker(now.UTC().Truncate(24 * time.Hour))
	if err != nil {
		used = nil // the list stands without its counts
	}
	// The person's machine allowlist (claude-fleet#3824): a heard machine it
	// leaves out reads "disabled", with the reason — never as one to enter.
	mallow, err := s.machineAllowFor(p.Person)
	if err != nil {
		return nil, err
	}
	for i := range views {
		if views[i].Availability == "lost" {
			continue
		}
		if why := s.denyEndpoint(mallow, rows[i].EndpointID, rows[i].Hostname); why != "" {
			views[i].Availability, views[i].Disabled = MachineAvailDisabled, MachineDisabledWord+"："+why
		}
	}
	for i, r := range rows {
		n := nodes[r.Hostname]
		if n == nil {
			zero := 0
			n = &FleetNode{MachineName: r.Hostname, Availability: "lost", Sessions: &zero}
			nodes[r.Hostname] = n
		}
		if a := views[i].Availability; a != "lost" && n.Availability == "lost" {
			// Heard through any login: online, or maintenance (#1427) — the
			// flag is the machine's, so its heard logins all say the same.
			n.Availability, n.Disabled = a, views[i].Disabled
		}
		if r.ObservedAt.After(n.ObservedAt) {
			n.ObservedAt = r.ObservedAt
			n.AgeSec = now.Sub(r.ObservedAt).Seconds()
		}
		if !r.Present {
			continue
		}
		machines[r.Hostname] = true
		if r.State == control.FleetStateUnknown {
			n.Sessions = nil
			n.SessionsUnknown = append(n.SessionsUnknown, r.OSUser+"/"+r.Name)
		}
		if views[i].Availability == "lost" {
			lost++
		}
		var ws []map[string]any
		_ = json.Unmarshal([]byte(r.WorkersJSON), &ws)
		sort.SliceStable(ws, func(a, b int) bool {
			ka, _ := ws[a]["key"].(string)
			kb, _ := ws[b]["key"].(string)
			return ka < kb
		})
		for _, w := range ws {
			var id *string
			if v, ok := w["worker_id"].(string); ok && v != "" {
				id = &v
			}
			fs := FleetSession{WorkerID: id, MachineName: r.Hostname, OSUser: r.OSUser,
				FleetID: r.FleetID, FleetName: r.Name, Availability: views[i].Availability, Disabled: views[i].Disabled, Worker: w,
				ObservedAt: r.ObservedAt, AgeSec: now.Sub(r.ObservedAt).Seconds()}
			if id != nil {
				fs.TokensToday = used[*id]
				tokens += fs.TokensToday
			}
			out = append(out, fs)
			// a direct session is relayed, and is none of the machine's sessions
			if n.Sessions != nil && w["kind"] != directSessionKind {
				*n.Sessions++
			}
		}
	}
	hosts := make([]string, 0, len(machines))
	for h := range machines {
		hosts = append(hosts, h)
	}
	sort.Strings(hosts)
	nodeList := make([]FleetNode, 0, len(nodes))
	for _, n := range nodes {
		nodeList = append(nodeList, *n)
	}
	sort.Slice(nodeList, func(a, b int) bool { return nodeList[a].MachineName < nodeList[b].MachineName })
	res := map[string]any{"machines": hosts, "count": len(out), "sessions": out, "nodes": nodeList,
		"etag": fleetSessionsETag(fleetSessionsDigest(out, nodeList, hosts), len(out), lost, tokens)}
	// The one session list (A4G2): the caller's own records and sessions, as the
	// console and the ⌘P panel both draw it — a person's own (their own rows), or
	// everything at the operator's door; never an admin's everyone's view.
	if owner, ok := boardOwner(req.Context(), p); ok {
		if b, err := s.buildBoard(owner, out, now); err == nil {
			// how many machines the person has (task PQ41): one ⇒ no machine names
			b.Machines = len(hosts)
			res["board"] = b
			res["etag"] = strings.TrimSuffix(res["etag"].(string), "\"") + "-b" + b.Digest + "-m" + strconv.Itoa(b.Machines) + "\""
		} else {
			log.Printf("fleet_sessions: the session list: %v", err)
		}
	}
	return res, nil
}

// boardOwner is whose records the list is built from: the person's own when the
// rows are cut to them, everyone's at the operator's door; ok=false otherwise.
func boardOwner(ctx context.Context, p fleetPrincipal) (string, bool) {
	if p.Person == "" {
		return "", true
	}
	if cutToSelf(ctx) {
		return p.Person, true
	}
	return "", false
}

// fleetSessionsETag is the validator of one fleet_sessions answer
// (claude-fleet#1481): a digest of what a reader of the list can see
// (fleetSessionsDigest), then the row count, how many rows are on a lost
// machine and, when any, the rows' pool tokens today (claude-fleet#3377) —
// those three are in the digest too, and stay beside it so a log line reads.
//
// It used to lead with the newest heartbeat's milliseconds, so every beat of
// every visible login moved it: a poller that sent it back never got a 304 and
// a long poll never held (BREAK-IT hubsess-validator-beats). A heartbeat that
// only says "still here" no longer moves it. A validator of the old form names
// no answer of this one, so a node that holds one is answered in full once.
func fleetSessionsETag(digest string, rows, lost int, tokens int64) string {
	if tokens > 0 {
		return fmt.Sprintf("\"s%s-%d-%d-%d\"", digest, rows, lost, tokens)
	}
	return fmt.Sprintf("\"s%s-%d-%d\"", digest, rows, lost)
}

// fleetSessionsUnseen are the worker fields no reader of the list draws: a
// session's memory readings (the node's park census, RBQG), which move on
// every beat of a working session. They still travel in the answer.
var fleetSessionsUnseen = map[string][]string{"park": {"rss_mb", "saved_mb"}}

// fleetSessionsDigest is what the validator says about the rows and the
// machine lines: every field of every session and machine as the answer
// carries it, EXCEPT what only says the node is still reporting —
//
//   - age_sec, always: it is the clock's, not the node's;
//   - observed_at of a row or machine that is heard (online · maintenance ·
//     disabled): no list draws it — the status word is what a reader sees, and
//     the word is in the digest. Once the machine is lost, when it was last
//     heard is what a reader is told about it (the machine line's `seen`), and
//     it no longer moves: it is covered;
//   - fleetSessionsUnseen.
//
// So the digest moves when a session appears, goes, changes state, words,
// title, placement or tokens, or a machine changes its status word or count —
// and stands while the nodes merely beat.
func fleetSessionsDigest(sessions []FleetSession, nodes []FleetNode, machines []string) string {
	h := sha256.New()
	enc := json.NewEncoder(h)
	heard := func(at time.Time, availability string) time.Time {
		if availability == "lost" {
			return at
		}
		return time.Time{}
	}
	for _, s := range sessions { // s is a copy: the answer's row is untouched
		s.ObservedAt, s.AgeSec = heard(s.ObservedAt, s.Availability), 0
		s.Worker = fleetSessionsSeen(s.Worker)
		_ = enc.Encode(s)
	}
	_ = enc.Encode(len(sessions))
	for _, n := range nodes {
		n.ObservedAt, n.AgeSec = heard(n.ObservedAt, n.Availability), 0
		_ = enc.Encode(n)
	}
	_ = enc.Encode(machines)
	return hex.EncodeToString(h.Sum(nil))[:16]
}

// fleetSessionsSeen is w without fleetSessionsUnseen — w itself when it
// carries none of them, a shallow copy otherwise.
func fleetSessionsSeen(w map[string]any) map[string]any {
	var out map[string]any
	for field, drop := range fleetSessionsUnseen {
		in, ok := w[field].(map[string]any)
		if !ok {
			continue
		}
		kept := make(map[string]any, len(in))
		for k, v := range in {
			if !hasString(drop, k) {
				kept[k] = v
			}
		}
		if len(kept) == len(in) {
			continue
		}
		if out == nil {
			out = make(map[string]any, len(w))
			for k, v := range w {
				out[k] = v
			}
		}
		out[field] = kept
	}
	if out == nil {
		return w
	}
	return out
}

// etagMatches reports whether an If-None-Match header names tag (or `*`).
func etagMatches(ifNoneMatch, tag string) bool {
	for _, c := range strings.Split(ifNoneMatch, ",") {
		c = strings.TrimSpace(c)
		if c == "*" || c == tag || strings.TrimPrefix(c, "W/") == tag {
			return true
		}
	}
	return false
}

// visibleFleet resolves one fleet id the caller may see, or NOT_FOUND —
// the same answer for "no such fleet" and "not yours", so a fleet's
// existence never leaks across principals.
func (s *Server) visibleFleet(p fleetPrincipal, fleetID string) (store.FleetRow, error) {
	if !fleetid.IsUUID(fleetID) {
		return store.FleetRow{}, fault("INVALID_ARGUMENT", "fleet_id must be a canonical UUID")
	}
	r, err := s.Store.Fleet(fleetID)
	if errors.Is(err, sql.ErrNoRows) || (err == nil && !p.sees(r.Hostname, r.OSUser)) {
		return store.FleetRow{}, fault("NOT_FOUND", "Fleet is not registered")
	}
	return r, err
}

// liveStatus asks a fleet's node for fleet_status and stores the answer.
func (s *Server) liveStatus(ctx context.Context, r store.FleetRow) (map[string]any, error) {
	res, machine, err := s.NodeRead(ctx, r.EndpointID, "fleet_status", map[string]any{"fleet_id": r.FleetID})
	if err != nil {
		return nil, err
	}
	if machine != "" && machine != r.MachineID {
		return nil, fault("IDENTITY_MISMATCH", "the node now answers as a different machine")
	}
	var st struct {
		State   string            `json:"state"`
		Workers []json.RawMessage `json:"workers"`
	}
	if err := json.Unmarshal(res, &st); err != nil {
		return nil, fault("PROTOCOL_ERROR", "malformed fleet_status from the node")
	}
	if st.Workers == nil {
		st.Workers = []json.RawMessage{}
	}
	raw, _ := json.Marshal(st.Workers)
	workers := consistentWorkers(r.FleetID, raw, s.setting(NativeHandoffKey), s.setting(NativeClaudeHandoffKey))
	now := time.Now()
	if err := s.Store.UpdateFleetWorkers(r.FleetID, st.State, len(st.Workers), string(workers), now); err != nil {
		log.Printf("fleet %s: store live status: %v", r.FleetID, err)
	}
	var out map[string]any
	_ = json.Unmarshal(res, &out)
	out["workers"] = json.RawMessage(workers)
	return out, nil
}

// FleetStatus is fleet_status: one fleet's windows. Asked of the node live
// when it can answer; otherwise the last heartbeat's list, with source and
// age saying so — a lost node's windows are reported as last seen, never as
// gone and never as idle.
func (s *Server) FleetStatus(req *http.Request, fleetID string) (map[string]any, error) {
	p, err := s.FleetPrincipal(req)
	if err != nil {
		return nil, err
	}
	ctx := req.Context()
	r, err := s.visibleFleet(p, fleetID)
	if err != nil {
		return nil, err
	}
	if !r.Present {
		return nil, fault("NOT_FOUND", "Fleet is no longer configured on its machine")
	}
	now := time.Now()
	avail := s.nodeAvailability(now)[r.EndpointID]
	if avail == "" {
		avail = "lost"
	}
	base := map[string]any{"fleet_id": r.FleetID, "machine_id": r.MachineID, "machine_name": r.Hostname,
		"os_user": r.OSUser, "name": r.Name, "availability": avail}
	if live, err := s.liveStatus(ctx, r); err == nil {
		for k, v := range live {
			base[k] = v
		}
		base["source"] = "live"
		return base, nil
	} else {
		base["live_error"] = errorObject(err)
	}
	base["state"] = r.State
	base["workers"] = json.RawMessage(r.WorkersJSON)
	base["observed_at"] = r.ObservedAt
	base["age_sec"] = now.Sub(r.ObservedAt).Seconds()
	base["source"] = "heartbeat"
	return base, nil
}

// ConfigGet is config_get: the fleet's remotely managed configuration and its
// revision. Live only — a revision is a promise about the file as it is now,
// and the heartbeat does not carry one.
func (s *Server) ConfigGet(req *http.Request, fleetID string) (json.RawMessage, error) {
	p, err := s.FleetPrincipal(req)
	if err != nil {
		return nil, err
	}
	ctx := req.Context()
	r, err := s.visibleFleet(p, fleetID)
	if err != nil {
		return nil, err
	}
	res, machine, err := s.NodeRead(ctx, r.EndpointID, "config_get", map[string]any{"fleet_id": r.FleetID})
	if err != nil {
		if errors.Is(err, ErrNodeOffline) {
			return nil, fault("UNAVAILABLE", "the fleet's machine is not connected")
		}
		return nil, err
	}
	if machine != "" && machine != r.MachineID {
		return nil, fault("IDENTITY_MISMATCH", "the node now answers as a different machine")
	}
	return res, nil
}

// OperationGet is operation_get: one journalled operation the caller made (an
// admin may read anyone's). A non-final one is reconciled with the node when
// it can be reached; when it cannot, it reads as unknown — never retried.
func (s *Server) OperationGet(req *http.Request, opID string) (map[string]any, error) {
	p, err := s.FleetPrincipal(req)
	if err != nil {
		return nil, err
	}
	ctx := req.Context()
	if !fleetid.IsUUID(opID) {
		return nil, fault("INVALID_ARGUMENT", "operation_id must be a canonical UUID")
	}
	o, err := s.Store.FleetOperation(opID)
	if errors.Is(err, sql.ErrNoRows) || (err == nil && !p.All() && o.Actor != p.Actor) {
		return nil, fault("NOT_FOUND", "Unknown operation for this caller")
	}
	if err != nil {
		return nil, err
	}
	if st := settleRefusedStart(o.Action, o.Status, o.Result); st != o.Status {
		// A refusal journalled as unknown settles here, node or no node
		// (claude-fleet#4864).
		if err := s.Store.UpdateFleetOperation(o.ID, st, o.Result, time.Now()); err != nil {
			return nil, err
		}
		if o, err = s.Store.FleetOperation(o.ID); err != nil {
			return nil, err
		}
		s.progressOp(o)
	}
	var reconcileErr error
	if !store.FleetOperationTerminal(o.Status) {
		reconcileErr = s.reconcileOperation(ctx, &o)
		if reconcileErr != nil {
			// Cancellation can commit while an offline node read is pending.
			// Its durable result wins over that read's transport error.
			if latest, err := s.Store.FleetOperation(o.ID); err == nil && store.FleetOperationTerminal(latest.Status) {
				o, reconcileErr = latest, nil
			}
		}
	}
	out := operationView(o)
	if reconcileErr != nil {
		out["status"] = "unknown"
		out["reconciliation_error"] = errorObject(reconcileErr)
	}
	return out, nil
}

func (s *Server) reconcileOperation(ctx context.Context, o *store.FleetOperation) error {
	r, err := s.Store.Fleet(o.FleetID)
	if err != nil {
		return fault("NOT_FOUND", "the operation's fleet is not registered")
	}
	res, _, err := s.NodeRead(ctx, r.EndpointID, "operation_get", map[string]any{"operation_id": o.ID})
	var nf *FleetFault
	if errors.As(err, &nf) && nf.Code == "NOT_FOUND" && time.Since(o.Created) > orphanOpGrace && !controlledExecutionRequest(o.Request) {
		// The node that answers for the fleet says it never accepted this
		// operation: it never ran there and never will (claude-fleet#4864).
		// Past the grace, so a write still in flight is not cut short.
		b, _ := json.Marshal(map[string]any{"error": map[string]string{"code": "NOT_ACCEPTED",
			"message": "the node has no record of this operation; it never ran there (" + nf.Message + ")"}})
		now := time.Now()
		if err := s.Store.ReconcileFleetOperation(*o, "failed", string(b), now); err != nil {
			return err
		}
		if *o, err = s.Store.FleetOperation(o.ID); err != nil {
			return err
		}
		s.progressOp(*o)
		return nil
	}
	if err != nil {
		return err
	}
	var remote struct {
		OperationID string          `json:"operation_id"`
		FleetID     string          `json:"fleet_id"`
		Action      string          `json:"action"`
		Status      string          `json:"status"`
		Result      json.RawMessage `json:"result"`
	}
	if json.Unmarshal(res, &remote) != nil || remote.OperationID != o.ID || remote.FleetID != o.FleetID || remote.Action != o.Action {
		return fault("PROTOCOL_ERROR", "remote operation identity does not match")
	}
	switch remote.Status {
	case "accepted", "running", "succeeded", "failed", "unknown":
	default:
		return fault("PROTOCOL_ERROR", "remote operation status is not one this hub knows")
	}
	remote.Status = settleRefusedStart(o.Action, remote.Status, string(remote.Result))
	now := time.Now()
	if err := s.Store.ReconcileFleetOperation(*o, remote.Status, string(remote.Result), now); err != nil {
		return err
	}
	previous := o.Status
	if *o, err = s.Store.FleetOperation(o.ID); err != nil {
		return err
	}
	changed := previous != o.Status
	if settled, err := s.settleNeverAppeared(o, now); err != nil {
		return err
	} else if settled {
		changed = true
	}
	if changed {
		s.progressOp(*o) // the asking parent's stream (claude-fleet#1648)
	}
	return nil
}

// settleNeverAppeared: an online node's UNKNOWN_OUTCOME for a worker_start
// whose worker the hub can name ends failed once the hub's own books show that
// worker never appeared — store.SettleNeverAppearedStart re-reads them in the
// write (claude-fleet#4932). o is updated when it settles.
func (s *Server) settleNeverAppeared(o *store.FleetOperation, now time.Time) (bool, error) {
	if controlledExecutionRequest(o.Request) || o.Action != "worker_start" || o.Status != "unknown" || time.Since(o.Created) < neverAppearedGrace {
		return false, nil
	}
	var res struct {
		Error struct {
			Code    string `json:"code"`
			Message string `json:"message"`
		} `json:"error"`
	}
	if json.Unmarshal([]byte(o.Result), &res) != nil || res.Error.Code != control.CodeUnknownOutcome {
		return false, nil
	}
	w := startWorkerOf(o.Request, res.Error.Message)
	prior := json.RawMessage(o.Result)
	evidence := func(seen string) string {
		b, _ := json.Marshal(map[string]any{"error": map[string]any{"code": "WORKER_NEVER_APPEARED",
			"message": "settled: worker never appeared — the node answered UNKNOWN_OUTCOME and, past " +
				neverAppearedGrace.String() + ", the hub found no inventory row, lease or open local start for it (" + seen + ")",
			"issue": w.Issue, "repo": w.Repo, "identity": w.Identity, "prior_status": o.Status, "prior_result": prior}})
		return string(b)
	}
	ok, why, err := s.Store.SettleNeverAppearedStart(o.ID, w, neverAppearedGrace, evidence, now)
	if err != nil || !ok {
		if why != "" {
			log.Printf("fleet: worker_start %s stays unknown: %s", o.ID, why)
		}
		return false, err
	}
	fresh, err := s.Store.FleetOperation(o.ID)
	if err != nil {
		return false, err
	}
	*o = fresh
	return true, nil
}

// startWorkerOf names the worker a worker_start would have opened: its issue
// (and repo) from the journalled request, else the window identity the node's
// message names (`fid:<uuid>`).
func startWorkerOf(request, message string) store.StartWorker {
	var req struct {
		Params struct {
			Issue json.Number `json:"issue"`
			Repo  string      `json:"repo"`
		} `json:"params"`
	}
	var w store.StartWorker
	if json.Unmarshal([]byte(request), &req) == nil {
		if n, err := req.Params.Issue.Int64(); err == nil && n > 0 && n <= math.MaxInt32 {
			w.Issue, w.Repo = int(n), req.Params.Repo
		}
	}
	if m := fidInMessage.FindStringSubmatch(message); m != nil && fleetid.IsUUID(m[1]) {
		w.Identity = m[1]
	}
	return w
}

var fidInMessage = regexp.MustCompile(`fid:([0-9a-f-]{36})`)

// neverAppearedGrace: how old an UNKNOWN_OUTCOME worker_start must be, and how
// long after it its fleet's inventory must have been read, before the hub
// settles it as never appeared.
var neverAppearedGrace = time.Hour

// orphanOpGrace: how old an operation must be before a node's NOT_FOUND
// settles it failed — well past any write's wait for the node's journal.
var orphanOpGrace = 10 * time.Minute

func operationView(o store.FleetOperation) map[string]any {
	var result any
	if o.Result != "" {
		result = json.RawMessage(o.Result)
	}
	out := map[string]any{"operation_id": o.ID, "fleet_id": o.FleetID, "action": o.Action,
		"status": o.Status, "created_at": o.Created, "updated_at": o.Updated, "result": result}
	if o.Placement != "" {
		// Where a placed worker_start went, and why (claude-fleet#1410).
		out["placement"] = json.RawMessage(o.Placement)
	}
	return out
}

func errorObject(err error) map[string]string {
	var f *FleetFault
	if errors.As(err, &f) {
		return map[string]string{"code": f.Code, "message": f.Message}
	}
	if errors.Is(err, ErrNodeOffline) {
		return map[string]string{"code": "UNAVAILABLE", "message": err.Error()}
	}
	if errors.Is(err, control.ErrIncompatible) {
		return map[string]string{"code": control.CodeProtoMismatch, "message": err.Error()}
	}
	return map[string]string{"code": "INTERNAL", "message": err.Error()}
}

// CallFleetTool runs one fleet tool by name — the one door both MCP and HTTP
// go through, so the audit row is written exactly once per call whichever way
// it came in.
func (s *Server) CallFleetTool(req *http.Request, tool string, args map[string]any) (out any, err error) {
	if args == nil {
		args = map[string]any{}
	}
	fleetID, _ := args["fleet_id"].(string)
	if wid, ok := args["worker_id"].(string); ok && fleetID == "" {
		// A lifecycle tool names a worker; its fleet half is what is audited.
		fleetID, _, _ = fleetid.ParseWorkerID(wid)
	}
	if tool == "service_control" {
		// No fleet: the audit names the entry it acted on (claude-fleet#2527).
		m, _ := args["machine"].(string)
		l, _ := args["login"].(string)
		n, _ := args["name"].(string)
		a, _ := args["action"].(string)
		fleetID = "service:" + m + "/" + l + "/" + n + " " + a
	}
	if tool == "session_archive" {
		id, _ := args["id"].(string)
		fleetID = "session:" + id
	}
	opID := ""
	defer func() {
		if m, ok := out.(map[string]any); ok && opID == "" {
			opID, _ = m["operation_id"].(string)
			if fleetID == "" {
				fleetID, _ = m["fleet_id"].(string)
			}
		}
		outcome := "OK"
		if err != nil {
			outcome = errorObject(err)["code"]
		}
		actor := "operator"
		if p, perr := s.FleetPrincipal(req); perr == nil {
			actor = p.Actor
		}
		if aerr := s.Store.FleetAudit(actor, tool, fleetID, outcome, opID, time.Now()); aerr != nil {
			log.Printf("fleet audit: %v", aerr)
		}
	}()
	// Every caller needs fleet:read, whatever else it does (the Python
	// grant model's first check).
	if p, perr := s.FleetPrincipal(req); perr != nil {
		return nil, perr
	} else if err := s.authorize(p, "fleet:read", ""); err != nil {
		return nil, err
	}
	switch tool {
	case "session_archive":
		return s.archiveSession(req, args)
	case "fleet_list":
		refresh, _ := args["refresh"].(bool)
		return s.FleetList(req, refresh)
	case "fleet_sessions":
		return s.fleetSessionsWait(req, fleetSessionsWaitArg(args["wait"]))
	case "fleet_status":
		return s.FleetStatus(req, fleetID)
	case "config_get":
		return s.ConfigGet(req, fleetID)
	case "operation_get":
		opID, _ = args["operation_id"].(string)
		return s.OperationGet(req, opID)
	case "fleet_alerts":
		// Node-lost / lease-conflict alerts (claude-fleet#1630).
		return s.FleetAlerts(req)
	}
	if fleetWriteTools[tool] || fleetGHReads[tool] {
		p, err := s.FleetPrincipal(req)
		if err != nil {
			return nil, err
		}
		if fleetGHReads[tool] {
			return s.GHRead(req.Context(), p, tool, args)
		}
		return s.SubmitWrite(req.Context(), p, tool, args)
	}
	return nil, fault("INVALID_ARGUMENT", "Unknown Fleet tool")
}

// FleetTools lists every tool CallFleetTool serves: the reads of
// claude-fleet#1409, then the GitHub reads and the journalled writes of
// claude-fleet#1410.
var FleetTools = []string{"fleet_list", "fleet_sessions", "fleet_status", "config_get", "operation_get",
	"gh_issue_view", "gh_pr_view", "gh_pr_checks",
	"worker_start", "worker_message", "worker_stop", "worker_resume", "worker_answer", "worker_reap", "worker_switch", "worker_rename", "worker_reap_policy",
	"session_archive", "worker_pin", "worker_transfer", "config_set", "gh_comment", "service_control"}

// handleFleet serves /v1/fleet/<tool>: a read as GET with query arguments
// (?fleet_id=…&operation_id=…&refresh=1&number=…&repo=…&fields=…), or any tool
// as POST with a JSON object body. A write is POST only, and the body must be
// sent as application/json — a type no cross-site form can send without a
// preflight, so a signed-in person's cookie cannot be ridden into a write.
func (s *Server) handleFleet(w http.ResponseWriter, r *http.Request) {
	tool := r.URL.Path[len("/v1/fleet/"):]
	args := map[string]any{}
	switch r.Method {
	case http.MethodPost:
		if ct := r.Header.Get("Content-Type"); !strings.HasPrefix(ct, "application/json") {
			httpError(w, http.StatusUnsupportedMediaType, "send the tool's arguments as application/json")
			return
		}
		dec := json.NewDecoder(http.MaxBytesReader(w, r.Body, 64<<10))
		dec.UseNumber()
		if err := dec.Decode(&args); err != nil || args == nil {
			httpError(w, http.StatusBadRequest, "the body must be one JSON object of tool arguments")
			return
		}
		if tool == "session_archive" && dec.Decode(new(any)) != io.EOF {
			httpError(w, http.StatusBadRequest, "one JSON object required")
			return
		}
	case http.MethodGet:
		if fleetWriteTools[tool] {
			w.Header().Set("Allow", "POST")
			httpError(w, http.StatusMethodNotAllowed, tool+" is a write: POST it")
			return
		}
		q := r.URL.Query()
		for _, k := range []string{"fleet_id", "operation_id", "repo", "fields"} {
			if v := q.Get(k); v != "" {
				args[k] = v
			}
		}
		if v := q.Get("number"); v != "" {
			args["number"] = json.Number(v)
		}
		if b, err := strconv.ParseBool(q.Get("refresh")); err == nil {
			args["refresh"] = b
		}
	default:
		w.Header().Set("Allow", "GET, POST")
		httpError(w, http.StatusMethodNotAllowed, "GET or POST")
		return
	}
	out, err := s.CallFleetTool(r, tool, args)
	writeFleetResult(w, r, out, err)
}

// writeFleetResult writes one fleet tool's answer the way /v1/fleet/<tool>
// always has: the result as 200, a fault as its HTTP status.
func writeFleetResult(w http.ResponseWriter, r *http.Request, out any, err error) {
	w.Header().Set("Cache-Control", "no-store")
	// A read that carries its own validator (fleet_sessions, #1481) answers
	// a matching If-None-Match with 304 and no body — whichever way it was
	// asked: the viewer token's GET, or the certificate's POST (#1475), whose
	// body is a credential, not a change.
	if m, _ := out.(map[string]any); err == nil && m != nil {
		tag, _ := m["etag"].(string)
		if tag != "" {
			w.Header().Set("ETag", tag)
			if etagMatches(r.Header.Get("If-None-Match"), tag) {
				w.WriteHeader(http.StatusNotModified)
				return
			}
		}
	}
	if err != nil {
		e := errorObject(err)
		status := map[string]int{"INVALID_ARGUMENT": 400, "NOT_FOUND": 404, "FORBIDDEN": 403,
			"UNAVAILABLE": 503, "TIMEOUT": 504, control.CodeProtoMismatch: 409,
			"IDEMPOTENCY_CONFLICT": 409, "AT_CAPACITY": 429, codeQueued: 429, "NO_ELIGIBLE_NODE": 503, "INVALID_STATE": 409}[e["code"]]
		if status == 0 {
			status = http.StatusBadGateway
			if e["code"] == "INTERNAL" {
				status = http.StatusInternalServerError
			}
		}
		writeJSON(w, status, map[string]any{"error": e})
		return
	}
	writeJSON(w, http.StatusOK, out)
}
