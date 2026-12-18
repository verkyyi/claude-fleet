package api

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"net/http"

	"strings"
	"time"
)

// Web and MCP share the same commands. Only a signed-in browser may handle
// a secret, start the browser grant, or activate a Tokenman identity.
func (s *Server) handleRuntime(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("Referrer-Policy", "no-referrer")
	pid := principalOf(r.Context())
	session, _, signed := s.personSessionTicket(r)
	if pid == "" || doorOf(r.Context()) == doorAgent || viewAsAsked(r) != "" || viewAsOf(r.Context()) != nil || (signed && session.RO) {
		httpError(w, 403, "sign in as yourself")
		return
	}
	if r.Method == http.MethodGet {
		switch {
		case r.URL.Path == runtimeCallback:
			id, e := s.runtimeFinishOAuth(r.Context(), pid, s.oauthIssuer(r), r.URL.Query())
			if e != nil {
				httpError(w, 400, e.Error())
				return
			}
			http.Redirect(w, r, "/app/me/agents#runtime="+id, http.StatusSeeOther)
			return
		case strings.HasPrefix(r.URL.Path, runtimeOpen):
			s.runtimeOpenPage(w, r, pid)
			return
		}
	}
	name := "runtime_list"
	args := map[string]any{}
	if r.URL.Path != runtimePath {
		httpError(w, 404, "not found")
		return
	}
	switch r.Method {
	case http.MethodGet:
	case http.MethodPost:
		if !sameOrigin(r) {
			httpError(w, 403, "cross-site request refused")
			return
		}
		// Prompts can contain 20,000 Unicode characters. Keep the
		// smaller limit for ordinary agent-grant requests.
		if !readJSONBodyLimit(w, r, &args, 512<<10) {
			return
		}
		if args == nil {
			httpError(w, 400, "a JSON object")
			return
		}
		name = asString(args["action"])
		delete(args, "action")
	default:
		httpError(w, 405, "GET or POST")
		return
	}
	if scope, ok := sessionToolScope[name]; ok && scope != "fleet:read" {
		if e := s.authorize(fleetPrincipal{Person: pid, Actor: pid}, scope, ""); e != nil {
			httpError(w, 403, "outside this account's permissions")
			return
		}
	}
	result, e := s.runtimeCommand(r, pid, name, args, true)
	if e != nil {
		status := 400
		if errors.Is(e, runtimeConflict) {
			status = 409
		}
		httpError(w, status, e.Error())
		return
	}
	writeJSON(w, 200, result)
}

func (s *Server) handleRuntimeStats(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	if r.Method != "GET" {
		httpError(w, 405, "GET")
		return
	}
	days := 28
	switch r.URL.Query().Get("days") {
	case "", "28":
	case "7":
		days = 7
	default:
		httpError(w, 400, "choose 7 or 28 complete days")
		return
	}
	end := time.Now().UTC().Truncate(24 * time.Hour)
	start := end.AddDate(0, 0, -days)
	rows, e := s.Store.RuntimeDemand(start, end)
	if e != nil {
		httpError(w, 500, "aggregate unavailable")
		return
	}
	names := make(map[string]string)
	for _, p := range runtimePresets {
		names[p.ID] = p.Name
	}
	writeJSON(w, 200, map[string]any{"start": start, "end_exclusive": end, "minimum_people": 5, "suppressed": -1, "counts": rows, "names": names})
}

func runtimeDecode(args map[string]any, dst any) error {
	b, e := json.Marshal(args)
	if e != nil || len(b) > 65536 {
		return errors.New("invalid runtime input")
	}
	dec := json.NewDecoder(bytes.NewReader(b))
	dec.DisallowUnknownFields()
	if dec.Decode(dst) != nil {
		return errors.New("unexpected or invalid runtime input")
	}
	return nil
}

