package api

import (
	"net/http"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/credproxy"
)

// The hub half of the cluster credential proxy (claude-fleet#1973, EPIC #1967
// C6). `ccquota credproxy` runs beside the hub as its own Deployment: it takes
// a session's pass (fcp-h1., C2) and sends the request on with the real
// credential. It holds no database and no vault key — the hub is the only
// writer of a SQLite file and runs one replica — so it asks the hub ONE
// question per pass, and caches the answer:
//
//	POST /v1/fleet/credproxy/resolve   Bearer CCQUOTA_FLEET_CREDPROXY_TOKEN
//	     {cred, provider} → {valid, reason?, id, principal, worker_id, machine,
//	                         exp, provider, owner, account, bind_rev,
//	                         access_token, account_id, expires_at}
//
// valid=false is the hub's verdict (forged / expired / revoked / another
// provider) and always a 200: a non-200 means the hub could not answer, which
// the proxy rides out on its cache. The access token is the vault's lease
// read (Vault.Lease — the cached short-lived half, refreshed by the hub when
// it runs low); nothing else stores it.
//
// The account is the session's binding (store.SessionBind, by worker_id): the
// first resolve picks one — the person's own account for the provider, else a
// shared-pool one — and keeps it; a rebind changes it:
//
//	PUT /v1/fleet/session-cred/bind    {worker_id, provider, account, owner?}
//	GET /v1/fleet/session-cred/bind?worker_id=…
//
// by the operator, or by the node that issued the session a live pass. The
// proxy sees a rebind on its next resolve (its cache is ≤ 30 s).
//
// No CCQUOTA_FLEET_CREDPROXY_TOKEN = resolve answers 503 credproxy_off and
// nothing else changes.

// CredProxyOff is resolve's refusal when the hub has no credproxy token.
const CredProxyOff = "credproxy_off"

// CredProxyResolvePath is the route the proxy asks.
const CredProxyResolvePath = "/v1/fleet/credproxy/resolve"

// CredProxyResolve is resolve's answer (credgate.CredProxyResolve).
type CredProxyResolve = credgate.CredProxyResolve

// handleCredProxyResolve answers the cluster credential proxy. The decision
// is the core's (credgate Resolve, P1 ③a); the hub checks the proxy's
// bearer, the body, and that passes and the vault are on.
func (s *Server) handleCredProxyResolve(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	if r.Method != http.MethodPost {
		httpError(w, http.StatusMethodNotAllowed, "POST {cred, provider}")
		return
	}
	if s.CredProxyToken == "" {
		sessionCredRefuse(w, http.StatusServiceUnavailable, CredProxyOff,
			"the cluster credential proxy is off on this hub (no CCQUOTA_FLEET_CREDPROXY_TOKEN)")
		return
	}
	if !constantTimeEqual(bearer(r), s.CredProxyToken) {
		sessionCredRefuse(w, http.StatusUnauthorized, "unauthenticated", "the credential proxy's token is required")
		return
	}
	var req credproxy.ResolveRequest
	// a Codex route carries up to credproxy.MaxCodexReferences references
	if err := readOptionalJSONMax(r, &req, credproxy.ResolveBodyMax); err != nil || req.Cred == "" || !hasString(sessionCredProviders, req.Provider) {
		sessionCredRefuse(w, http.StatusBadRequest, "invalid_argument",
			"body must be {\"cred\": \"fcp-h1.…|fcp-h2.…\", \"provider\": \"claude|codex|deepseek\"}")
		return
	}
	if req.Rejected != nil && (req.Provider != credgate.Codex || !req.Rejected.Valid()) {
		sessionCredRefuse(w, http.StatusBadRequest, "invalid_argument", "invalid upstream access rejection")
		return
	}
	if !s.passesOn() {
		sessionCredRefuse(w, http.StatusServiceUnavailable, SessionCredOff, "session passes are off on this hub")
		return
	}
	if s.vaultOff(w) || s.vaultLocked(w) {
		return
	}
	out, err := s.cred().Resolve(r.Context(), req, time.Now())
	if err != nil {
		credRefuse(w, err)
		return
	}
	writeJSON(w, http.StatusOK, out)
}

// passEndpoint is the endpoint pass id was issued to (the core's
// PassEndpoint).
func (s *Server) passEndpoint(id string, now time.Time) string { return s.cred().PassEndpoint(id, now) }

// policyEndpointOf is the endpoint a pass's subscription policy is read for.
func policyEndpointOf(row store.SessionCred) string { return credgate.PolicyEndpointOf(row) }

// sessionBindChoices are the accounts a person's session on endpointID may be
// bound to for one provider (the core's Sources): their own first, then their
// pools', within the machine's and the person's allowance.
func (s *Server) sessionBindChoices(principal, endpointID, provider string) ([]store.Credential, error) {
	return s.cred().Sources(principal, endpointID, provider)
}

// sessionBind is the session's binding for provider (the core's Bind).
func (s *Server) sessionBind(workerID, principal, endpointID, provider string, now time.Time, requestBoundary ...bool) (store.SessionBind, error) {
	return s.cred().Bind(workerID, principal, endpointID, provider, now, requestBoundary...)
}

// handleSessionBind is GET / PUT /v1/fleet/session-cred/bind: the operator,
// or the node holding a live pass for the session. The core reads and moves
// the binding (credgate GetBind / SetBind); the hub names the actor.
func (s *Server) handleSessionBind(w http.ResponseWriter, r *http.Request, ep *store.Endpoint) {
	now := time.Now()
	var req struct {
		WorkerID string `json:"worker_id"`
		Provider string `json:"provider"`
		Account  string `json:"account"`
		Owner    string `json:"owner"`
	}
	if r.Method == http.MethodGet {
		req.WorkerID = r.URL.Query().Get("worker_id")
	} else if err := readOptionalJSON(r, &req); err != nil {
		sessionCredRefuse(w, http.StatusBadRequest, "invalid_argument", "body: "+err.Error())
		return
	}
	if req.WorkerID == "" {
		sessionCredRefuse(w, http.StatusBadRequest, "invalid_argument", "worker_id is required")
		return
	}
	actor, endpointID := "operator", ""
	if ep != nil {
		host, user := s.nodeIdentity(ep)
		actor, endpointID = "node:"+user+"@"+host, ep.ID
	}
	if r.Method == http.MethodGet {
		principal, binds, err := s.cred().GetBind(req.WorkerID, endpointID, now)
		if err != nil {
			credRefuse(w, err)
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"worker_id": req.WorkerID, "principal_id": principal, "binds": binds})
		return
	}
	b, err := s.cred().SetBind(req.WorkerID, endpointID, req.Provider, req.Account, req.Owner, actor, now)
	if err != nil {
		credRefuse(w, err)
		return
	}
	writeJSON(w, http.StatusOK, b)
}

// noBindWhy is what refused each of provider's accounts (the core's
// NoSourceWhy), or "".
func (s *Server) noBindWhy(principal, endpointID, provider string) string {
	return s.cred().NoSourceWhy(principal, endpointID, provider)
}
