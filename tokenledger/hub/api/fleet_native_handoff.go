package api

import (
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"path"
	"strings"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/fleetid"
)

// The original, authenticated Mini can submit an intent. Only the task's
// signed-in owner can approve it. An inventory observation is not an approval.
const (
	NativeHandoffKey      = store.NativeHandoffKey
	NativeSetupPath       = "/v1/fleet/settings/native-handoff"
	NativeHandoffPath     = "/v1/fleet/native-handoff"
	NodeNativeHandoffPath = "/v1/node/native-handoff"
	nativeSessionPath     = "/v1/fleet/session-cred/native"
	nativeColdWorker      = "native_cold_worker_id"
)

type nativeIntent struct {
	Action    string `json:"action"`
	Task      string `json:"task"`
	ID        string `json:"id"`
	Native    string `json:"native"`
	Run       string `json:"run"`
	Workspace string `json:"workspace,omitempty"`
}

func checkNativeID(_ *Server, v string) (string, string) {
	if v == "" || v == "off" {
		return "off", ""
	}
	if !store.IsFleetID(v) {
		return "", "select one original Fleet ID or off"
	}
	return v, ""
}

func readIntent(w http.ResponseWriter, r *http.Request) (nativeIntent, bool) {
	w.Header().Set("Cache-Control", "no-store")
	var i nativeIntent
	if r.Method != http.MethodPost {
		httpError(w, 405, "POST only")
		return i, false
	}
	reader := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1024))
	reader.DisallowUnknownFields()
	if err := reader.Decode(&i); err != nil || reader.Decode(&struct{}{}) != io.EOF || !store.IsFleetID(i.ID) ||
		!store.IsFleetID(i.Native) || !store.IsFleetID(i.Run) || i.Task != store.TaskRef(store.ParseTaskRef(i.Task)) || store.ParseTaskRef(i.Task) <= 0 ||
		(i.Workspace != "" && r.URL.Path != nativeSessionPath &&
			!(r.URL.Path == NodeNativeHandoffPath && (i.Action == "claude-claim" || i.Action == "claude-prepare"))) {
		httpError(w, 400, "invalid native handoff")
		return i, false
	}
	return i, true
}

var errNativeScope = errors.New("not an available cold session in the selected scope")

// fleet_control.cold_workers reports a durable identity alongside a human
// issue or scratch key. Verify both using the fields from the same report.
func keyedColdWorker(row map[string]any, provider string) bool {
	if row["agent"] != provider || row["state"] != "parked" || row["window_id"] != "" ||
		(row["cold"] != true && row["cold"] != float64(1)) || !fleetid.IsUUID(identityOf(row)) {
		return false
	}
	key, _ := row["key"].(string)
	tree, _ := row["worktree"].(string)
	repo, _ := row["repo"].(string)
	scratch, _ := row["scratch"].(bool)
	issue, _ := row["issue"].(float64)
	return key != "" && issue >= 0 && issue == float64(int(issue)) &&
		key == fleetid.WorkerKey(int(issue), scratch, tree, repo)
}

func coldIdentity(i nativeIntent, t store.FleetTask, rec store.FleetIDRecord, owner string) bool {
	return coldIdentityFor(i, t, rec, owner, credgate.Codex)
}

func coldIdentityFor(i nativeIntent, t store.FleetTask, rec store.FleetIDRecord, owner, provider string) bool {
	if owner == "" || t.Owner != owner || t.Ref != i.Task || t.FID != i.ID || t.AuthorityVersion != store.TaskAuthorityVersion ||
		t.AttemptID == "" || t.Generation < 1 || t.Agent != provider || t.ResolvedAgent != provider || t.State != "accepted" ||
		t.WorkerID != "" || t.OperationID != "" || t.ExecutionEndpoint != "" || t.ExecutionOwner != "" ||
		t.CancelRequest != "" || t.Outcome != "" || t.LeaseRef != "" || rec.Task != t.Ref ||
		rec.ID != i.ID || rec.Owner != owner || rec.EndpointID == "" || rec.ClosedAt != 0 || rec.Seq <= 0 ||
		rec.Machine == "" || rec.Login == "" || rec.Agent != provider || len(rec.Natives) == 0 {
		return false
	}
	last := rec.Natives[len(rec.Natives)-1]
	return last.Native == i.Native && last.Agent == provider && last.Conflict == ""
}