func (s *Server) runtimeCommand(r *http.Request, pid, name string, args map[string]any, web bool) (any, error) {
	ctx, cancel := context.WithTimeout(r.Context(), 40*time.Second)
	defer cancel()
	d, e := s.runtimeLoad(pid)
	if e != nil {
		return nil, e
	}
	if !web {
		for k := range args {
			if strings.EqualFold(k, "secret") || strings.EqualFold(k, "token") {
				return nil, errors.New("enter keys only in the console")
			}
		}
	}
	if name != "runtime_list" && s.hubSeal() == nil {
		return nil, errors.New("runtime encryption is unavailable")
	}
	id := asString(args["id"])
	ticket := asString(args["ticket"])
	p, waiting := d.Pending[ticket]
	switch name {
	case "livepage_save", "livepage_read", "livepage_status":
		return s.runtimeDirectPage(ctx, pid, d, name, args)
	case "runtime_list":
		return s.runtimeList(pid, d, web), nil
	case "runtime_preview":
		ref := asString(args["profile"])
		profile, _, e := s.runtimeProfileFor(pid, ref)
		if e != nil {
			return nil, e
		}
		place, engine, e := s.runtimePlacement(pid, profile, asString(args["text"]), time.Now())
		if e != nil {
			return nil, e
		}
		return map[string]any{"profile": ref, "agent": profile.Agent, "model": profile.Model, "site": runnerSiteWord(place), "engine": engine, "tools": profile.Tools}, nil
	case "runtime_save":
		var profile runtimeProfile
		if e = runtimeDecode(args, &profile); e != nil {
			return nil, e
		}
		if profile.Pins != nil {
			return nil, errors.New("pins are assigned by the runtime")
		}
		if profile.Name == "livepage" {
			return nil, errors.New("choose a new profile name. livepage is reserved")
		}
		return s.runtimeProfileSave(pid, d, profile)
	case "runtime_connect":
		var in struct{ ID, Preset, URL, Auth, Secret string }
		if e = runtimeDecode(args, &in); e != nil {
			return nil, e
		}
		c, e := runtimeTarget(in.ID, in.Preset, in.URL, in.Auth)
		if e != nil {
			return nil, e
		}
		if !s.runtimeClientReady(c) {
			return nil, errors.New("this provider needs an OAuth application configured by the administrator")
		}
		if !s.runtimeRemoteOK(c) {
			return nil, errors.New("remote MCP is paused")
		}
		if c.Auth == "tokenman" {
			if !web {
				return map[string]string{"continue_url": s.oauthIssuer(r) + "/app/me/agents#livepage", "status": "consent_required"}, nil
			}
			return nil, errors.New("use LivePage activation")
		}
		if !web && in.Secret != "" {
			return nil, errors.New("use the console")
		}
		if in.Secret != "" {
			if e = runtimeValidateSecret(c.Auth, in.Secret); e != nil {
				return nil, e
			}
			c.Secret = in.Secret
		}
		if prev, exists := d.Connections[c.ID]; exists && (prev.URL != c.URL || prev.Preset != c.Preset || (prev.Auth != "none" && c.Auth == "none")) {
			return nil, errors.New("disconnect the previous service before replacing it")
		}
		ticket, e = d.stage(c)
		if e != nil {
			return nil, e
		}
		if c.Auth == "none" || c.Secret != "" {
			return s.runtimeStageTools(ctx, pid, d, ticket)
		}
		if e = s.runtimeSave(pid, d); e != nil {
			return nil, e
		}
		return map[string]string{"ticket": ticket, "continue_url": s.oauthIssuer(r) + "/app/me/agents#runtime=" + ticket, "status": "authorization_required"}, nil
	case "runtime_test":
		if ticket == "" {
			c, ok := d.Connections[id]
			if !ok {
				return nil, errors.New("unknown connection")
			}
			c, e = s.runtimeRefresh(ctx, pid, c)
			if e != nil {
				return nil, e
			}
			if c.ID == "livepage" {
				return s.testRuntimeLivePage(ctx, c)
			}
			list, e := s.runtimeDiscover(ctx, c)
			if e != nil {
				return nil, e
			}
			for n := range c.Tools {
				if _, e = approvedRuntimeTools(c, list, []string{n}); e != nil {
					return nil, e
				}
			}
			return map[string]any{"status": "ok", "available": len(list), "approved": len(c.Tools)}, nil
		}
		if !web || !waiting {
			return nil, errors.New("open your pending connection in the browser")
		}
		c := p.Connection
		if !s.runtimeRemoteOK(c) {
			return nil, errors.New("remote MCP is paused")
		}
		if c.Secret == "" && c.Auth != "none" {
			if args["authorize"] != true {
				return map[string]any{"status": "authorization_required", "id": c.ID, "endpoint": c.URL, "auth": c.Auth, "ticket": ticket}, nil
			}
			if c.Auth == "oauth" {
				origin := strings.TrimRight(s.oauthIssuer(r), "/")
				if origin == "" || (origin != strings.TrimRight(s.FleetPublicURL, "/") && origin != strings.TrimRight(s.MCPPublicURL, "/")) {
					return nil, errors.New("configure the public Tokenman URL")
				}
				return s.runtimeBeginOAuth(ctx, pid, d, ticket, origin)
			}
			secret := asString(args["secret"])
			if e = runtimeValidateSecret(c.Auth, secret); e != nil {
				return nil, e
			}
			p.Connection.Secret = secret
			d.Pending[ticket] = p
		}
		return s.runtimeStageTools(ctx, pid, d, ticket)
	case "runtime_confirm":
		if !waiting || (!web && p.Connection.Auth != "none") {
			return nil, errors.New("use the browser to finish an authenticated connection")
		}
		var in struct {
			Ticket string
			Tools  map[string]string
		}
		if e = runtimeDecode(args, &in); e != nil {
			return nil, e
		}
		if !s.runtimeRemoteOK(p.Connection) {
			return nil, errors.New("remote MCP is paused")
		}
		return s.runtimeApprove(ctx, pid, d, ticket, in.Tools)
	case "runtime_disconnect":
		c, ok := d.Connections[id]
		for k, v := range d.Pending {
			if v.Connection.ID == id {
				delete(d.Pending, k)
				ok = true
			}
		}
		if !ok {
			return nil, errors.New("unknown connection")
		}
		delete(d.Connections, id)
		if e = s.runtimeSave(pid, d); e != nil {
			return nil, e
		}
		s.runtimeChanged(pid, d)
		result := map[string]any{"disconnected": true}
		if c.Auth == "tokenman" {
			result["remote_revoked"] = s.runtimeRevokePartner(ctx, c)
		}
		if c.Auth == "oauth" {
			result["remote_revocation"] = "Revoke access at the provider as well to remove its grant."
		}
		return result, nil
	case "runtime_signup":
		if web {
			if !s.settingOn(runtimeSignupKey) {
				return nil, errors.New("LivePage activation is paused")
			}
			return s.runtimeSignup(ctx, pid, d, args["consent"] == true)
		}
	case "runtime_run":
		if web {
			if !runtimeRefRE.MatchString(asString(args["profile"])) {
				return nil, errors.New("choose a saved profile version")
			}
			p := fleetPrincipal{Person: pid, Actor: pid}
			if e = s.authorize(p, "worker:start", ""); e != nil {
				return nil, e
			}
			if e = s.authorize(p, "runtime:use", ""); e != nil {
				return nil, e
			}
			if !s.taskRunnerFor(pid) {
				return nil, errors.New("cloud runner unavailable")
			}
			return s.runnerNew(r, p, map[string]any{"items": []any{map[string]any{"text": args["text"], "profile": args["profile"]}}, "idempotency_key": args["idempotency_key"]})
		}
	}
	return nil, errors.New("unknown runtime action")
}

func (s *Server) runtimePlacement(pid string, p runtimeProfile, text string, now time.Time) (string, string, error) {
	if !s.taskRunnerFor(pid) {
		return "", "", errors.New("cloud runtime unavailable for this account")
	}
	engine := p.Engine
	if engine == "auto" {
		engine = ""
	}
	placed, chosen, _, _ := s.runnerPlaceTurn(pid, p.Agent, p.Site, engine, text, now)
	if (p.Site != "auto" && p.Site != runnerSiteWord(placed)) || (engine != "" && chosen != engine) {
		return "", "", errors.New("requested region or engine is unavailable. Choose a supported configuration")
	}
	if state, e := s.personBudgetState(pid, now); e != nil {
		return "", "", errors.New("budget unavailable")
	} else if state.Over {
		return "", "", errors.New("model quota exhausted")
	}
	return placed, chosen, nil
}
