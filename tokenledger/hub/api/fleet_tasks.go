package api

import (
	"database/sql"
	"encoding/json"
	"errors"
	"io"
	"log"
	"net/http"
	"regexp"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/fleetid"
)

// The task record (claude-fleet#3325, EPIC #3178): what a person asked for, as
// the hub keeps it — T<n>, written before the session is placed
// (fleet_client_place.go, a place with `task`), filled from the start's answer,
// read by the 任务 page (/tasks). A task that chose a repo is a `new` start, so
// its issue comes with it; a task with no repo has none — the record is its
// ticket (claude-fleet#4898: 「建 GitHub 单」 is gone).
//
//	GET  /v1/fleet/tasks                 the viewer's records, newest first, each
//	                                     with its session's live word (`live`)
//	                                     off the inventory; ?all=1 an admin's view
//	                                     of everyone's
//	GET  /v1/fleet/tasks/<T>             one of them
//	POST /v1/fleet/tasks/<T>/cancel      {} cancels a not-yet-opened v1 task;
//	                                     200 record, repeatable; 409 if opened
const (
	FleetTasksPath = "/v1/fleet/tasks"
	TasksPagePath  = "/tasks"
	// taskTitleMax bounds a record's title: the words' first line, clipped.
	taskTitleMax = 200
)

var taskIssueKeyRE = regexp.MustCompile(`(?:^|:)issue-([1-9][0-9]{0,9})$`)
var issueURLRE = regexp.MustCompile(`^https://[^/]+/([A-Za-z0-9._-]+/[A-Za-z0-9._-]+)/issues/([1-9][0-9]{0,9})$`)

// taskTitle is a task's title: a new start's title, else the scratch's name,
// else the first line of its words — one line, clipped by character.
func taskTitle(req clientPlaceRequest) string {
	t := strings.TrimSpace(req.Title)
	if t == "" {
		t = strings.TrimSpace(req.Name)
	}
	if t == "" {
		for _, l := range strings.Split(req.Body, "\n") {
			if l = strings.TrimSpace(l); l != "" {
				t = l
				break
			}
		}
	}
	t = oneLine(t)
	if utf8.RuneCountInString(t) > taskTitleMax {
		t = string([]rune(t)[:taskTitleMax-1]) + "…"
	}
	return t
}

// taskAnswered fills a task's record from a place's answer and names the
// record in it. A nil task is no task: nothing happens.
func (s *Server) taskAnswered(task *store.FleetTask, out *ClientPlaceResponse) {
	if task == nil {
		return
	}
	out.Task = task.Ref
	u := store.FleetTaskUpdate{Machine: out.Machine, Login: out.Login, WorkerID: out.WorkerID, OperationID: out.OperationID}
	u.SessionKey = out.Key
	if u.SessionKey == "" && out.WorkerID != "" {
		if _, k, err := fleetid.ParseWorkerID(out.WorkerID); err == nil && !fleetid.IsUUID(k) {
			u.SessionKey = k
		}
	}
	switch out.State {
	case "done":
		u.State = store.TaskOpen
	case "queued":
		// Waiting for a working slot (claude-fleet#5795): still on its way.
		u.State = store.TaskPlacing
		_, why, _ := strings.Cut(out.Line, "\t")
		u.Note = oneLine(why)
	case "refused", "failed", "held":
		u.State = store.TaskRefused
		_, why, _ := strings.Cut(out.Line, "\t")
		u.Note = oneLine(why)
		if u.Note == "" {
			u.Note = oneLine(out.Line)
		}
	default:
		u.State = store.TaskUnknown
	}
	// A repo's task is a `new` start: its issue is the session's key (a cold
	// start), or what the machine said it filed.
	if task.Repo != "" && task.Issue == "" {
		if m := taskIssueKeyRE.FindStringSubmatch(u.SessionKey); m != nil {
			u.Issue = store.NormRepo(task.Repo) + "#" + m[1]
		} else if m := issueURLRE.FindStringSubmatch(out.Filed); m != nil {
			u.Issue = m[1] + "#" + m[2]
		}
	}
	rec, err := s.Store.UpdateFleetTask(task.ID, u, time.Now())
	if err != nil {
		log.Printf("fleet task %s: record the answer: %v", task.Ref, err)
		return
	}
	*task = rec
}

