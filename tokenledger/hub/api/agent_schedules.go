package api

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"net/url"
	"strings"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/shared/schedule"
)

// The schedule tools over /mcp: a person's own agent (WorkBuddy, Claude,
// Codex …) lists, sets up and runs their scheduled tasks — the console's
// 定时任务 page — through the SAME road the page takes (scheduleRequest), as
// that person. The limits, validation, revision check and the install onto the
// person's machine are that road's; nothing is re-implemented here.

// scheduleFields are the definition's fields an agent may set.
var scheduleFields = []string{"name", "prompt", "agent", "model", "mcp", "cron", "at", "timezone", "delivery", "site", "engine", "profile", "push"}

// scheduleCall runs the console's schedule road inside the hub for owner.
func (s *Server) scheduleCall(r *http.Request, owner, method string, q url.Values, body any) (map[string]any, error) {
	ctx, cancel := context.WithTimeout(r.Context(), 30*time.Second)
	defer cancel()
	var rd *bytes.Reader
	if body != nil {
		b, _ := json.Marshal(body)
		rd = bytes.NewReader(b)
	} else {
		rd = bytes.NewReader(nil)
	}
	u := SchedulesPath
	if len(q) > 0 {
		u += "?" + q.Encode()
	}
	req, _ := http.NewRequestWithContext(ctx, method, u, rd)
	req.Header = r.Header.Clone()
	req.Header.Del("Content-Length")
	req.Header.Set("Content-Type", "application/json")
	req.Host, req.RemoteAddr, req.TLS = r.Host, r.RemoteAddr, r.TLS
	if method == http.MethodPost {
		s.ensurePerson(req)
	}
	cw := &sessionCapture{header: http.Header{}}
	s.scheduleRequest(cw, req, owner, nil)
	status, raw := cw.read()
	if status < 200 || status > 299 {
		return nil, chatFault(status, raw)
	}
	out := map[string]any{}
	if json.Unmarshal(raw, &out) != nil {
		return nil, fault("INTERNAL", "the schedule answer was not JSON")
	}
	return out, nil
}

// scheduleOwner is the person the call is for; the operator's shared door has
// no schedules of its own.
func scheduleOwner(r *http.Request, p fleetPrincipal) (string, error) {
	owner := p.Person
	if owner == "" {
		owner = principalOf(r.Context())
	}
	if owner == "" {
		return "", fault("FORBIDDEN", "sign in as yourself: schedules belong to a person")
	}
	return owner, nil
}

// scheduleBody copies the definition fields the agent gave into req.
func scheduleBody(args map[string]any, req *scheduleRequest) error {
	str := func(k string) (*string, error) {
		v, ok := args[k]
		if !ok {
			return nil, nil
		}
		sv, ok := v.(string)
		if !ok {
			return nil, fault("INVALID_ARGUMENT", k+" must be a string")
		}
		return &sv, nil
	}
	var err error
	if req.Profile, err = str("profile"); err != nil {
		return err
	}
	if req.Name, err = str("name"); err != nil {
		return err
	}
	if req.Prompt, err = str("prompt"); err != nil {
		return err
	}
	if req.Agent, err = str("agent"); err != nil {
		return err
	}
	if req.Model, err = str("model"); err != nil {
		return err
	}
	if req.Cron, err = str("cron"); err != nil {
		return err
	}
	if req.At, err = str("at"); err != nil {
		return err
	}
	if req.Timezone, err = str("timezone"); err != nil {
		return err
	}
	if req.Site, err = str("site"); err != nil {
		return err
	}
	if req.Engine, err = str("engine"); err != nil {
		return err
	}
	if req.Push, err = str("push"); err != nil {
		return err
	}
	if v, ok := args["mcp"]; ok {
		list, ok := v.([]any)
		if !ok {
			return fault("INVALID_ARGUMENT", "mcp is a list of MCP server names")
		}
		names := []string{}
		for _, x := range list {
			n, ok := x.(string)
			if !ok {
				return fault("INVALID_ARGUMENT", "mcp is a list of MCP server names")
			}
			names = append(names, n)
		}
		req.MCP = &names
	}
	if v, ok := args["delivery"]; ok {
		m, ok := v.(map[string]any)
		if !ok {
			return fault("INVALID_ARGUMENT", "delivery is {wechat: bool, livepage: bool}")
		}
		d := schedule.Delivery{}
		for k, b := range m {
			bv, ok := b.(bool)
			if !ok {
				return fault("INVALID_ARGUMENT", "delivery."+k+" must be true or false")
			}
			switch k {
			case "wechat":
				d.WeChat = bv
			case "livepage":
				d.LivePage = bv
			default:
				return fault("INVALID_ARGUMENT", "delivery has wechat and livepage only")
			}
		}
		req.Delivery = &d
	}
	return nil
}