func (s *Server) nativeSelection(i nativeIntent, owner, device string, now time.Time) (store.NativeHandoff, store.FleetIDRecord, error) {
	return s.selectedNative(i, owner, device, now, credgate.Codex)
}

// The provider is fixed by the operation or the stored review. A terminal
// cannot switch an approval to a different provider or task generation.
func (s *Server) selectedNative(i nativeIntent, owner, device string, now time.Time, provider string) (store.NativeHandoff, store.FleetIDRecord, error) {
	var a store.NativeHandoff
	var rec store.FleetIDRecord
	refuse := func() (store.NativeHandoff, store.FleetIDRecord, error) { return a, rec, errNativeScope }
	selector := NativeHandoffKey
	if provider == credgate.Claude {
		selector = NativeClaudeHandoffKey
	} else if provider != credgate.Codex {
		return refuse()
	}
	if s.setting(selector) != i.ID || !s.passesOn() || !isPerson(owner) {
		return refuse()
	}
	person, err := s.Store.HubUserByPrincipal(owner)
	if err != nil || person == nil || person.PrincipalID != owner {
		return refuse()
	}
	t, err := s.Store.ResolveFleetTask(owner, i.Task)
	if err != nil {
		return refuse()
	}
	rec, err = s.Store.FleetIDOf(owner, i.ID)
	if err != nil || !coldIdentityFor(i, t, rec, owner, provider) || (device != "" && rec.EndpointID != device) {
		return refuse()
	}
	ep, err := s.Store.EndpointByID(rec.EndpointID)
	if err != nil || ep.RetiredAt != nil || s.nodeTaskOwner(ep) != owner {
		return refuse()
	}
	host, login := s.nodeIdentity(ep)
	if host != rec.Machine || login != rec.Login {
		return refuse()
	}
	who, err := s.principalOnNode(rec.EndpointID, rec.Machine, rec.Login)
	if err != nil || who != owner {
		return refuse()
	}
	ok, _, n := s.cred().Preflight(credgate.Claims{Sub: owner, Machine: rec.Machine, Endpoint: rec.EndpointID}, provider)
	if ok != "ok" || n < 1 {
		return refuse()
	}
	sources, err := s.cred().Sources(owner, rec.EndpointID, provider)
	if err != nil || len(sources) == 0 {
		return refuse()
	}
	for _, c := range sources {
		if c.Provider != provider || c.Source() == store.SourceAPI {
			return refuse()
		}
	}
	worker, workspace, err := s.coldWorker(rec, now)
	if err != nil {
		return refuse()
	}
	a = store.NativeHandoff{Provider: provider, Owner: owner, Task: i.Task, Endpoint: rec.EndpointID, Worker: worker, Native: i.Native,
		Seq: rec.Seq, Attempt: t.AttemptID, Generation: t.Generation, Run: i.Run, Workspace: workspace}
	return a, rec, nil
}

