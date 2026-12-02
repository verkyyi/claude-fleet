package api

import (
	"errors"
	"net/http"
	"sort"
	"strings"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// The person's other logins, for the standing connections (claude-fleet#3482).
//
// fleet-peerlink.py keeps one ssh master from each login to every OTHER login
// of the same person — the same rule /v1/node/peer-cert signs by
// (peerSameOwner): the owner's active logins on the other machines, or, for a
// login no person owns, the unowned logins of the same name. It used to dial
// a machine by its bare name, which only a tailnet resolves; a machine with
// only its entry port (a cluster machine outside the tailnet) was never
// reached. So the answer carries every way in — the machine's routes as
// `fleet connect` sees them, the entry port the hub reached included
// (withEntryReach) — and the keeper picks. A login whose endpoint is a
// client (claude-fleet#4886) is never listed: a terminal hosts no session.

// PeerLogin is one login of the caller's person on another machine.
type PeerLogin struct {
	Hostname string       `json:"hostname"` // the roster's hostname
	Alias    string       `json:"alias,omitempty"`
	Login    string       `json:"login"`
	Routes   []FleetRoute `json:"routes"`
	// LastSeen is the login's newest heartbeat ("" when it never beat).
	LastSeen string `json:"last_seen,omitempty"`
}

// PeerAccount is one (machine, login) of the caller's person as the hub's
// account table holds it (claude-fleet BREAK-IT peer-login-not-from-accounts).
type PeerAccount struct {
	Hostname string `json:"hostname"` // the account row's hostname
	Alias    string `json:"alias,omitempty"`
	Login    string `json:"login"`
}

// PeersResponse is the body of GET /v1/node/peers.
type PeersResponse struct {
	Hostname string      `json:"hostname"` // the caller's own machine
	Login    string      `json:"login"`
	Peers    []PeerLogin `json:"peers"`
	// Accounts is the ONE answer to "this person's login on machine M"
	// (fleet-peerlink.py person_login): every active account row of the
	// caller's person — every machine, the caller's own included, whether or
	// not a session or a live node is there. A login no person owns gets the
	// rule /v1/node/peer-cert signs by instead: the same login name on every
	// active node no person owns. Read fresh from the store on every ask.
	Accounts []PeerAccount `json:"accounts"`
}

// handleNodePeers serves GET /v1/node/peers, authenticated by the calling
// node's enrollment token: the same person's active logins on other machines.
func (s *Server) handleNodePeers(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		w.Header().Set("Allow", "GET")
		httpError(w, http.StatusMethodNotAllowed, "GET")
		return
	}
	ep, ok := s.nodeEndpoint(w, r)
	if !ok {
		return
	}
	w.Header().Set("Cache-Control", "no-store")
	srcHost, srcUser := s.peerSelf(ep)
	owner, err := s.principalOnNode(ep.ID, srcHost, srcUser)
	if err != nil && !errors.Is(err, store.ErrNoPrincipal) {
		httpError(w, http.StatusInternalServerError, err.Error())
		return
	}
	rows, err := s.Store.Nodes()
	if err != nil {
		httpError(w, http.StatusInternalServerError, err.Error())
		return
	}
	live, err := s.Store.ListEndpoints("")
	if err != nil {
		httpError(w, http.StatusInternalServerError, err.Error())
		return
	}
	active := map[string]bool{}
	for _, e := range live {
		active[e.ID] = true
	}
	now := time.Now()
	machines := map[string]FleetMachine{}
	for _, m := range s.fleetMachines() {
		machines[strings.ToLower(m.Hostname)] = m
	}
	out := PeersResponse{Hostname: srcHost, Login: srcUser, Peers: []PeerLogin{}}
	seen := map[[2]string]bool{}
	picked := map[string]*store.Node{}
	for i := range rows {
		n := &rows[i]
		if !active[n.EndpointID] || n.OSUser == "" || n.Hostname == "" || sameMachine(n.Hostname, srcHost) {
			continue
		}
		k := [2]string{strings.ToLower(n.Hostname), n.OSUser}
		if seen[k] {
			continue
		}
		mine, err := s.peerSameOwner(owner, srcUser, n)
		if err != nil {
			httpError(w, http.StatusInternalServerError, err.Error())
			return
		}
		if !mine {
			continue
		}
		// Only the login a peer certificate for that machine is signed for
		// (peerLoginOn): a second login of the same person there would be
		// dialled with the first one's certificate and refused every beat.
		if _, done := picked[n.Hostname]; !done {
			hit, err := peerLoginOn(rows, active, n.Hostname, func(x *store.Node) (bool, error) { return s.peerSameOwner(owner, srcUser, x) })
			if err != nil {
				httpError(w, http.StatusInternalServerError, err.Error())
				return
			}
			picked[n.Hostname] = hit
		}
		if hit := picked[n.Hostname]; hit == nil || hit.EndpointID != n.EndpointID || hit.OSUser != n.OSUser {
			continue
		}
		// A client is a person's terminal and runs no session
		// (claude-fleet#4886): nothing there to look at, so it is no peer —
		// dialling it only fails, every beat. Untyped stays listed.
		if s.endpointRole(n.EndpointID) == store.NodeRoleClient {
			continue
		}
		seen[k] = true
		p := PeerLogin{Hostname: n.Hostname, Login: n.OSUser, Routes: []FleetRoute{}}
		if m, ok := machines[strings.ToLower(n.Hostname)]; ok {
			m = s.withEntryReach(m, now)
			p.Alias = m.Alias
			p.Routes = append(p.Routes, m.Routes...)
		}
		if n.LastHeartbeat != nil {
			p.LastSeen = n.LastHeartbeat.UTC().Format(time.RFC3339)
		}
		out.Peers = append(out.Peers, p)
	}
	accts, err := s.peerAccounts(owner, srcUser, rows, active, machines)
	if err != nil {
		httpError(w, http.StatusInternalServerError, err.Error())
		return
	}
	out.Accounts = accts
	sort.SliceStable(out.Peers, func(i, j int) bool {
		if out.Peers[i].Hostname != out.Peers[j].Hostname {
			return out.Peers[i].Hostname < out.Peers[j].Hostname
		}
		return out.Peers[i].Login < out.Peers[j].Login
	})
	writeJSON(w, http.StatusOK, out)
}