// scheduleModelArg holds a model the agent gave to the hub's allowlist up
// front, so the refusal is an INVALID_ARGUMENT naming what is allowed (the
// schedule road holds it again against the stored agent).
func (s *Server) scheduleModelArg(req scheduleRequest) error {
	if req.Model == nil || *req.Model == "" {
		return nil
	}
	agent := ""
	if req.Agent != nil {
		agent = *req.Agent
	}
	if _, f := s.checkMCPModel(agent, *req.Model); f != nil {
		return f
	}
	return nil
}

func (s *Server) callScheduleTool(r *http.Request, p fleetPrincipal, name string, args map[string]any) (any, error) {
	owner, err := scheduleOwner(r, p)
	if err != nil {
		return nil, err
	}
	if strings.HasPrefix(name, "schedule_") && name != "schedule_get" {
		use := args["profile"] != nil
		if id, _ := args["id"].(string); id != "" {
			if row, e := s.Store.Schedule(owner, id); e == nil && row.Spec.Profile != "" {
				use = true
			}
		}
		if use {
			if e := s.authorize(p, "runtime:use", ""); e != nil {
				return nil, e
			}
		}
	}
	switch name {
	case "schedules_list":
		if err := checkFields(args, nil); err != nil {
			return nil, err
		}
		return s.scheduleCall(r, owner, http.MethodGet, nil, nil)
	case "schedule_get":
		if err := checkFields(args, []string{"id"}); err != nil {
			return nil, err
		}
		id, _ := args["id"].(string)
		if !schedule.ID.MatchString(id) {
			return nil, fault("INVALID_ARGUMENT", "id is a schedule's id from schedules_list (schedule-…)")
		}
		return s.scheduleCall(r, owner, http.MethodGet, url.Values{"id": {id}}, nil)
	case "schedule_create":
		if err := checkFields(args, []string{"name", "prompt", "idempotency_key"}, append([]string{"start_paused"}, scheduleFields...)...); err != nil {
			return nil, err
		}
		key, err := idemKey(args)
		if err != nil {
			return nil, err
		}
		req := scheduleRequest{Action: "create", Key: key}
		if v, given := args["start_paused"]; given {
			paused, ok := v.(bool)
			if !ok {
				return nil, fault("INVALID_ARGUMENT", "start_paused must be true or false")
			}
			req.StartPaused = paused
		}
		if err := scheduleBody(args, &req); err != nil {
			return nil, err
		}
		if req.Delivery == nil {
			// An opt-in paused trial starts with in-app delivery only.
			req.Delivery = &schedule.Delivery{WeChat: !req.StartPaused}
		}
		if err := s.scheduleModelArg(req); err != nil {
			return nil, err
		}
		return s.scheduleCall(r, owner, http.MethodPost, nil, req)
	case "schedule_update":
		if err := checkFields(args, []string{"id", "revision", "action", "idempotency_key"}, scheduleFields...); err != nil {
			return nil, err
		}
		key, err := idemKey(args)
		if err != nil {
			return nil, err
		}
		id, _ := args["id"].(string)
		action, _ := args["action"].(string)
		switch action {
		case "update", "pause", "resume", "delete":
		default:
			return nil, fault("INVALID_ARGUMENT", "action is update, pause, resume or delete")
		}
		rev, ok := args["revision"].(float64)
		if !ok || rev < 1 || rev != float64(int64(rev)) {
			return nil, fault("INVALID_ARGUMENT", "revision is the schedule's current revision (schedule_get)")
		}
		req := scheduleRequest{Action: action, ID: id, Key: key, Revision: int64(rev)}
		if err := scheduleBody(args, &req); err != nil {
			return nil, err
		}
		if err := s.scheduleModelArg(req); err != nil {
			return nil, err
		}
		return s.scheduleCall(r, owner, http.MethodPost, nil, req)
	case "schedule_run_now":
		if err := checkFields(args, []string{"id", "idempotency_key"}); err != nil {
			return nil, err
		}
		key, err := idemKey(args)
		if err != nil {
			return nil, err
		}
		id, _ := args["id"].(string)
		return s.scheduleCall(r, owner, http.MethodPost, nil, scheduleRequest{Action: "run-now", ID: id, Key: key})
	}
	return nil, fault("INVALID_ARGUMENT", "Unknown schedule tool")
}
