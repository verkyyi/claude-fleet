package api

import (
	"bytes"
	"context"
	"encoding/json"
	"log"
	"net/http"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/shared/control"
)

// A changed credential, pushed (claude-fleet#3744).
//
// A node leased on its own clock — up to six hours apart — and kept every
// account its last lease wrote. So a pool subscription the operator deleted
// stayed on every machine, the proxy went on picking it, and a session bound
// to it got the upstream's 401 («OAuth token revoked · Please run /login»).
// Now the moment what a node may lease changes — a credential stored or
// deleted, a pool account paused or resumed, a revocation made or lifted —
// every connection whose hello listed CapCreds hears TypeCreds and leases at
// once; that lease's answer is the whole truth, and the node removes what it no
// longer lists. Nothing is remembered per connection: a push it misses is the
// next lease on its own clock. No capability → nothing sent, byte for byte.
//
// With two replicas each holds only its own links, so the replica that took
// the change wakes its links and hands the push to every other replica up
// (CredsFanoutPath), which wakes its own — the way a live report is handed
// on (replica_state.go). Without that, a machine linked to the other replica
// heard a fleet.cred_route.<machine> change only when it reconnected or
// rechecked. A replica that misses the hand-off costs what a missed push always
// cost: the node's next lease on its own clock. A single hub sends nothing on.

// CredsFanoutPath is the in-cluster route a credential push is handed on.
const CredsFanoutPath = "/internal/v1/creds-push"

// BroadcastCreds wakes every connection that leases on TypeCreds, on every
// replica up; why is for the node's log only (never a secret, never an
// account name).
func (s *Server) BroadcastCreds(why string) {
	s.broadcastCredsHere(why)
	s.fanoutCreds(why)
}

// broadcastCredsHere wakes this replica's own links that lease on TypeCreds.
func (s *Server) broadcastCredsHere(why string) {
	msg, err := control.New(control.TypeCreds, control.Creds{Why: why})
	if err != nil {
		return
	}
	s.nodes.each(func(id string, c *nodeConn) {
		if !c.canCreds {
			return
		}
		go func(id string, c *nodeConn) {
			wctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
			defer cancel()
			if s.nodes.get(id) != c {
				return
			}
			_ = s.SendNodeWrite(wctx, id, msg)
		}(id, c)
	})
}

// kickCredsFor wakes the lease of every login principal holds, on whichever
// replica holds its link (task GXR5). A spare's node leased while the spare sat
// idle and was denied everything; claiming it for a person, or writing that
// person's list, changed what the login may lease — and the node only heard on
// its 15-minute recheck, so a new member's first line got the proxy's 403
// 「this login holds no claude account」. Now it leases at once.
func (s *Server) kickCredsFor(principal, why string) {
	if s.Store == nil || principal == "" {
		return
	}
	accts, err := s.Store.FleetAccounts(principal)
	if err != nil {
		log.Printf("fleet: wake the leases of %s: %v", principal, err)
		return
	}
	for _, a := range accts {
		if a.Hostname != "" && a.Login != "" {
			s.kickCredsLogin(a.Hostname, a.Login, why)
		}
	}
}

// kickCredsLogin sends TypeCreds to login's own link on host: this replica's,
// else another's. No link, or one without CapCreds ⇒ its own recheck, as before.
func (s *Server) kickCredsLogin(host, login, why string) {
	msg, err := control.New(control.TypeCreds, control.Creds{Why: why})
	if err != nil {
		return
	}
	go func() {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		if id, _, err := s.loginRelayNode(host, login, func(c *nodeConn) bool { return c.canCreds }, "NO_CREDS", "a credential push"); err == nil {
			_ = s.SendNodeWrite(ctx, id, msg)
			return
		}
		if peer, ok := s.peerLoginLink(host, login, control.CapCreds); ok {
			if msg.Proto == 0 {
				msg.Proto = control.Proto
			}
			_ = s.forwardSend(ctx, peer, msg)
		}
	}()
}

// credsFanout is one credential push handed to the other replicas.
type credsFanout struct {
	Why string `json:"why"`
}

// fanoutCreds hands a push this replica just made to every other replica up.
// In the background: the write that caused it never waits on a peer.
func (s *Server) fanoutCreds(why string) {
	if s.Replica == nil {
		return
	}
	body, err := json.Marshal(credsFanout{Why: why})
	if err != nil {
		return
	}
	for _, peer := range s.replicasUp(time.Now()) {
		if peer.Name == s.Replica.Name {
			continue
		}
		peer := peer
		s.credsFanned.Add(1)
		go func() {
			ctx, cancel := context.WithTimeout(context.Background(), nodeRouteMargin)
			defer cancel()
			req, err := http.NewRequestWithContext(ctx, http.MethodPost, peer.URL+CredsFanoutPath, bytes.NewReader(body))
			if err != nil {
				return
			}
			req.Header.Set("Content-Type", "application/json")
			req.Header.Set(replicaTokenHeader, s.Replica.Token)
			resp, err := s.Replica.client().Do(req)
			if err != nil {
				// That replica's links lease on their own clock instead.
				log.Printf("fleet: hand a credential push (%s) to replica %s: %v", why, peer.Name, err)
				return
			}
			resp.Body.Close()
		}()
	}
}

// handleCredsFanout wakes this replica's links for a push another replica
// made. It never hands the push on again.
func (s *Server) handleCredsFanout(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		httpError(w, http.StatusMethodNotAllowed, "POST only")
		return
	}
	if !s.replicaAuthed(w, r) {
		return
	}
	var f credsFanout
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 4096)).Decode(&f); err != nil {
		httpError(w, http.StatusBadRequest, "malformed credential push: "+err.Error())
		return
	}
	s.broadcastCredsHere(f.Why)
	writeJSON(w, http.StatusOK, map[string]any{"accepted": true})
}