func (s *Server) coldWorker(rec store.FleetIDRecord, now time.Time) (string, string, error) {
	// The registration, full worker, observed cold state and endpoint must all
	// coincide. An ID mirror alone is only a way to find this task.
	all, err := s.Store.FleetsOnEndpoint(rec.EndpointID)
	if err != nil {
		return "", "", errNativeScope
	}
	var worker, workspace string
	for _, f := range all {
		if !f.Present || f.EndpointID != rec.EndpointID || f.EndpointRetired {
			continue
		}
		if f.WorkersJSON == "" {
			continue
		}
		var rows []map[string]any
		if json.Unmarshal([]byte(f.WorkersJSON), &rows) != nil {
			return "", "", errNativeScope
		}
		for _, r := range rows {
			if identityOf(r) != rec.ID {
				continue
			}
			w, _ := r["worker_id"].(string)
			if r["worker_id"] == nil && keyedColdWorker(r, rec.Agent) {
				w, _ = r[nativeColdWorker].(string)
			}
			fleet, window, err := fleetid.ParseWorkerID(w)
			if worker != "" || err != nil || window != rec.ID || f.FleetID != fleet || r["state"] != "parked" ||
				r["agent"] != rec.Agent || (r["cold"] != float64(1) && r["cold"] != true) ||
				f.State != "running" || now.Sub(f.ObservedAt) > 2*time.Minute || now.Before(f.ObservedAt) {
				return "", "", errNativeScope
			}
			switch r["needs"] {
			case nil, false, "", float64(0):
			default:
				return "", "", errNativeScope
			}
			worker = w
			workspace, _ = r["worktree"].(string)
			if !path.IsAbs(workspace) || path.Clean(workspace) != workspace || workspace == "/" || strings.ContainsAny(workspace, "\r\n\x00") {
				return "", "", errNativeScope
			}
		}
	}
	if worker == "" {
		return "", "", errNativeScope
	}
	return worker, workspace, nil
}

func (s *Server) handleNativeHandoff(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	p, err := s.FleetPrincipal(r)
	if err != nil || p.API || p.Worker != nil || p.Grant != nil || !isPerson(p.Person) || p.Actor != p.Person ||
		viewAsAsked(r) != "" || s.authorize(p, "worker:start", "") != nil {
		httpError(w, 403, "the signed-in task owner is required")
		return
	}
	if r.Method == http.MethodGet || strings.HasPrefix(r.Header.Get("Content-Type"), "application/x-www-form-urlencoded") {
		s.handoffPage(w, r, p)
		return
	}
	i, valid := readIntent(w, r)
	if !valid {
		return
	}
	now := time.Now()
	a, rec, err := s.nativeSelection(i, p.Person, "", now)
	if err != nil || !p.sees(rec.Machine, rec.Login) {
		httpError(w, 404, "no matching personal handoff")
		return
	}
	if i.Action != "review" {
		httpError(w, 400, "use the personal confirmation page")
		return
	}
	s.handoffResult(w, a, rec, err, now)
}

