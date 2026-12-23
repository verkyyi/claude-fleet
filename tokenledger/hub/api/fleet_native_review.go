package api

import (
	"net/http"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

const nativeReviewTool = "native_handoff_review"

// signedNativeReview is called only after the normal Fleet write verifier has
// authenticated the owner and the exact arguments. No automatic approval on
// prepare, no session creation, no authority to select a new task.
func (s *Server) signedNativeReview(w http.ResponseWriter, id sshRelayIdentity, args map[string]any) {
	w.Header().Set("Cache-Control", "no-store")
	p, err := s.clientPrincipal(id)
	if err != nil || id.Operator || !isPerson(p.Person) || id.Actor != p.Person ||
		p.Actor != p.Person || s.authorize(p, "worker:start", "") != nil {
		httpError(w, 403, "owner start permission required")
		return
	}
	if role, err := s.personRole(p.Person); err != nil || (role != roleAdmin && role != roleUser) {
		httpError(w, 403, "active owner required")
		return
	}
	fields := []string{"action", "task", "id", "native", "run", "provider", "node", "login", "workspace", "idempotency_key"}
	if err := checkFields(args, fields); err != nil {
		httpError(w, 400, "one complete handoff required")
		return
	}
	str := func(key string) string { v, _ := args[key].(string); return v }
	i := nativeIntent{Task: str("task"), ID: str("id"), Native: str("native"), Run: str("run")}
	next := map[string]string{"approve": "approved", "decline": "declined"}[str("action")]
	if next == "" || !store.IsFleetID(i.ID) || !store.IsFleetID(i.Native) || !store.IsFleetID(i.Run) || str("idempotency_key") != i.Run {
		httpError(w, 400, "invalid handoff decision")
		return
	}
	a, err := s.Store.NativeHandoffForOwner(p.Person, i.Run)
	if err != nil || a.Task != i.Task || a.Native != i.Native || a.Provider != str("provider") || a.Workspace != str("workspace") {
		httpError(w, 404, "no matching owner request")
		return
	}
	current, rec, err := s.selectedNative(i, p.Person, a.Endpoint, time.Now(), a.Provider)
	if err != nil || current != a || rec.Machine != str("node") || rec.Login != str("login") || !p.sees(rec.Machine, rec.Login) {
		httpError(w, 409, "task or device changed")
		return
	}
	if err := s.Store.ReviewSignedNativeHandoff(a, next, time.Now()); err != nil {
		httpError(w, 409, "decision changed or expired")
		return
	}
	writeJSON(w, 200, map[string]string{"status": "succeeded", "operation_id": a.Run, "task": a.Task, "provider": a.Provider, "state": next})
}
