package api

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"sort"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// The runner authenticates to this service route. The model has neither the
// runner's service credential nor its lease nonce. Re-read the immutable
// profile and live grant before every call, including after network discovery.
type runtimeRequest struct {
	Runner     string         `json:"runner"`
	Lease      string         `json:"lease"`
	Turn       int            `json:"turn"`
	Attempt    int            `json:"attempt"`
	Action     string         `json:"action"`
	Connection string         `json:"connection"`
	Name       string         `json:"name"`
	Arguments  map[string]any `json:"arguments"`
}

func (s *Server) runtimeTaskProfile(t store.RunnerTask) (runtimeProfile, *runtimeDocument, error) {
	p, d, e := s.runtimeProfileFor(t.Principal, t.Runtime)
	if e != nil {
		return p, d, e
	}
	if !s.taskRunnerFor(t.Principal) || p.Agent != t.Agent || p.Model != t.Model ||
		(p.Engine != "auto" && p.Engine != t.EngineOf()) || (p.Site != "auto" && p.Site != runnerSiteWord(t.Pool())) ||
		(t.Pool() == store.RunnerSiteACK && !s.runnerACKOn()) || (t.EngineOf() == store.RunnerEngineLight && s.runnerEngineFor(t.Principal) != "light") {
		return p, d, errors.New("the execution environment no longer matches the profile")
	}
	return p, d, nil
}

func (s *Server) runtimeLease(id int64, owner string, in runtimeRequest) (store.RunnerTask, bool) {
	t, e := s.Store.RunnerTask(id)
	now := time.Now()
	return t, e == nil && t.Runtime != "" && t.State == store.RunnerRunning && !t.Cancel && t.LeaseOwner == owner &&
		t.Turn == in.Turn && t.Attempt == in.Attempt && t.ToolLease != "" && t.ToolLease == in.Lease &&
		t.LeaseUntil != nil && t.LeaseUntil.After(now) && t.DeadlineAt != nil && t.DeadlineAt.After(now)
}

type runtimeExposedTool struct {
	Connection string `json:"connection"`
	runtimeTool
}

func (s *Server) runtimeCatalog(ctx context.Context, t store.RunnerTask, p runtimeProfile, d *runtimeDocument) (any, error) {
	tools := []runtimeExposedTool{}
	ids := []string{}
	for id := range p.Tools {
		ids = append(ids, id)
	}
	sort.Strings(ids)
	for _, id := range ids {
		c, e := s.runtimeRefresh(ctx, t.Principal, d.Connections[id])
		if e != nil {
			return nil, e
		}
		list, e := s.runtimeDiscover(ctx, c)
		if e != nil {
			return nil, e
		}
		approved, e := approvedRuntimeTools(c, list, p.Tools[id])
		if e != nil {
			return nil, e
		}
		for _, tool := range approved {
			tools = append(tools, runtimeExposedTool{id, tool})
		}
	}
	if raw, e := json.Marshal(tools); e != nil || len(raw) > 384<<10 {
		return nil, errors.New("selected tools are too large. Select fewer tools")
	}
	return map[string]any{"tools": tools, "instructions": p.Instructions}, nil
}

func (s *Server) handleRuntimeBridge(w http.ResponseWriter, r *http.Request, id int64) {
	principal, _, _ := SvcCallerOf(r.Context())
	var in runtimeRequest
	dec := json.NewDecoder(http.MaxBytesReader(w, r.Body, 512<<10))
	dec.DisallowUnknownFields()
	if dec.Decode(&in) != nil || !runnerIDRE.MatchString(in.Runner) {
		httpError(w, 400, "invalid runtime request")
		return
	}
	owner := principal.ID + "/" + in.Runner
	t, ok := s.runtimeLease(id, owner, in)
	if !ok {
		httpError(w, 409, "turn lease ended")
		return
	}
	p, d, e := s.runtimeTaskProfile(t)
	if e != nil {
		httpError(w, 403, "profile or connection no longer available")
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 50*time.Second)
	defer cancel()
	allowed := func() bool {
		if _, ok := s.runtimeLease(id, owner, in); !ok {
			return false
		}
		_, _, err := s.runtimeTaskProfile(t)
		return err == nil && ctx.Err() == nil
	}
	if in.Action == "list" {
		out, e := s.runtimeCatalog(ctx, t, p, d)
		if e != nil {
			httpError(w, 409, e.Error())
			return
		}
		if !allowed() {
			httpError(w, 409, "connection or lease ended")
			return
		}
		writeJSON(w, 200, out)
		return
	}
	if in.Action != "call" || !hasString(p.Tools[in.Connection], in.Name) || in.Arguments == nil {
		httpError(w, 403, "tool not approved for this task")
		return
	}
	c, e := s.runtimeRefresh(ctx, t.Principal, d.Connections[in.Connection])
	if e != nil {
		httpError(w, 403, "reconnect this service")
		return
	}
	if !allowed() {
		httpError(w, 409, "connection or lease ended")
		return
	}
	var out any
	if c.ID == "livepage" {
		out, e = s.runtimeLivePage(ctx, t, c, in.Name, in.Arguments, allowed)
	} else {
		out, e = s.callRuntimeRemote(ctx, c, in.Name, in.Arguments, allowed)
	}
	preset := c.Preset
	if preset == "" {
		preset = "custom"
	}
	confirmed := e == nil
	if c.ID == "livepage" && in.Name == "save_private_page" {
		receipt, _ := out.(map[string]any)
		confirmed = confirmed && receipt["status"] == "published"
	}
	_ = s.Store.RecordRuntimeUse(t.ID, t.Turn, preset, confirmed)
	status := "ok"
	if !confirmed {
		status = "unconfirmed"
	}
	_ = s.Store.FleetAudit(t.Principal, "task.mcp", t.Ref(), status, preset, time.Now())
	if e != nil {
		httpError(w, 502, "tool failed or unconfirmed. Verify before retrying")
		return
	}
	if !allowed() {
		httpError(w, 409, "connection or lease ended")
		return
	}
	writeJSON(w, 200, map[string]any{"result": out})
}