func (s *Server) handleNodeNativeHandoff(w http.ResponseWriter, r *http.Request) {
	i, valid := readIntent(w, r)
	if !valid {
		return
	}
	ep, ok := s.nodeEndpoint(w, r)
	if !ok {
		return
	}
	now := time.Now()
	host, user := s.nodeIdentity(ep)
	owner, err := s.principalOnNode(ep.ID, host, user)
	if err != nil || !isPerson(owner) || owner != s.nodeTaskOwner(ep) {
		httpError(w, 403, "active personal device required")
		return
	}
	if strings.HasPrefix(i.Action, "claude-") {
		s.claudeExecution(w, i, ep, host, user, owner, now)
		return
	}
	// Admission can close while the original process is draining. Receiving
	// the exact exit receipt grants no permission to launch or renew it.
	if i.Action == "release" || i.Action == "status" || i.Action == "usage" {
		a, err := s.Store.NativeHandoffForOwner(owner, i.Run)
		_, id, parseErr := fleetid.ParseWorkerID(a.Worker)
		if err != nil || a.Provider != credgate.Codex || parseErr != nil || id != i.ID || a.Endpoint != ep.ID || a.Task != i.Task || a.Native != i.Native {
			httpError(w, 404, "no handoff for this machine")
			return
		}
		if i.Action == "usage" {
			s.nativeUsage(w, a, i.ID, now)
			return
		}
		if i.Action == "release" {
			err = s.Store.AdvanceNativeHandoff(a, "released", now)
		} else if state, _, lookupErr := s.Store.NativeHandoffState(a); lookupErr != nil || state == "requested" || state == "approved" {
			if current, _, e := s.nativeSelection(i, owner, ep.ID, now); e != nil || current != a || lookupErr != nil {
				httpError(w, 404, "the requested launch is unavailable")
				return
			}
		}
		s.handoffResult(w, a, store.FleetIDRecord{ID: id, Machine: host}, err, now)
		return
	}
	a, rec, err := s.nativeSelection(i, owner, ep.ID, now)
	if err != nil || rec.Machine != host || rec.Login != user {
		httpError(w, 404, "no handoff for this machine")
		return
	}
	if i.Action != "probe" && i.Action != "prepare" && i.Action != "allocation" {
		httpError(w, 400, "unknown native handoff operation")
		return
	}
	if !s.nativeCredScope(a, true, now) {
		httpError(w, 409, "worker assignment unavailable")
		return
	}
	switch i.Action {
	case "allocation":
		// A cold task needs its allocation policy without a live binding request.
		binds, err := s.cred().SessionBinds(a.Worker)
		if err != nil {
			httpError(w, 503, "allocation unavailable")
			return
		}
		auto, pool, assigned := true, false, false
		for _, b := range binds {
			if b.Provider != credgate.Codex {
				continue
			}
			if assigned || b.WorkerID != a.Worker || b.Account == "" || (b.Owner != store.PoolPrincipal && b.Owner != owner) {
				httpError(w, 409, "assignment does not match handoff")
				return
			}
			assigned, pool = true, b.Owner == store.PoolPrincipal
			auto = b.SetBy == "auto" || b.SetBy == "credproxy:quota" || b.SetBy == "credproxy:429"
		}
		writeJSON(w, 200, map[string]any{"task": a.Task, "id": i.ID, "native": a.Native, "run": a.Run, "auto": auto, "pool": pool, "assigned": assigned})
	case "probe":
		writeJSON(w, 200, map[string]any{"state": "available", "until": 0, "task": a.Task, "node": rec.Machine,
			"provider": "codex", "id": rec.ID, "native": a.Native, "run": a.Run})
	case "prepare":
		err = s.Store.RequestNativeHandoff(a, now)
		s.handoffResult(w, a, rec, err, now)
	}
}

// A matching ledger entry is evidence of subscription use on this worker
// during this run. It cannot attest the content of a message or a reply.
func (s *Server) nativeUsage(w http.ResponseWriter, a store.NativeHandoff, id string, now time.Time) {
	from, until, err := s.Store.NativeUsageWindow(a, now)
	if err != nil {
		httpError(w, 409, "usage window unavailable")
		return
	}
	rows, err := s.cred().UsageFor(a.Owner, from, until)
	if err != nil {
		httpError(w, 503, "usage unavailable")
		return
	}
	status := "pending"
	for _, u := range rows {
		if u.Principal != a.Owner || u.WorkerID != a.Worker || u.Provider != credgate.Codex ||
			u.At.Before(from) || !u.At.Before(until) || u.Tenant != "" {
			continue
		}
		if u.Source != "" && u.Source != store.SourceSubscription {
			status = "unverified"
			break
		}
		if u.Account != "" && u.Requests > 0 && u.Out > 0 {
			status = "observed"
		}
	}
	writeJSON(w, 200, map[string]string{"task": a.Task, "id": id, "run": a.Run, "native": a.Native, "usage": status})
}

func (s *Server) handoffResult(w http.ResponseWriter, a store.NativeHandoff, r store.FleetIDRecord, err error, now time.Time) {
	if err != nil {
		httpError(w, 409, "handoff changed or expired")
		return
	}
	state, expires, err := s.Store.NativeHandoffState(a)
	if err != nil {
		httpError(w, 404, "no matching handoff")
		return
	}
	if state == "claimed" && a.Provider == credgate.Claude && now.Unix() >= expires {
		state = "expired"
	}
	if (state == "approved" || state == "requested") && now.Unix() >= expires {
		state = "expired"
	}
	writeJSON(w, 200, map[string]any{"state": state, "until": expires, "task": a.Task, "node": r.Machine,
		"provider": a.Provider, "id": r.ID, "native": a.Native, "run": a.Run})
}