// taskView is one record as the page reads it: the record, plus its session's
// live word off the inventory (empty when the session is gone or unknown).
type taskView struct {
	store.FleetTask
	StartRetry   bool   `json:"start_retry"`
	StartFailure string `json:"start_failure,omitempty"`
	// Preserve an explicitly empty controlled binding on the wire. Its absence
	// is reserved for legacy records that still use worker_id.
	CurrentExecutionOwner *string        `json:"execution_owner,omitempty"`
	Live                  map[string]any `json:"live,omitempty"`
	PRState               string         `json:"pr_state"`
	// Progress is the current execution's newest workflow word — an EPIC
	// driver's tick on its parent task (claude-fleet#4957); absent when none.
	Progress *store.TaskProgress `json:"progress,omitempty"`
	// Started is 「起来了」 (claude-fleet T629, EPIC T580 C5): the record's window's
	// ID has a native segment — its agent named a conversation (Claude's
	// SessionStart, Codex's thread witnessed by its runtime before the first turn).
	// Absent while none.
	Started *taskStarted `json:"started,omitempty"`
}

// taskStarted is the record's ID and its native segments so far.
type taskStarted struct {
	ID       string    `json:"id"`
	Agent    string    `json:"agent,omitempty"`
	Segments int       `json:"segments"`
	At       time.Time `json:"at"`
}

// Use the same owner/generation-fenced landing projection as repo migration.
// Work can finish before a later merge report; the immutable outcome/evidence
// must not be rewritten to show that later landing. All reads are local to the
// hub, once per (owner, repo) in this response, with no GitHub request.
func (s *Server) taskViews(tasks []store.FleetTask) ([]taskView, error) {
	rows := map[string][]map[string]any{}
	landings := map[[2]string]map[string]map[string]any{}
	out := make([]taskView, 0, len(tasks))
	for _, t := range tasks {
		// A record's end is on the record itself — written through the moment its
		// ID's result lands (EPIC T644 C6, store/fleet_task_state.go); never
		// projected here. Its progress word is its ID's (EPIC T497 C12).
		id := ""
		if t.AuthorityVersion == store.TaskAuthorityVersion {
			if _, i, err := s.Store.IDTaskOutcome(t.Owner, t.Ref); err == nil {
				id = i
			}
		}
		live := s.taskLive(&t, rows)
		v := taskView{FleetTask: t, Live: live, PRState: "unverified", StartFailure: t.StartFailure()}
		v.StartRetry, _ = s.Store.TaskStartRetryable(t)
		if worker, controlled := s.taskCurrentWorker(&t); controlled {
			v.CurrentExecutionOwner = &worker
		}
		if t.AuthorityVersion == store.TaskAuthorityVersion {
			key := [2]string{t.Owner, t.Repo}
			byTask, ok := landings[key]
			if !ok {
				items, err := s.Store.RepoTaskInventory(t.Repo, t.Owner)
				if err != nil {
					return nil, err
				}
				byTask = map[string]map[string]any{}
				for _, item := range items {
					byTask[item["task"].(string)] = item
				}
				landings[key] = byTask
			}
			if p := byTask[t.Ref]; p != nil && p["generation"] == t.Generation && p["ticket_ref"] == t.TicketRef {
				v.PRState, _ = p["pr_state"].(string)
				v.PR, _ = p["pr"].(string)
			}
			if id != "" {
				if rec, err := s.Store.FleetIDOf(t.Owner, id); err == nil {
					if rec.Progress != nil {
						v.Progress = &store.TaskProgress{Status: rec.Progress.State, Summary: rec.Progress.Summary,
							At: time.Unix(rec.Progress.At, 0).UTC()}
					}
					if n := len(rec.Natives); n > 0 {
						v.Started = &taskStarted{ID: rec.Short, Agent: rec.Natives[n-1].Agent, Segments: n,
							At: time.Unix(rec.Natives[0].Start, 0).UTC()}
					}
				}
			}
		}
		out = append(out, v)
	}
	return out, nil
}

// taskLiveFields are the inventory fields the page shows beside a record.
var taskLiveFields = []string{"key", "state", "needs", "status_kind", "status_msg", "ctx_left", "title", "repo", "issue", "observed_at", "stale", "source"}

// The existing execution binding is the only current worker of a controlled
// Task. A released or not-yet-claimed binding must not select a historical
// WorkerID or the original Task FID. Legacy records retain their old lookup.
func (s *Server) taskCurrentWorker(t *store.FleetTask) (string, bool) {
	if t.ExecutionEndpoint != "" || t.ExecutionOwner != "" {
		return t.ExecutionOwner, true
	}
	if t.OperationID != "" {
		if op, err := s.Store.FleetOperation(t.OperationID); err == nil && controlledExecutionRequest(op.Request) {
			return "", true
		}
	}
	return t.WorkerID, false
}

