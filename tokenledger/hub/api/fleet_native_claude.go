package api

import (
	"errors"
	"net/http"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/fleetid"
)

const (
	claudeExecutionVersion = "fleet-native-claude/1"
	NativeClaudeHandoffKey = store.NativeClaudeHandoffKey
	claudeCheckVersion     = "fleet-native-claude-check/1"
)

// The assigned node can compare its local return receipt to a current cold
// snapshot. The Hub never issues a pass, binds an account, or creates an
// approval here. The Codex handoff endpoints cannot consume this response.
func (s *Server) checkNativeClaude(w http.ResponseWriter, ep *store.Endpoint, owner, id string) {
	unavailable := func() { httpError(w, http.StatusNotFound, "no matching Claude task") }
	if !store.IsFleetID(id) || id != s.setting(NativeClaudeHandoffKey) || !s.passesOn() || !isPerson(owner) || ep.RetiredAt != nil {
		unavailable()
		return
	}
	machine, user := s.nodeIdentity(ep)
	person, err := s.principalOnNode(ep.ID, machine, user)
	if err != nil || person != owner {
		unavailable()
		return
	}
	who, err := s.Store.HubUserByPrincipal(owner)
	if err != nil || who == nil || who.PrincipalID != owner {
		unavailable()
		return
	}
	rec, err := s.Store.FleetIDOf(owner, id)
	if err != nil || rec.Owner != owner || rec.EndpointID != ep.ID || rec.Machine != machine || rec.Login != user || rec.Task == "" || len(rec.Natives) == 0 {
		unavailable()
		return
	}
	i := nativeIntent{Task: rec.Task, ID: id, Native: rec.Natives[len(rec.Natives)-1].Native}
	t, err := s.Store.ResolveFleetTask(owner, i.Task)
	if err != nil || !store.IsFleetID(i.Native) || !coldIdentityFor(i, t, rec, owner, credgate.Claude) {
		unavailable()
		return
	}
	worker, workspace, err := s.coldWorker(rec, time.Now())
	if err != nil {
		unavailable()
		return
	}
	// Policy eligibility is not evidence of a CLI sign-in, payment or usage.
	verdict, _, n := s.cred().Preflight(credgate.Claims{Sub: owner, Machine: machine, Endpoint: ep.ID}, credgate.Claude)
	if verdict != "ok" || n < 1 || s.setting(NativeClaudeHandoffKey) != id {
		unavailable()
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"protocol": claudeCheckVersion, "provider": "claude",
		"task": rec.Task, "id": id, "native": i.Native, "node": machine, "worker": worker, "workspace": workspace,
		"generation": t.Generation, "attempt": t.AttemptID, "candidates": n, "can_start": false})
}

// Original-device execution is independent from provider billing. There is
// no login material, model traffic, or transferable capability in this API.
func (s *Server) claudeExecution(w http.ResponseWriter, i nativeIntent, ep *store.Endpoint, host, user, owner string, now time.Time) {
	unavailable := func() { httpError(w, 404, "no matching Claude execution") }
	if i.Action == "claude-status" || i.Action == "claude-release" {
		a, err := s.Store.NativeHandoffForOwner(owner, i.Run)
		_, id, e := fleetid.ParseWorkerID(a.Worker)
		if err != nil || e != nil || id != i.ID || a.Provider != credgate.Claude || a.Endpoint != ep.ID || a.Task != i.Task || a.Native != i.Native {
			unavailable()
			return
		}
		// The original node can still report exit after admission is closed.
		if i.Action == "claude-release" {
			err = s.Store.EndClaudeExecution(a, now)
		} else {
			state, _, lookupErr := s.Store.NativeHandoffState(a)
			if lookupErr != nil {
				unavailable()
				return
			}
			if state == "requested" || state == "approved" || state == "claimed" {
				current, _, lookupErr := s.selectedNative(i, owner, ep.ID, now, credgate.Claude)
				if lookupErr != nil || current != a {
					unavailable()
					return
				}
			}
		}
		s.handoffResult(w, a, store.FleetIDRecord{ID: id, Machine: host}, err, now)
		return
	}
	if i.Action != "claude-prepare" && i.Action != "claude-claim" {
		httpError(w, 400, "unknown Claude operation")
		return
	}
	a, rec, err := s.selectedNative(i, owner, ep.ID, now, credgate.Claude)
	if err != nil || rec.Login != user || rec.Machine != host || a.Workspace != i.Workspace {
		unavailable()
		return
	}
	// The original task must have no active CRED execution on any endpoint.
	// Only an explicit no-live-session response permits the transition.
	_, _, err = s.cred().GetBind(a.Worker, "", now)
	var refusal *credgate.Refusal
	if !errors.As(err, &refusal) || refusal.Status != http.StatusNotFound || refusal.Code != "not_found" {
		httpError(w, 409, "existing execution or unconfirmed scope")
		return
	}
	if i.Action == "claude-prepare" {
		err = s.Store.RequestNativeHandoff(a, time.Now())
	} else {
		at := time.Now()
		err = s.Store.ClaimClaudeExecution(a, at, at.Add(SessionCredTTL))
	}
	s.handoffResult(w, a, rec, err, time.Now())
}
