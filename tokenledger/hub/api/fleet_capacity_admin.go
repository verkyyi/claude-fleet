package api

import (
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

const planCapacitiesPath = "/v1/fleet/plans/capacity"
const codexPreviewPath = "/v1/fleet/credproxy/preview"

func capacityJSON(w http.ResponseWriter, r *http.Request, v any) error {
	d := json.NewDecoder(http.MaxBytesReader(w, r.Body, 128<<10))
	d.DisallowUnknownFields()
	if err := d.Decode(v); err != nil {
		return err
	}
	var extra any
	if err := d.Decode(&extra); err != io.EOF {
		return errors.New("exactly one JSON object is required")
	}
	return nil
}

// Admin-only catalog, including reversible history. The durable revision and
// actor are the audit; no routing/account labels or credential content is saved.
func (s *Server) handlePlanCapacities(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	switch r.Method {
	case http.MethodGet:
		current, history, err := s.cred().Capacity()
		if err != nil {
			credRefuse(w, err)
			return
		}
		writeJSON(w, 200, map[string]any{"current": current, "history": history})
	case http.MethodPut:
		var req struct {
			ExpectedRevision int64                     `json:"expected_revision"`
			Catalog          store.PlanCapacityCatalog `json:"catalog"`
		}
		if err := capacityJSON(w, r, &req); err != nil {
			httpError(w, 400, "invalid capacity catalog: "+err.Error())
			return
		}
		if req.ExpectedRevision < 0 || req.ExpectedRevision > 1e12 {
			httpError(w, 400, "expected_revision is out of range")
			return
		}
		if err := req.Catalog.Validate(); err != nil {
			httpError(w, 400, err.Error())
			return
		}
		actor := principalOf(r.Context())
		if actor == "" {
			actor = "operator"
		}
		out, err := s.cred().SetCapacity(req.Catalog, req.ExpectedRevision, actor, time.Now())
		if err != nil {
			credRefuse(w, err)
			return
		}
		writeJSON(w, 200, out)
	default:
		httpError(w, 405, "GET or PUT capacity catalog")
	}
}

// Preview is admin-only and scoped to an actual live worker's principal and
// endpoint. It performs metadata reads and the SAME chooser as resolve, never
// sessionBind, lease/refresh, bind CAS, affinity recording or inference.
func (s *Server) handleCodexPreview(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	if r.Method != http.MethodPost {
		httpError(w, 405, "POST {worker_id, new_session?}")
		return
	}
	if s.vaultOff(w) || s.vaultLocked(w) {
		return
	}
	var req struct {
		WorkerID   string `json:"worker_id"`
		NewSession bool   `json:"new_session"`
	}
	if err := capacityJSON(w, r, &req); err != nil || req.WorkerID == "" || len(req.WorkerID) > 256 {
		httpError(w, 400, "worker_id of a live session is required")
		return
	}
	out, err := s.cred().CodexPreview(req.WorkerID, req.NewSession, time.Now())
	if err != nil {
		credRefuse(w, err)
		return
	}
	writeJSON(w, 200, out)
}