func (s *Server) taskLive(t *store.FleetTask, rows map[string][]map[string]any) map[string]any {
	wid, controlled := s.taskCurrentWorker(t)
	if wid == "" && !controlled {
		// A version-1 record's session is named by its identity (A4G2): the
		// window's @fleet_id IS the record's ID, so its worker is <fleet>/<fid>.
		wid = s.workerOfIdentity(t.Owner, t.FID)
	}
	if wid == "" {
		return nil
	}
	fid, _, err := fleetid.ParseWorkerID(wid)
	if err != nil {
		return nil
	}
	ws, ok := rows[fid]
	if !ok {
		f, err := s.Store.Fleet(fid)
		if err == nil {
			_ = json.Unmarshal([]byte(f.WorkersJSON), &ws)
			// Retain the last inventory when the node disappears. Its original
			// observation time is not the time of this Tasks GET.
			for _, w := range ws {
				if w == nil {
					continue
				}
				if f.State != "unknown" {
					w["observed_at"] = f.ObservedAt.UTC().Format(time.RFC3339Nano)
				}
				w["stale"] = !f.Present || f.State == "unknown" || time.Since(f.ObservedAt) > 2*time.Minute || f.ObservedAt.After(time.Now())
				w["source"] = "inventory"
			}
		}
		rows[fid] = ws
	}
	for _, w := range ws {
		if id, _ := w["worker_id"].(string); id != wid && !(!controlled && t.WorkerID == "" && identityOf(w) == t.FID) {
			continue
		}
		out := map[string]any{}
		for _, k := range taskLiveFields {
			if v, ok := w[k]; ok && v != nil && v != "" {
				out[k] = v
			}
		}
		// A warm start's issue is filed after it opened (claude-fleet#2234):
		// the session's key says it once it is bound.
		if t.AuthorityVersion == 0 && t.Repo != "" && t.Issue == "" {
			key, _ := w["key"].(string)
			if m := taskIssueKeyRE.FindStringSubmatch(key); m != nil {
				if rec, err := s.Store.UpdateFleetTask(t.ID, store.FleetTaskUpdate{SessionKey: key,
					Issue: store.NormRepo(t.Repo) + "#" + m[1]}, time.Now()); err == nil {
					*t = rec
				}
			}
		}
		return out
	}
	return nil
}

func (s *Server) handleFleetTasks(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	p, err := s.FleetPrincipal(r)
	if err != nil {
		httpError(w, http.StatusInternalServerError, err.Error())
		return
	}
	rest := strings.TrimPrefix(strings.TrimPrefix(r.URL.Path, FleetTasksPath), "/")
	if rest != "" {
		ref, what, _ := strings.Cut(rest, "/")
		if what == "retry-start" {
			s.retryFleetTaskStart(w, r, p, ref)
			return
		}
		if what == "continue" {
			s.continueFleetTask(w, r, p, ref)
			return
		}
		if what == "stop" {
			s.stopFleetTask(w, r, p, ref)
			return
		}
		if what == "cancel" {
			s.cancelFleetTask(w, r, p, ref)
			return
		}
		if what == "" && r.Method == http.MethodGet {
			t, err := s.ownTask(p, ref)
			var amb *store.TaskAmbiguity
			if errors.As(err, &amb) {
				writeJSON(w, http.StatusConflict, map[string]any{"code": "AMBIGUOUS", "candidates": amb.Candidates,
					"error": ref + " names more than one task — name it longer"})
				return
			}
			if err != nil {
				httpError(w, http.StatusNotFound, "no such task of yours")
				return
			}
			views, err := s.taskViews([]store.FleetTask{t})
			if err != nil {
				httpError(w, http.StatusInternalServerError, err.Error())
				return
			}
			writeJSON(w, http.StatusOK, views[0])
			return
		}
		httpError(w, http.StatusNotFound, "GET "+FleetTasksPath+"/<T>")
		return
	}
	if r.Method != http.MethodGet {
		w.Header().Set("Allow", "GET")
		httpError(w, http.StatusMethodNotAllowed, "GET")
		return
	}
	owner := p.Actor
	if p.Person == "" || (r.URL.Query().Get("all") != "" && roleOf(r.Context()) == roleAdmin) {
		owner = "" // the operator's door, or an admin asking for everyone's
	}
	limit, _ := strconv.Atoi(r.URL.Query().Get("limit"))
	out, err := s.tasksBody(owner, limit)
	if err != nil {
		httpError(w, http.StatusInternalServerError, err.Error())
		return
	}
	out["observed_at"] = time.Now().UTC().Format(time.RFC3339)
	writeJSON(w, http.StatusOK, out)
}