// peerAccounts is the caller's person's (machine, login) rows — the account
// table's active rows for an owned login; for a login no person owns, the same
// name on every active node no person owns (peerSameOwner's rule), its own
// machine included. Sorted by hostname, then login; never nil.
func (s *Server) peerAccounts(owner, srcUser string, rows []store.Node, active map[string]bool,
	machines map[string]FleetMachine) ([]PeerAccount, error) {
	out := []PeerAccount{}
	seen := map[[2]string]bool{}
	add := func(host, login string) {
		k := [2]string{strings.ToLower(host), login}
		if host == "" || login == "" || seen[k] {
			return
		}
		seen[k] = true
		a := PeerAccount{Hostname: host, Login: login}
		if m, ok := machines[strings.ToLower(host)]; ok {
			a.Alias = m.Alias
		}
		out = append(out, a)
	}
	if owner != "" {
		all, err := s.Store.FleetAccounts(owner)
		if err != nil {
			return nil, err
		}
		for _, a := range all {
			if a.State == store.AccountActive {
				add(a.Hostname, a.Login)
			}
		}
	} else {
		for i := range rows {
			n := &rows[i]
			if !active[n.EndpointID] || n.OSUser != srcUser {
				continue
			}
			mine, err := s.peerSameOwner("", srcUser, n)
			if err != nil {
				return nil, err
			}
			if mine {
				add(n.Hostname, n.OSUser)
			}
		}
	}
	sort.SliceStable(out, func(i, j int) bool {
		if out[i].Hostname != out[j].Hostname {
			return out[i].Hostname < out[j].Hostname
		}
		return out[i].Login < out[j].Login
	})
	return out, nil
}
