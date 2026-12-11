package api

import (
	"encoding/json"
	"errors"
	"io"
	"log"
	"net/http"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// Lending the Codex pool to another hub (claude-fleet#5846).
//
//	POST /v1/svc/credentials   creds:lease   {accounts?, upstream_rejected?} → a node lease's answer
//
// A Codex refresh token rotates on use, so only ONE hub may hold it. This hub
// keeps it and refreshes; another hub (the internal hub on the Mac mini)
// borrows the short-lived access through a service principal of its own and
// hands it to its machines as a hub-managed lease (credvault/upstream.go).
//
// What may be borrowed is the service's subscription allowlist
// (fleet.cred_allow.user.svc:<name>, claude-fleet#4085): unset = nothing.
// Only shared-pool Codex rows are ever answered — never a person's own, never
// Claude, GitHub or DeepSeek — and never a refresh token. A row the allowlist
// leaves out comes back in `withdrawn`, so the borrower drops its copy. A
// pause (pool.paused.<account>) travels as `paused`. upstream_rejected names
// refused access tokens by fingerprint, as a node's lease does (#2007): the
// cached access is dropped and the next lease refreshes. Every answer is a
// credential audit row naming the service.

// SvcCredentialsPath is the route (the borrower's credgate.UpstreamCredentialsPath).
const SvcCredentialsPath = credgate.UpstreamCredentialsPath

func (s *Server) handleSvcCredentials(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		httpError(w, http.StatusMethodNotAllowed, "POST only")
		return
	}
	p, _, _ := SvcCallerOf(r.Context())
	if s.vaultOff(w) || s.vaultLocked(w) {
		return
	}
	var body credgate.UpstreamLeaseRequest
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 64<<10)).Decode(&body); err != nil && !errors.Is(err, io.EOF) {
		httpError(w, http.StatusBadRequest, "malformed request: "+err.Error())
		return
	}
	want := map[string]bool{}
	for _, a := range body.Accounts {
		want[a] = true
	}
	pol, err := s.credPolicyFor("", p.ID)
	if err != nil {
		httpError(w, http.StatusInternalServerError, err.Error())
		return
	}
	// the pool's rows, the lease and the audit are the core's (Core): embedded
	// the very store calls this file made before; with the core on its own the
	// core lends from its vault and refreshes there — the hub only judged the
	// service and its allowlist (svc:<name>'s cred_allow, the pauses)
	pool, err := s.cred().ListSources(store.PoolPrincipal)
	if err != nil {
		svcCoreError(w, err) // a core that did not answer: 503, else 500 as before
		return
	}
	settings, err := s.Store.FleetSettings()
	if err != nil {
		httpError(w, http.StatusInternalServerError, err.Error())
		return
	}
	paused := map[string]bool{}
	for _, a := range pausedAccounts(settings) {
		paused[a] = true
	}
	resp := NodeCredentialsResponse{PrincipalID: p.ID, IssuedAt: time.Now().UTC(), Credentials: []NodeCredential{}}
	var lend []store.Credential
	for _, c := range pool {
		if c.Provider != credgate.Codex || (len(want) > 0 && !want[c.Account]) {
			continue
		}
		if _, why := s.credVerdict(c, pol); why != "" {
			resp.Withdrawn = append(resp.Withdrawn, NodeCredential{Provider: c.Provider, Account: c.Account, Kind: c.Kind, Pool: true, Error: why})
			continue
		}
		lend = append(lend, c)
	}
	for _, rj := range body.UpstreamRejected {
		for _, c := range lend {
			if c.Provider != rj.Provider || c.Account != rj.Account {
				continue
			}
			if _, err := s.cred().RejectUpstream(c.PrincipalID, c.Provider, c.Account, rj.Fingerprint, rj.Error, p.ID); err != nil {
				log.Printf("svc credentials: upstream rejection of %s/%s from %s: %v", c.Provider, c.Account, p.ID, err)
			}
		}
	}
	for _, c := range lend {
		nc := NodeCredential{Provider: c.Provider, Account: c.Account, Kind: c.Kind, Pool: true, Paused: paused[c.Account]}
		audit := store.CredAudit{PrincipalID: p.ID, Provider: c.Provider, Account: c.Account, Detail: "pool · lent to " + p.ID}
		acc, err := s.cred().Lease(r.Context(), c.PrincipalID, c.Provider, c.Account)
		if s.CredRemote != nil && errors.Is(err, credgate.ErrUnavailable) {
			// the core stopped answering mid-way: the whole answer is «try
			// again» (503), not a row that failed (embedded never says this)
			svcCoreError(w, err)
			return
		}
		if err != nil {
			nc.Error = err.Error()
			if errors.Is(err, credgate.ErrReauthRequired) {
				nc.State = CredStateReauth
			}
			audit.Action, audit.Detail = store.CredDeny, "pool · lend to "+p.ID+" failed: "+err.Error()
		} else {
			a := acc
			nc.Access, nc.ExpiresAt = &a, acc.ExpiresAt
			audit.Action, audit.ExpiresAt = store.CredIssue, acc.ExpiresAt
		}
		if err := s.cred().Audit(audit); err != nil {
			log.Printf("svc credentials: audit %s for %s: %v", audit.Action, p.ID, err)
		}
		resp.Credentials = append(resp.Credentials, nc)
	}
	w.Header().Set("Cache-Control", "no-store")
	writeJSON(w, http.StatusOK, resp)
}
