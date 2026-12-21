package api

import (
	"errors"
	"log"
	"net/http"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/hubseal"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/model"
)

// cred is the hub's one doorway into the credential gateway core
// (docs/dev/CRED-GATEWAY.md). Today it is the in-process core
// (credgate.EmbedWith), built from the Server's fields on every call so a
// test that sets or swaps one (Vault, Store, a pass key) sees the same core;
// the process memory it keeps (the 429 memory, the verified passes' cache)
// lives on the Server and is handed over by pointer. Outside this file, hub
// code reaches the core only through here; what still reads Server.Vault,
// imports the vault or touches the core's tables directly is the exemption
// list in cred_core_guard_test.go.
func (s *Server) cred() credgate.Core {
	if s.CredRemote != nil {
		return ensuringCore{s.CredRemote, s} // the core on its own (cred_remote.go), documents first (cred_ensure.go)
	}
	return credgate.EmbedWith(credgate.Deps{
		Vault:          s.Vault,
		Store:          s.credStore(),
		Policies:       credgate.SettingsPolicies(s.Store),
		Budgets:        credgate.SettingsBudgets(s.Store),
		Hub:            credHub{s},
		Readings:       s.Store,
		Limits:         &s.limits,
		Passes:         &s.sessCred,
		SessionKey:     s.SessionCredKey,
		SessionKeyPrev: s.SessionCredKeyPrev,
		SignKey:        s.RelaySignKey,
		SignPubPrev:    s.RelaySignPubPrev,
	})
}

// credStore is the core's own storage interface (P1 ②) for the core's logic
// that still lives in hub/api — the (a) group of the exemption list. Embedded,
// it is Server.Store itself (credgate.StoreOf), so every call runs the method
// it ran before. Only the files listed with a CStore count may call it: hub
// code that merely READS the core's tables (the (b) group) becomes a Core call,
// never a store call.
func (s *Server) credStore() credgate.Store { return credgate.StoreOf(s.Store) }

// hubSeal is the hub's own sealing (CRED-GATEWAY.md §7 ④, the guard's (c)
// group): what the hub keeps at rest for a person — the chat mirror, a
// LivePage key, a trial's conversation. Embedded it IS the vault: the same
// key, the same ciphertext, every existing blob opens, nothing migrated.
// With the core on its own the hub holds no vault key: its own, HubSeal
// (CCQUOTA_FLEET_HUB_SEAL_KEY). nil = no sealing (the features are off,
// as with no vault before).
func (s *Server) hubSeal() hubseal.Sealer {
	if s.CredRemote != nil {
		if s.HubSeal == nil {
			return nil
		}
		return s.HubSeal
	}
	if s.Vault == nil {
		return nil
	}
	return s.Vault
}

// credHub answers the in-process core's questions (credgate.Hub) with the
// hub's own rules and tables — each one a claim or a pushed document once the
// core runs on its own (P1 ③c).
type credHub struct{ s *Server }

func (h credHub) SourcePolicy(endpointID, principal string) (credgate.SourcePolicy, error) {
	return h.s.credPolicyFor(endpointID, principal)
}

func (h credHub) MachineDenied(endpointID, machine, principal string) (string, error) {
	return h.s.machineDeniedFor(endpointID, machine, principal)
}

func (h credHub) SvcStandingRevoked(row store.SessionCred, now time.Time) (string, error) {
	return h.s.svcStandingRevoked(row, now)
}

func (h credHub) PrincipalForLease(endpointID, machine, osUser string, now time.Time) (string, error) {
	return h.s.principalForLease(endpointID, machine, osUser, now)
}

// BudgetVerdict is the person's (or organization's) budget, then a service
// run's: the first over wins, a read that fails refuses nothing.
func (h credHub) BudgetVerdict(c *credgate.PassClaims) (bool, string, string) {
	s := h.s
	if st, err := s.personBudgetState(c.Principal, s.budgetClock()); err == nil && st.Over {
		code := PersonBudgetExceeded
		if st.Error == OrgBudgetExceeded {
			code = OrgBudgetExceeded
		}
		return true, code, st.Message
	}
	if st, over := s.svcBudgetRefusal(c.Principal, s.svcPassTenant(c), s.budgetClock()); over {
		return true, PersonBudgetExceeded, st.Message
	}
	return false, "", ""
}

func (h credHub) LimitsSnapshot(c store.Credential) *model.LimitsSnapshot {
	return h.s.credentialSnapshot(c)
}

func (h credHub) NotePoolResolve(principal string, now time.Time) {
	h.s.notePoolResolve(principal, now)
}

func (h credHub) AuditWorker(actor, workerID, workerKey, action, fleetID, detail string, now time.Time) {
	if err := h.s.Store.FleetAuditWorker(actor, workerID, workerKey, action, fleetID, detail, "", now); err != nil {
		log.Printf("fleet audit: %v", err)
	}
	if action == credgate.AuditCodexShapeGap {
		h.s.noteCodexShapeGap(workerID, detail, now)
	}
}

// credRefuse answers a core error as the route answered before the move: a
// refusal with a code as {error, message}, one without as {error}, anything
// else a 500 with its text.
func credRefuse(w http.ResponseWriter, err error) {
	var r *credgate.Refusal
	switch {
	case errors.As(err, &r) && r.Code != "":
		sessionCredRefuse(w, r.Status, r.Code, r.Message)
	case errors.As(err, &r):
		httpError(w, r.Status, r.Message)
	default:
		httpError(w, http.StatusInternalServerError, err.Error())
	}
}

// credInternal answers a route's unexpected error: a remote core that could
// not be asked (credgate.ErrUnavailable — only ever in the remote mode) as
// 503 credgate_unavailable, never a 500 a node or a page reads as broken;
// anything else exactly as before, a 500 with its text.
func credInternal(w http.ResponseWriter, err error) {
	if errors.Is(err, credgate.ErrUnavailable) {
		credRefuse(w, err)
		return
	}
	httpError(w, http.StatusInternalServerError, err.Error())
}
