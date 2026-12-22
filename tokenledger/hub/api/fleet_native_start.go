package api

import (
	"errors"
	"net/http"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/fleetid"
)

// A parked task may retain its normal subscription assignment. An assignment
// is neither a writer nor a proof of exit. The gateway checks every live
// authorization for conflicting scope. The node also holds the Classic wake
// lock, and the handoff ledger serializes the owner's reviewed launches.
func (s *Server) nativeCredScope(a store.NativeHandoff, initial bool, now time.Time) bool {
	view, err := s.cred().CodexPreview(a.Worker, false, now)
	if err != nil {
		var refusal *credgate.Refusal
		// CodexPreview returns 404 only for a worker without a live pass.
		return initial && errors.As(err, &refusal) && refusal.Status == http.StatusNotFound && refusal.Code == ""
	}
	return view["worker_id"] == a.Worker && view["principal_id"] == a.Owner &&
		view["endpoint_id"] == a.Endpoint && view["mutates_bindings"] == false
}

// startReviewedNative is for the node's session manager, not the terminal.
// The source of authority is a fresh personal, interactive approval for one
// run on this enrollment. No account, worker ID, principal, lifetime, provider
// choice or route is accepted from the client. The normal credential service
// still applies revocations, coverage and the owner's subscription policy.
func (s *Server) startReviewedNative(w http.ResponseWriter, r *http.Request, ep *store.Endpoint) {
	i, ok := readIntent(w, r)
	if !ok {
		return
	}
	if i.Action != "start" || r.Header.Get(workerAssertHeader) != "" {
		httpError(w, 400, "expected a separate native handoff")
		return
	}
	now := time.Now()
	host, user := s.nodeIdentity(ep)
	person, err := s.principalOnNode(ep.ID, host, user)
	if err != nil || !isPerson(person) || s.nodeTaskOwner(ep) != person {
		httpError(w, 403, "personal device unavailable")
		return
	}
	a, rec, err := s.nativeSelection(i, person, ep.ID, now)
	if err != nil || rec.Machine != host || rec.Login != user || i.Workspace == "" || i.Workspace != a.Workspace {
		httpError(w, 404, "no matching native handoff")
		return
	}
	fleet, _, err := fleetid.ParseWorkerID(a.Worker)
	if err != nil {
		httpError(w, 409, "worker unavailable")
		return
	}
	allowed, ok := s.sessionCredPodProviders(w, host, []string{credgate.Codex}, true,
		func(outcome string) {
			_ = s.Store.FleetAuditWorker(person, a.Worker, "", "native_handoff", fleet, outcome, a.Run, now)
		})
	if !ok {
		return
	}
	if len(allowed) != 1 || allowed[0] != credgate.Codex {
		httpError(w, 403, "Codex not available")
		return
	}
	if !s.nativeCredScope(a, true, now) {
		httpError(w, 409, "conflicting worker assignment")
		return
	}
	if s.Store.AdvanceNativeHandoff(a, "admitting", time.Now()) != nil {
		httpError(w, 409, "current owner approval required")
		return
	}
	// Issue through the same CRED service as other sessions. A failed response
	// cannot be replayed to issue a second authorization. Uncertain admission
	// is retained for operator reconciliation, never inferred from elapsed time.
	grant, value, err := s.cred().MintPass(credgate.Claims{Sub: person, Endpoint: ep.ID, Machine: host, OSUser: user,
		FleetID: fleet, WorkerID: a.Worker}, credgate.MintRequest{Providers: allowed, TTL: SessionCredTTL}, time.Now())
	if err != nil {
		credRefuse(w, err)
		return
	}
	changed, _, err := s.nativeSelection(i, person, ep.ID, time.Now())
	if err != nil || changed != a || grant.Principal != a.Owner || grant.WorkerID != a.Worker || grant.Machine != host ||
		!s.nativeCredScope(a, false, time.Now()) ||
		s.Store.ClaimNativeHandoff(a, grant.ID, time.Unix(grant.Exp, 0), time.Now()) != nil {
		_, _, _ = s.cred().RevokePass(grant.ID, ep.ID, person, "native handoff changed", time.Now())
		httpError(w, 409, "scope changed during native launch")
		return
	}
	writeJSON(w, http.StatusOK, sessionCredAnswer(value, grant))
}
