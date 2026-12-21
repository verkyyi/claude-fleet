package credgate

import (
	"errors"
	"net/http"
	"time"
)

// The plan capacity catalog (§2.15 «Capacity 的读写»), the Codex chooser's
// admin preview, and a pass preflight — moved from hub/api
// (fleet_capacity_admin.go, fleet_session_cred_target.go) in P1 ③a.

// Capacity is the current catalog and its reversible history. A read that
// fails answers 500 with the route's own line.
func (e embedded) Capacity() (PlanCapacityRevision, []PlanCapacityRevision, error) {
	current, err := e.d.Store.PlanCapacities()
	if err != nil {
		return current, nil, refuse(http.StatusInternalServerError, "", "capacity catalog read failed")
	}
	history, err := e.d.Store.PlanCapacityHistory()
	if err != nil {
		return current, nil, refuse(http.StatusInternalServerError, "", "capacity history read failed")
	}
	return current, history, nil
}

// SetCapacity replaces the catalog when it is still at expected (the caller
// validated it). Refusals: 409 on a concurrent change, 500 on a failed write.
func (e embedded) SetCapacity(cat PlanCapacityCatalog, expected int64, actor string, now time.Time) (PlanCapacityRevision, error) {
	out, err := e.d.Store.SetPlanCapacities(cat, expected, actor, now)
	if errors.Is(err, ErrCapacityConflict) {
		return out, refuse(http.StatusConflict, "", err.Error())
	}
	if err != nil {
		return out, refuse(http.StatusInternalServerError, "", "capacity catalog save failed")
	}
	return out, nil
}

// CodexPreview is the chooser's answer for one live worker, under the
// catalog as proposed (shadow) and as it runs — metadata reads and the SAME
// chooser as resolve, never a bind, a lease, a refresh, an affinity record.
// Refusals (no code): 500 a read · 404 no live pass · 409 ambiguous scope or
// nothing eligible · 403 the pass does not cover Codex.
func (e embedded) CodexPreview(workerID string, newSession bool, now time.Time) (map[string]any, error) {
	live, err := e.d.Store.SessionCredsForWorker(workerID, now)
	if err != nil {
		return nil, refuse(http.StatusInternalServerError, "", "session scope read failed")
	}
	if len(live) == 0 {
		return nil, refuse(http.StatusNotFound, "", "no live session pass for worker")
	}
	// Fail closed if contradictory live identities exist for one worker.
	scope := live[0]
	for _, c := range live {
		if c.PrincipalID != scope.PrincipalID || c.EndpointID != scope.EndpointID {
			return nil, refuse(http.StatusConflict, "", "ambiguous worker scope")
		}
	}
	if !hasString(scope.Providers, Codex) {
		return nil, refuse(http.StatusForbidden, "", "worker pass does not authorize codex")
	}
	choices, err := e.Sources(scope.PrincipalID, scope.EndpointID, Codex)
	if err != nil {
		return nil, refuse(http.StatusInternalServerError, "", "subscription policy read failed")
	}
	if IsSvcPrincipal(scope.PrincipalID) {
		choices = e.SvcYield(scope.PrincipalID, choices, now)
	}
	if len(choices) == 0 {
		return nil, refuse(http.StatusConflict, "", "no authorized eligible Codex subscriptions")
	}
	b, err := e.d.Store.SessionBindFor(workerID, Codex)
	if err != nil && !errors.Is(err, ErrNoSessionBind) {
		return nil, refuse(http.StatusInternalServerError, "", "binding read failed")
	}
	if errors.Is(err, ErrNoSessionBind) || newSession {
		b = SessionBind{WorkerID: workerID, Provider: Codex}
	}
	cat, err := e.d.Store.PlanCapacities()
	if err != nil {
		return nil, refuse(http.StatusInternalServerError, "", "capacity catalog read failed")
	}
	proposed := cat.Catalog
	// Even off mode can inspect registered profiles without activating them.
	proposed.Mode = "shadow"
	inputs := e.CodexInputs(choices, b, now, proposed)
	boundary := !IsSvcPrincipal(scope.PrincipalID)
	pick, reason := CodexChoose(choices, inputs, b, now, boundary)
	actualCat := cat.Catalog
	if actualCat.Mode != "active" {
		actualCat = PlanCapacityCatalog{Mode: "off"}
	}
	actualInputs := e.CodexInputs(choices, b, now, actualCat)
	actual, actualReason := CodexChoose(choices, actualInputs, b, now, boundary)
	return map[string]any{"policy": "codex-capacity-v2", "catalog_revision": cat.Revision, "mode": cat.Catalog.Mode,
		"worker_id": workerID, "principal_id": scope.PrincipalID, "endpoint_id": scope.EndpointID, "binding": b, "new_session": newSession,
		"proposed":       map[string]any{"owner": choices[pick].PrincipalID, "account": choices[pick].Account, "reason": reason},
		"current_policy": map[string]any{"owner": choices[actual].PrincipalID, "account": choices[actual].Account, "reason": actualReason}, "inputs": inputs,
		"load_basis": "distinct workers with live unrevoked passes and Codex bindings; evaluated worker excluded", "mutates_bindings": false}, nil
}

// Preflight says whether a session the claims describe (Sub on Machine /
// Endpoint) would be issued a pass now and handed an account of provider:
// not revoked, the machine's policy lets them, and some source is theirs. It
// writes nothing. verdict is "ok" or "refuse"; accounts is how many sources.
// The sources are read for the endpoint the pass's resolve will read them for
// (PolicyEndpointOf): a task-runner pass has no endpoint, yet its policy is
// machine task-runner's — never «unknown machine» where the real pass works.
func (e embedded) Preflight(cl Claims, provider string) (verdict, reason string, accounts int) {
	if rev, err := e.d.Store.RevokedFor(cl.Machine, cl.Sub); err != nil {
		return "refuse", "the hub could not read revocations: " + err.Error(), 0
	} else if rev != nil {
		return "refuse", "revoked at " + rev.RevokedAt.Format(time.RFC3339), 0
	}
	if why, err := e.d.Hub.MachineDenied(cl.Endpoint, cl.Machine, cl.Sub); err != nil {
		return "refuse", "the hub could not read this machine's switch: " + err.Error(), 0
	} else if why != "" {
		return "refuse", MachineDisabledWord + "：" + why, 0
	}
	policyEP := PolicyEndpointOf(SessionCred{EndpointID: cl.Endpoint, Machine: cl.Machine})
	choices, err := e.Sources(cl.Sub, policyEP, provider)
	if err != nil {
		return "refuse", "the hub could not read the subscription policy: " + err.Error(), 0
	}
	if len(choices) == 0 {
		return "refuse", "no " + provider + " subscription this person may use" + e.NoSourceWhy(cl.Sub, policyEP, provider), 0
	}
	return "ok", "", len(choices)
}