// cancelFleetTask persists pending-start cancellation without contacting a
// runtime. This is deliberately not the active-session stop route. The outer
// viewerOnly, readOnlyGate and viewAsGuard are the same as for other writes.
func (s *Server) cancelFleetTask(w http.ResponseWriter, r *http.Request, p fleetPrincipal, ref string) {
	if r.Method != http.MethodPost {
		w.Header().Set("Allow", "POST")
		httpError(w, http.StatusMethodNotAllowed, "POST with {}")
		return
	}
	t, err := s.ownTask(p, ref)
	if err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			httpError(w, http.StatusNotFound, "no such task of yours")
			return
		}
		taskRefError(w, ref, err)
		return
	}
	var body map[string]json.RawMessage
	decoder := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1024))
	if err := decoder.Decode(&body); err != nil || body == nil || len(body) != 0 {
		httpError(w, http.StatusBadRequest, "cancel body must be {}")
		return
	}
	var extra any
	if decoder.Decode(&extra) != io.EOF {
		httpError(w, http.StatusBadRequest, "cancel body must be one JSON object")
		return
	}
	if t.AuthorityVersion != store.TaskAuthorityVersion {
		writeJSON(w, http.StatusConflict, map[string]string{"code": "TASK_CANCEL_UNAVAILABLE", "error": "this legacy task has no pending-start cancellation; stop its session instead"})
		return
	}
	rec, err := s.Store.CancelUnopenedTask(t.ID, t.Owner, "person cancelled pending start", time.Now())
	if errors.Is(err, store.ErrIDSwitch) || errors.Is(err, store.ErrTaskConflict) {
		writeJSON(w, http.StatusConflict, map[string]string{"code": "TASK_ALREADY_STARTED", "error": "this task has an opened session or recorded result; stop its session instead"})
		return
	}
	if err != nil {
		taskWriteError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, rec)
}

// tasksBody is the list's body for owner ("" = everyone's): the records,
// newest first, each with its session's live word — GET /v1/fleet/tasks and
// the stream's tasks topic alike (T769).
func (s *Server) tasksBody(owner string, limit int) (map[string]any, error) {
	ts, err := s.Store.FleetTasksFor(owner, limit)
	if err != nil {
		return nil, err
	}
	out, err := s.taskViews(ts)
	if err != nil {
		return nil, err
	}
	return map[string]any{"tasks": out}, nil
}

// faultStatus is the HTTP status a fleet fault answers with on this page's
// own routes: the caller's mistake 400, nothing to act on 404/409, the rest 502.
func faultStatus(code string) int {
	switch code {
	case "INVALID_ARGUMENT":
		return http.StatusBadRequest
	case "NOT_FOUND":
		return http.StatusNotFound
	case "CONFLICT", "INVALID_STATE":
		return http.StatusConflict
	case "PERMISSION_DENIED", "FORBIDDEN":
		return http.StatusForbidden
	}
	return http.StatusBadGateway
}

// ownTask is the record ref names when it is the caller's — any for the
// operator's door. A code naming several of the caller's tasks is a
// *store.TaskAmbiguity.
func (s *Server) ownTask(p fleetPrincipal, ref string) (store.FleetTask, error) {
	owner := ""
	if p.Person != "" {
		owner = p.Actor
	}
	t, err := s.Store.ResolveFleetTask(owner, ref) // a code, the task's ID or T<n> (EPIC T644 C1)
	if err != nil {
		return store.FleetTask{}, err
	}
	if p.Person != "" && t.Owner != p.Actor {
		return store.FleetTask{}, sql.ErrNoRows
	}
	return t, nil
}

// fleetHosts reports whether f hosts repo.
func fleetHosts(f store.FleetRow, repo string) bool {
	n := store.NormRepo(repo)
	if store.NormRepo(f.Repo) == n {
		return true
	}
	for _, r := range f.Repos {
		if store.NormRepo(r) == n {
			return true
		}
	}
	return false
}

// identityOf is an inventory worker's lifelong identity (its window's @fleet_id).
func identityOf(w map[string]any) string {
	i, _ := w["identity"].(string)
	return i
}

// workerOfIdentity finds the live session whose identity is id — the ID's
// machine's fleets first (fleet_ids keeps which endpoint holds it) — and
// answers its worker_id (<fleet UUID>/<key or identity>); "" when none holds it.
func (s *Server) workerOfIdentity(owner, id string) string {
	if id == "" || !fleetid.IsUUID(id) {
		return ""
	}
	rec, err := s.Store.FleetIDOf(owner, id)
	if err != nil || rec.ClosedAt != 0 || rec.Seq == 0 {
		return ""
	}
	fleets, err := s.Store.Fleets()
	if err != nil {
		return ""
	}
	for _, f := range fleets {
		if !f.Present || f.EndpointID != rec.EndpointID {
			continue
		}
		var ws []map[string]any
		_ = json.Unmarshal([]byte(f.WorkersJSON), &ws)
		for _, w := range ws {
			if identityOf(w) != id {
				continue
			}
			if v, _ := w["worker_id"].(string); v != "" {
				return v
			}
			return f.FleetID + "/" + id
		}
	}
	return ""
}
