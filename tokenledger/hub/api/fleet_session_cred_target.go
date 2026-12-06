package api

import (
	"errors"
	"net/http"
	"strings"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// A switch's preflight on a central-route machine (claude-fleet#5715 follow-up).
//
// A Claude↔Codex switch checks that the TARGET can run before it stops the
// source. On a machine whose Codex goes through the central credential proxy
// (a person's pod) the local proxy cannot say — the pass and the account are
// the hub's — so the switch refused every such target, while a fresh Codex
// session on the same pod ran on the pool at once.
//
//	GET /v1/fleet/session-cred/target?provider=codex
//	    the issuing node's enrollment token → 200 {verdict: ok|refuse, reason,
//	    provider, principal, accounts}
//
// It runs the checks an issue would (the login's person, a revocation, the
// machine switched off for them) and the account pick resolve would make
// (sessionBindChoices: the person's own, then their pools, through the
// machine's and the person's allowlists) — and writes nothing: no pass, no
// binding, no audit row. ok says a session started now would be issued a pass
// and handed an account; anything the hub cannot establish is refuse.
func (s *Server) sessionCredTarget(w http.ResponseWriter, r *http.Request, ep *store.Endpoint) {
	provider := strings.TrimSpace(r.URL.Query().Get("provider"))
	if !hasString(sessionCredProviders, provider) {
		sessionCredRefuse(w, http.StatusBadRequest, "invalid_argument", "provider must be one of "+strings.Join(sessionCredProviders, ", "))
		return
	}
	now := time.Now()
	answer := func(verdict, reason, principal string, accounts int) {
		writeJSON(w, http.StatusOK, map[string]any{"verdict": verdict, "reason": reason, "provider": provider,
			"principal": principal, "accounts": accounts})
	}
	host, user := s.nodeIdentity(ep)
	principal, err := s.principalForLease(ep.ID, host, user, now)
	if errors.Is(err, store.ErrNoPrincipal) {
		answer("refuse", "no active fleet account is "+user+" on "+host, "", 0)
		return
	}
	if err != nil {
		answer("refuse", "the hub could not read this login's person: "+err.Error(), "", 0)
		return
	}
	if rev, err := s.credStore().RevokedFor(host, principal); err != nil {
		answer("refuse", "the hub could not read revocations: "+err.Error(), principal, 0)
		return
	} else if rev != nil {
		answer("refuse", "revoked at "+rev.RevokedAt.Format(time.RFC3339), principal, 0)
		return
	}
	if why, err := s.machineDeniedFor(ep.ID, host, principal); err != nil {
		answer("refuse", "the hub could not read this machine's switch: "+err.Error(), principal, 0)
		return
	} else if why != "" {
		answer("refuse", MachineDisabledWord+"："+why, principal, 0)
		return
	}
	choices, err := s.sessionBindChoices(principal, ep.ID, provider)
	if err != nil {
		answer("refuse", "the hub could not read the subscription policy: "+err.Error(), principal, 0)
		return
	}
	if len(choices) == 0 {
		answer("refuse", "no "+provider+" subscription this person may use"+s.noBindWhy(principal, ep.ID, provider), principal, 0)
		return
	}
	answer("ok", "", principal, len(choices))
}
