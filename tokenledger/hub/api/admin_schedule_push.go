package api

import (
	"encoding/json"
	"io"
	"net/http"
	"strconv"
	"time"
)

// AdminSchedulePushPath sets the push mode of named tasks (task result page P1,
// 2026-12-19): the founder's call that existing monitoring / price / alert
// tasks move to «only when the result changed» too, not only new ones. One
// road for the move and its undo: {items, to, from} — a task moves only while
// it still pushes as from (so a person's own later choice is never overwritten,
// and the undo is the same call with to and from swapped); dry_run says what
// would move. Each move is a new revision through the store's own save, and
// one hub_audit row (schedule.push.admin).
const AdminSchedulePushPath = "/v1/admin/schedules/push"

type adminPushItem struct {
	Owner string `json:"owner"`
	ID    string `json:"id"`
}

func pushNotifyOf(mode string) (string, bool) {
	switch mode {
	case "every":
		return "", true
	case "change":
		return "change", true
	}
	return "", false
}

func (s *Server) handleAdminSchedulePush(w http.ResponseWriter, r *http.Request) {
	if s.Store == nil || r.URL.Path != AdminSchedulePushPath {
		http.NotFound(w, r)
		return
	}
	w.Header().Set("Cache-Control", "no-store")
	if r.Method != http.MethodPost {
		w.Header().Set("Allow", "POST")
		httpError(w, http.StatusMethodNotAllowed, "POST")
		return
	}
	if !sameOrigin(r) {
		httpError(w, http.StatusForbidden, "cross-site request refused")
		return
	}
	var in struct {
		Items  []adminPushItem `json:"items"`
		To     string          `json:"to"`
		From   string          `json:"from"`
		DryRun bool            `json:"dry_run"`
	}
	if err := json.NewDecoder(io.LimitReader(r.Body, 1<<20)).Decode(&in); err != nil || len(in.Items) == 0 || len(in.Items) > 500 {
		httpError(w, http.StatusBadRequest, "want {items:[{owner,id}] (1..500), to, from, dry_run?}")
		return
	}
	to, ok1 := pushNotifyOf(in.To)
	from, ok2 := pushNotifyOf(in.From)
	if !ok1 || !ok2 || to == from {
		httpError(w, http.StatusBadRequest, "to and from are every or change, and differ")
		return
	}
	actor := principalOf(r.Context())
	type result struct {
		Owner, ID, Outcome string
		Revision           int64 `json:",omitempty"`
	}
	out := []result{}
	moved := 0
	for _, it := range in.Items {
		row, err := s.Store.Schedule(it.Owner, it.ID)
		switch {
		case err != nil:
			out = append(out, result{it.Owner, it.ID, "not_found", 0})
			continue
		case row.Spec.Deleted:
			out = append(out, result{it.Owner, it.ID, "deleted", row.Spec.Revision})
			continue
		case !row.Spec.Delivery.WeChat:
			out = append(out, result{it.Owner, it.ID, "no_wechat", row.Spec.Revision})
			continue
		case row.Spec.Notify != from:
			out = append(out, result{it.Owner, it.ID, "not_from", row.Spec.Revision}) // the person chose since
			continue
		}
		if in.DryRun {
			out = append(out, result{it.Owner, it.ID, "would_move", row.Spec.Revision})
			continue
		}
		expected := row.Spec.Revision
		row.Spec.Notify = to
		row.Spec.Revision = expected + 1
		raw, _ := json.Marshal(map[string]any{"admin_push": in.To, "id": it.ID, "revision": expected})
		key := "admin-push-" + it.ID + "-" + strconv.FormatInt(expected, 10)
		saved, err := s.Store.SaveScheduleWithin(s.scheduleLimitsFor(it.Owner), it.Owner, key, string(raw), row, expected, time.Now())
		if err != nil {
			out = append(out, result{it.Owner, it.ID, "error: " + err.Error(), expected})
			continue
		}
		_ = s.Store.HubAudit(actor, "schedule.push.admin", it.Owner+"/"+it.ID, "to="+in.To, "from="+in.From, time.Now())
		if saved.SyncState == "pending" {
			s.installSchedule(r.Context(), saved)
		}
		moved++
		out = append(out, result{it.Owner, it.ID, "moved", saved.Spec.Revision})
	}
	writeJSON(w, http.StatusOK, map[string]any{"moved": moved, "dry_run": in.DryRun, "items": out})
}
