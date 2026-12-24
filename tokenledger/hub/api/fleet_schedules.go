package api

import (
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"regexp"
	"strings"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/schedule"
)

const SchedulesPath = "/v1/schedules"
const NodeSchedulesPath = "/v1/node/schedules"

type scheduleRequest struct {
	StartPaused bool               `json:"start_paused,omitempty"`
	Profile     *string            `json:"profile,omitempty"`
	Adopt       string             `json:"adopt,omitempty"`
	Action      string             `json:"action"`
	ID          string             `json:"id,omitempty"`
	Key         string             `json:"idempotency_key,omitempty"`
	Revision    int64              `json:"revision,omitempty"`
	Name        *string            `json:"name,omitempty"`
	Prompt      *string            `json:"prompt,omitempty"`
	Agent       *string            `json:"agent,omitempty"`
	Model       *string            `json:"model,omitempty"`
	// MCP is the servers each run starts: [] only the fleet's own, ["*"] every
	// server the login has (the default; stored as no list), absent unchanged.
	MCP         *[]string          `json:"mcp,omitempty"`
	At          *string            `json:"at,omitempty"`
	Cron        *string            `json:"cron,omitempty"`
	Timezone    *string            `json:"timezone,omitempty"`
	Delivery    *schedule.Delivery `json:"delivery,omitempty"`
	Repo        *string            `json:"repo,omitempty"`
	Site        *string            `json:"site,omitempty"`
	// Engine is the task runner's engine: auto (the rule on the prompt) · light · full
	Engine *string `json:"engine,omitempty"`
	// Push is when the WeChat card goes: every · change (only when the result
	// changed) · never. It sets delivery.wechat and the spec's notify together.
	Push *string `json:"push,omitempty"`
}

func scheduleHash(parts ...string) string {
	v := sha256.Sum256([]byte(strings.Join(parts, "\x00")))
	return hex.EncodeToString(v[:])[:32]
}
func scheduleError(w http.ResponseWriter, e error) {
	status := http.StatusBadRequest
	switch {
	case errors.Is(e, sql.ErrNoRows):
		status = 404
	case errors.Is(e, store.ErrScheduleLimit):
		status = 429
		if why := store.ScheduleLimitReason(e); why != "" {
			// the same words as ever, plus which limit held it (running ·
			// parallel · daily · interval · …): an older reader ignores the key
			writeJSON(w, status, map[string]string{"error": e.Error(), "reason": why})
			return
		}
	case errors.Is(e, store.ErrScheduleConflict):
		status = 409
	}
	httpError(w, status, e.Error())
}

// scheduleDeferred is a 429 at admission that is not the store's limit — the
// person's budget, the member's sessions, the owner's work line — with the
// reason the node's log names.
func scheduleDeferred(w http.ResponseWriter, reason, msg string) {
	writeJSON(w, 429, map[string]string{"error": msg, "reason": reason})
}

func (s *Server) handleSchedules(w http.ResponseWriter, r *http.Request) {
	owner := principalOf(r.Context())
	if owner == "" {
		httpError(w, 401, "sign in to manage your schedules")
		return
	}
	if r.Method == http.MethodPost && !sameOrigin(r) {
		httpError(w, 403, "cross-site request refused")
		return
	}
	if r.Method == http.MethodPost {
		s.ensurePerson(r)
	}
	s.scheduleRequest(w, r, owner, nil)
}
func (s *Server) handleNodeSchedules(w http.ResponseWriter, r *http.Request) {
	ep, hash, ok := s.nodeEndpointOr(w, r, "node identity required", "unknown node")
	if !ok {
		return
	}
	host, login := s.nodeIdentity(ep)
	owner, e := s.nodeLoginPrincipal(ep.ID, host, login)
	if e != nil || owner == "" {
		httpError(w, 403, "this login has no Tokenman owner")
		return
	}
	if a := r.Header.Get(workerAssertHeader); a != "" {
		c, e := verifyWorkerAssertion(a, hash, time.Now())
		if e != nil {
			httpError(w, 401, "invalid worker identity")
			return
		}
		fl, e := s.Store.Fleet(c.FleetUUID)
		if e != nil || fl.EndpointID != ep.ID {
			httpError(w, 404, "session does not belong to this login")
			return
		}
	}
	if r.URL.Path == NodeSchedulesPath+"/admit" || r.URL.Path == NodeSchedulesPath+"/finish" {
		s.scheduleRunRequest(w, r, owner, ep)
		return
	}
	s.scheduleRequest(w, r, owner, ep)
}
func (s *Server) scheduleRequest(w http.ResponseWriter, r *http.Request, owner string, ep *store.Endpoint) {
	w.Header().Set("Cache-Control", "no-store")
	if r.Method == http.MethodGet {
		if fid := r.URL.Query().Get("session_id"); fid != "" {
			runs, err := s.Store.ScheduleSessions(owner)
			if err != nil {
				scheduleError(w, err)
				return
			}
			run, ok := runs[fid]
			if !ok || (ep != nil && run.Endpoint != ep.ID) {
				httpError(w, 404, "no scheduled run for this session")
				return
			}
			writeJSON(w, 200, map[string]any{"run": run})
			return
		}
		if r.URL.Query().Get("preview") == "1" {
			q := r.URL.Query()
			spec := schedule.Spec{ID: "schedule-preview", Revision: 1, Name: "preview", Prompt: "preview", At: q.Get("at"), Cron: q.Get("cron"), Timezone: q.Get("timezone")}
			if spec.Timezone == "" {
				spec.Timezone = "Asia/Shanghai"
			}
			next, err := schedule.Preview(spec, time.Now())
			if err != nil {
				scheduleError(w, err)
				return
			}
			writeJSON(w, 200, map[string]any{"next_run": next.Unix(), "timezone": spec.Timezone})
			return
		}
		if id := r.URL.Query().Get("id"); id != "" {
			row, e := s.Store.Schedule(owner, id)
			if e != nil {
				scheduleError(w, e)
				return
			}
			runs, e := s.Store.ScheduleRuns(owner, id)
			if e != nil {
				scheduleError(w, e)
				return
			}
			for i := range runs {
				var d map[string]any
				_ = json.Unmarshal(runs[i].Delivery, &d)
				if d == nil {
					d = map[string]any{}
				}
				if n, _ := s.Store.Notice("nt-schedule-" + runs[i].ID); n != nil {
					d["wechat"] = n.State
					if n.Channel != "" {
						d["wechat_channel"] = n.Channel
					}
					if n.State == "sent" && n.Channel == viaMail {
						// sent, but not on WeChat: say so, or an agent reading
						// "wechat: sent" tells the person to look in WeChat
						d["wechat"] = "sent_by_email"
					}
				}
				if n, _ := s.Store.Notice("np-schedule-" + runs[i].ID); n != nil && d["livepage"] == nil {
					d["livepage"] = n.State
				}
				runs[i].Delivery, _ = json.Marshal(d)
			}
			writeJSON(w, 200, map[string]any{"schedule": s.scheduleView(row), "runs": runs})
			return
		}
		rows, e := s.Store.Schedules(owner)
		if e != nil {
			scheduleError(w, e)
			return
		}
		out := []any{}
		// others: the same owner's schedules on their other logins, in full
		// and editable by id from this one — same principal, same limits (task
		// PVG9). They stay out of "schedules" so a node that reads only that
		// list still sees just what runs here.
		others := []scheduleOther{}
		used := map[string]int{"tasks": 0, "daily_slots": 0}
		for _, row := range rows {
			slots := row.Slots
			used["tasks"]++
			used["daily_slots"] += slots
			if ep == nil || row.Endpoint == ep.ID {
				out = append(out, s.scheduleView(row))
				continue
			}
			view, _ := s.scheduleView(row).(store.Schedule)
			others = append(others, scheduleOther{Schedule: view, ID: row.Spec.ID, Name: row.Spec.Name,
				Cron: row.Spec.Cron, At: row.Spec.At, Timezone: row.Spec.Timezone, Enabled: row.Spec.Enabled, Slots: slots,
				Online: s.scheduleOnline(r.Context(), row.Endpoint), Pending: row.SyncState == "pending"})
		}
		unread, _ := s.Store.ScheduleUnread(owner)
		lim := s.scheduleLimitsFor(owner)
		resp := map[string]any{"schedules": out, "unread": unread, "used": used,
			"limits": map[string]int{"tasks": lim.Tasks, "daily_slots": lim.DailySlots, "daily_starts": lim.DailyStarts, "concurrent": lim.MaxRunning(),
				"run_minutes": lim.RunCeiling(), "idle_minutes": lim.RunIdle()}}
		if ep != nil {
			resp["others"] = others
		}
		writeJSON(w, 200, resp)
		return
	}
	if r.Method != http.MethodPost {
		httpError(w, 405, "GET or POST")
		return
	}
	var in scheduleRequest
	dec := json.NewDecoder(http.MaxBytesReader(w, r.Body, 256<<10))
	dec.DisallowUnknownFields()
	if e := dec.Decode(&in); e != nil {
		scheduleError(w, e)
		return
	}
	if ep != nil && in.Profile != nil {
		httpError(w, 403, "cloud profiles are configured in the console or over MCP")
		return
	}
	if in.StartPaused && (in.Action != "create" || in.Profile == nil || *in.Profile == "") {
		httpError(w, 400, "start_paused requires a new cloud profile schedule")
		return
	}
	if !idemRE.MatchString(in.Key) {
		httpError(w, 400, "idempotency_key required")
		return
	}
	if in.Action == "read" {
		if _, e := s.Store.Schedule(owner, in.ID); e != nil {
			scheduleError(w, e)
			return
		}
		if e := s.Store.ScheduleRead(owner, in.ID); e != nil {
			scheduleError(w, e)
			return
		}
		writeJSON(w, 200, map[string]bool{"ok": true})
		return
	}
	raw, _ := json.Marshal(in)
	var row store.Schedule
	var e error
	if in.Action == "create" {
		if in.ID != "" || in.Revision != 0 {
			httpError(w, 400, "create assigns its own id and revision")
			return
		}
		row.Spec = schedule.Spec{Entry: in.Adopt, ID: "schedule-" + scheduleHash(owner, in.Key), Revision: 1, Enabled: !in.StartPaused, Timezone: "Asia/Shanghai"}
		if ep != nil {
			row.Endpoint = ep.ID
			row.Hostname, row.Login = s.nodeIdentity(ep)
		}
	} else {
		if in.Adopt != "" {
			httpError(w, 400, "adopt is only accepted on create")
			return
		}
		row, e = s.Store.Schedule(owner, in.ID)
		if e != nil {
			scheduleError(w, e)
			return
		}
		if row.Spec.Profile != "" {
			if ep != nil {
				httpError(w, 403, "cloud profile")
				return
			}
			if g := agentGrantOf(r.Context()); g != nil && !hasString(g.Scopes, "runtime:use") {
				httpError(w, 403, "runtime:use required")
				return
			}
		}
		// A node edits any schedule of its login's owner, wherever it runs:
		// the row above was read by (owner, id), so another person's id is a
		// 404, and the save keeps the holding endpoint — an edit never moves it.
		if in.Action == "run-now" {
			if row.Endpoint != "" && !s.scheduleOnline(r.Context(), row.Endpoint) {
				httpError(w, 409, fmt.Sprintf("run-now refused: %s on %s, the login that holds this schedule, is offline; a run starts only there — try again when it is back", row.Login, row.Hostname))
				return
			}
			if row.Spec.Deleted || row.SyncState != "synced" {
				httpError(w, 409, "schedule is not ready")
				return
			}
			run := "manual-" + scheduleHash(owner, in.Key)
			if row.Endpoint == taskRunnerEndpoint {
				// on the shared task runner: the hub starts it itself
				out, e := s.runnerScheduleRunNow(row, run, time.Now())
				if e != nil {
					scheduleError(w, e)
					return
				}
				writeJSON(w, 200, out)
				return
			}
			if e = s.Store.ScheduleManual(owner, row.Spec.ID, run, time.Now()); e != nil {
				scheduleError(w, e)
				return
			}
			out, e := s.scheduleSend(r.Context(), row, "run-now", run)
			if e != nil {
				scheduleError(w, e)
				return
			}
			writeJSON(w, 200, out)
			return
		}
		row.Spec.Revision = in.Revision + 1
	}
	if in.Name != nil {
		row.Spec.Name = *in.Name
	}
	if in.Prompt != nil {
		row.Spec.Prompt = *in.Prompt
	}
	if in.Agent != nil {
		row.Spec.Agent = *in.Agent
	}
	if in.Model != nil {
		row.Spec.Model = strings.ToLower(strings.TrimSpace(*in.Model))
	}
	if in.MCP != nil {
		row.Spec.MCP = append([]string{}, *in.MCP...)
		if len(row.Spec.MCP) == 1 && row.Spec.MCP[0] == "*" {
			row.Spec.MCP = nil
		}
		// the shared task runner has no login's servers to choose from: said,
		// never stored and ignored
		if row.Spec.MCP != nil && (row.Endpoint == taskRunnerEndpoint || (row.Endpoint == "" && s.taskRunnerFor(owner))) {
			httpError(w, 400, "mcp is for a schedule that runs on your own machine; this one runs on the shared task runner")
			return
		}
	}
	if in.Site != nil {
		// auto is the default and is stored as nothing (a spec without a site reads auto)
		row.Spec.Site = strings.ToLower(strings.TrimSpace(*in.Site))
		if row.Spec.Site == runnerSiteAuto {
			row.Spec.Site = ""
		}
	}
	// A model each run starts on (opus · sonnet · haiku): the hub's
	// fleet.mcp_models allowlist, held whenever the model or the agent changes;
	// none ⇒ the machine's default, byte for byte. A model is a Claude Code
	// session's: no agent named ⇒ claude, said in the spec.
	if row.Spec.Model != "" && (in.Model != nil || in.Agent != nil) {
		if _, f := s.checkMCPModel(row.Spec.Agent, row.Spec.Model); f != nil {
			httpError(w, 400, f.Message)
			return
		}
		if row.Spec.Agent == "" {
			row.Spec.Agent = "claude"
		}
	}
	if in.At != nil {
		row.Spec.At = *in.At
		row.Spec.Cron = ""
	}
	if in.Cron != nil {
		row.Spec.Cron = *in.Cron
		row.Spec.At = ""
	}
	if in.At != nil && in.Cron != nil && *in.At != "" && *in.Cron != "" {
		httpError(w, 400, "at and cron are mutually exclusive")
		return
	}
	if in.Timezone != nil {
		row.Spec.Timezone = *in.Timezone
	}
	if in.Delivery != nil {
		row.Spec.Delivery = *in.Delivery
	}
	if in.Repo != nil {
		row.Spec.Repo = *in.Repo
	}
	if in.Push != nil {
		switch strings.ToLower(strings.TrimSpace(*in.Push)) {
		case "every":
			row.Spec.Delivery.WeChat, row.Spec.Notify = true, ""
		case "change":
			row.Spec.Delivery.WeChat, row.Spec.Notify = true, "change"
		case "never":
			row.Spec.Delivery.WeChat, row.Spec.Notify = false, ""
		default:
			httpError(w, 400, "push is every, change or never")
			return
		}
	} else if in.Action == "create" && row.Spec.Delivery.WeChat && scheduleWatchesChange(row.Spec.Prompt) {
		row.Spec.Notify = "change" // monitoring, prices, alerts: a card when something changed
	}
	if in.Engine != nil {
		eng, f := parseRunnerEngine(*in.Engine)
		if f != nil {
			httpError(w, 400, f.(*FleetFault).Message)
			return
		}
		row.Spec.Engine, row.Spec.EngineSet = eng, eng != ""
	}
	if in.Action == "create" || in.Action == "update" {
		if in.Profile != nil {
			row.Spec.Profile = *in.Profile
		}
		if row.Spec.Profile != "" {
			if !s.taskRunnerFor(owner) || (row.Endpoint != "" && row.Endpoint != taskRunnerEndpoint) {
				httpError(w, 409, "cloud runner unavailable for this schedule")
				return
			}
			if in.Agent != nil || in.Model != nil || in.Site != nil || in.Engine != nil || row.Spec.Repo != "" || row.Spec.Entry != "" {
				httpError(w, 400, "a profile supplies agent, model, site and engine")
				return
			}
			if g := agentGrantOf(r.Context()); g != nil && !hasString(g.Scopes, "runtime:use") {
				httpError(w, 403, "runtime:use required")
				return
			}
			p, _, e := s.runtimeProfileFor(owner, row.Spec.Profile)
			if e != nil {
				scheduleError(w, e)
				return
			}
			row.Spec.Agent, row.Spec.Model, row.Spec.Site = p.Agent, p.Model, p.Site
			if p.Site == "auto" {
				row.Spec.Site = ""
			}
			row.Spec.Engine, row.Spec.EngineSet = p.Engine, p.Engine != "auto"
			if !row.Spec.EngineSet {
				row.Spec.Engine = ""
			}
			if row.Spec.Delivery.LivePage && !hasString(p.Tools["livepage"], "save_private_page") {
				httpError(w, 400, "enable save_private_page in this profile for LivePage delivery")
				return
			}
		}
		row.Spec.Engine = scheduleEngine(row.Spec)
	}
	switch in.Action {
	case "create", "update":
	case "pause":
		row.Spec.Enabled = false
	case "resume":
		row.Spec.Enabled = true
	case "delete":
		row.Spec.Deleted = true
		row.Spec.Enabled = false
	default:
		httpError(w, 400, "unknown action")
		return
	}
	if _, e = schedule.Validate(row.Spec); e != nil {
		scheduleError(w, e)
		return
	}
	row, e = s.Store.SaveScheduleWithin(s.scheduleLimitsFor(owner), owner, in.Key, string(raw), row, in.Revision, time.Now())
	if e != nil {
		scheduleError(w, e)
		return
	}
	_ = s.Store.HubAudit(owner, "schedule."+in.Action, row.Spec.ID, "accepted", "", time.Now())
	// Installing a definition can be retried after an interrupted request: the
	// node compares full documents and revisions. No run is started by this loop.
	if row.SyncState == "pending" {
		s.installSchedule(r.Context(), row)
		row, _ = s.Store.Schedule(owner, row.Spec.ID)
	}
	writeJSON(w, 200, map[string]any{"action": in.Action, "schedule": s.scheduleView(row)})
}

// scheduleLimitsFor is the limits owner's schedules are held to: the
// operator's override (CCQUOTA_FLEET_SCHEDULE_LIMITS) else the defaults. The
// store's checks and the list's "limits" both read it, so what a person is
// shown is what is enforced.
func (s *Server) scheduleLimitsFor(owner string) store.ScheduleLimits {
	return s.ScheduleLimits.For(owner)
}

// scheduleOther is a schedule of the same owner on another login, as a node's
// list shows it: the row in full (spec, machine, login, sync state — what a
// row of "schedules" carries) plus the flat fields an older reader knows.
// Online is whether the holding login is connected now; Pending, that the
// latest edit has not reached it yet (it is delivered when it reconnects).
type scheduleOther struct {
	store.Schedule
	Online   bool   `json:"online"`
	Pending  bool   `json:"pending"`
	ID       string `json:"id"`
	Name     string `json:"name"`
	Cron     string `json:"cron,omitempty"`
	At       string `json:"at,omitempty"`
	Timezone string `json:"timezone"`
	Enabled  bool   `json:"enabled"`
	Slots    int    `json:"slots"`
}

func (s *Server) scheduleView(row store.Schedule) any {
	if row.Endpoint == taskRunnerEndpoint {
		// the hub is its clock: nothing on a node to observe
		row.Observed = []byte(`{"runner":true}`)
		return s.schedulePausedView(row)
	}
	// Use the existing heartbeat as the live read, with an explicit observed time.
	nodes, _ := s.Store.Nodes()
	var observedAt *time.Time
	for _, n := range nodes {
		if n.Hostname != row.Hostname || n.LastHeartbeat == nil || (observedAt != nil && !n.LastHeartbeat.After(*observedAt)) {
			continue
		}
		var hb struct {
			Services []map[string]any `json:"services"`
		}
		if json.Unmarshal([]byte(n.StatusJSON), &hb) != nil {
			continue
		}
		for _, svc := range hb.Services {
			entry := row.Spec.Entry
			if entry == "" {
				entry = row.Spec.ID
			}
			if svc["name"] == entry && svc["login"] == row.Login {
				for _, key := range []string{"last_line", "last_error"} {
					if v, ok := svc[key].(string); ok {
						svc[key] = redactLogLine(v)
					}
				}
				svc["observed_at"] = n.LastHeartbeat
				svc["stale"] = time.Since(*n.LastHeartbeat) > 2*time.Minute
				row.Observed, _ = json.Marshal(svc)
				observedAt = n.LastHeartbeat
			}
		}
	}
	if observedAt == nil {
		var o map[string]any
		_ = json.Unmarshal(row.Observed, &o)
		if o == nil {
			o = map[string]any{}
		}
		o["stale"] = true
		row.Observed, _ = json.Marshal(o)
	}
	return s.schedulePausedView(row)
}
func (s *Server) scheduleTarget(ctx context.Context, row store.Schedule) (store.FleetRow, error) {
	own, e := s.ownScope(row.Owner)
	if e != nil {
		return store.FleetRow{}, e
	}
	if !own(row.Hostname, row.Login) {
		return store.FleetRow{}, errors.New("schedule login no longer belongs to you")
	}
	if c := s.nodes.get(row.Endpoint); c != nil {
		// a model (schedule_model_v1): an older runtime would drop the field
		// and run the default — never sent there, it waits for the upgrade;
		// an MCP list (schedule_mcp_v1) the same
		if !c.canSchedule || (row.Spec.Agent != "" && !c.canScheduleAgent) || (row.Spec.Model != "" && !c.canScheduleModel) ||
			(row.Spec.MCP != nil && !c.canScheduleMCP) {
			return store.FleetRow{}, errors.New("runtime upgrade pending")
		}
	} else if peer, ok := s.peerOf(ctx, row.Endpoint); !ok || !peer.HasCap(schedule.Capability) || (row.Spec.Agent != "" && !peer.HasCap(schedule.AgentCapability)) ||
		(row.Spec.Model != "" && !peer.HasCap(schedule.ModelCapability)) || (row.Spec.MCP != nil && !peer.HasCap(schedule.MCPCapability)) {
		return store.FleetRow{}, errors.New("runtime offline or upgrade pending")
	}
	return store.FleetRow{EndpointID: row.Endpoint, Hostname: row.Hostname, OSUser: row.Login, Present: true}, nil
}
func (s *Server) scheduleSend(ctx context.Context, row store.Schedule, action, run string) (map[string]any, error) {
	target, e := s.scheduleTarget(ctx, row)
	if e != nil {
		return nil, e
	}
	// the runtime's form: never a field only the task runner reads (an older
	// runtime refuses the whole schedule for one it does not know)
	body := map[string]any{"login": row.Login, "action": action, "schedule": schedule.ForNode(row.Spec)}
	if run != "" {
		body["run_id"] = run
	}
	b, _ := json.Marshal(body)
	key := fmt.Sprintf("schedule-%s-%d-%s-%s", row.Spec.ID, row.Spec.Revision, action, run)
	key = scheduleHash(key)
	op := store.FleetOperation{ID: "schedule-" + key, Actor: row.Owner, Idem: key, Action: "schedule_control", Request: string(b), Status: "pending", Created: time.Now(), Updated: time.Now(), TaskOwner: row.Owner}
	e = s.Store.InsertFleetOperation(op)
	if e != nil && !errors.Is(e, store.ErrIdemTaken) {
		return nil, e
	}
	if e != nil {
		prior, err := s.Store.FleetOperationByIdem(row.Owner, key)
		if err != nil {
			return nil, err
		}
		op = prior
		if prior.Status == "succeeded" {
			return operationView(prior), nil
		}
	}
	status, result := s.sendWrite(ctx, target, op, map[string]any{"operation_id": op.ID, "fleet_id": "", "action": op.Action, "params": body, "actor": row.Owner})
	if e = s.Store.UpdateFleetOperation(op.ID, status, result, time.Now()); e != nil {
		return nil, e
	}
	op, e = s.Store.FleetOperation(op.ID)
	if e != nil {
		return nil, e
	}
	if status != "succeeded" {
		return operationView(op), errors.New(scheduleRefusal(action, status, result))
	}
	return operationView(op), nil
}

// scheduleRefusal is the sync note for a send the runtime did not confirm: its
// own words when it gave some (`runtime refused apply (REFUSED): schedule:
// unsupported schedule fields: engine`), else the raw result as before.
func scheduleRefusal(action, status, result string) string {
	var r struct {
		Error struct {
			Code    string `json:"code"`
			Message string `json:"message"`
		} `json:"error"`
	}
	if json.Unmarshal([]byte(result), &r) == nil && strings.TrimSpace(r.Error.Message) != "" {
		verb := "has not confirmed"
		if status == "failed" {
			verb = "refused"
		}
		msg := strings.Join(strings.Fields(r.Error.Message), " ")
		if r.Error.Code != "" {
			return fmt.Sprintf("runtime %s %s (%s): %s", verb, action, r.Error.Code, redactLogLine(msg))
		}
		return fmt.Sprintf("runtime %s %s: %s", verb, action, redactLogLine(msg))
	}
	return fmt.Sprintf("runtime has not confirmed %s: %s", action, redactLogLine(result))
}

// scheduleOnline says whether endpoint has a link now, here or on a sibling
// replica. The shared task runner is the hub itself.
func (s *Server) scheduleOnline(ctx context.Context, endpoint string) bool {
	if endpoint == taskRunnerEndpoint || s.nodes.get(endpoint) != nil {
		return true
	}
	_, ok := s.peerOf(ctx, endpoint)
	return ok
}

// scheduleCapable says whether endpoint's link (here or on a sibling replica)
// says it takes schedules.
func (s *Server) scheduleCapable(ctx context.Context, endpoint string) bool {
	if c := s.nodes.get(endpoint); c != nil {
		return c.canSchedule
	}
	peer, ok := s.peerOf(ctx, endpoint)
	return ok && peer.HasCap(schedule.Capability)
}

// scheduleEndpoint is the link of (host, login) a schedule goes to: the one
// that takes schedules — never the machine program's, which on a person's
// pod runs as the same login — else "" (wait for it to come up).
func (s *Server) scheduleEndpoint(ctx context.Context, host, login string) string {
	nodes, _ := s.Store.Nodes()
	for _, n := range nodes {
		if n.Hostname == host && n.OSUser == login && s.scheduleCapable(ctx, n.EndpointID) {
			return n.EndpointID
		}
	}
	return ""
}

func (s *Server) installSchedule(ctx context.Context, row store.Schedule) {
	if s.runnerScheduleInstall(&row) {
		return
	}
	if row.Endpoint == "" {
		if !s.holdsLogin(row.Owner) {
			s.placePrincipalRuntime(row.Owner, "", row.Owner, true)
		}
		home, e := s.homePick(row.Owner, "", time.Now())
		if e == nil && home.Machine == nil {
			// their pod asleep (claude-fleet#5794): woken, installed on a later pass
			s.wakePersonPods(row.Owner, "", "schedule", time.Now())
		}
		if e != nil || home.Machine == nil {
			_ = s.Store.ScheduleSynced(row, "pending", "正在准备你的运行环境", "{}")
			return
		}
		login, ok, e := s.homeLoginFor(row.Owner, home.Machine.Hostname)
		if e != nil || !ok {
			return
		}
		if ep := s.scheduleEndpoint(ctx, home.Machine.Hostname, login); ep != "" {
			if s.Store.BindSchedule(row, ep, home.Machine.Hostname, login) == nil {
				row.Endpoint, row.Hostname, row.Login = ep, home.Machine.Hostname, login
			}
		}
	} else if !s.scheduleCapable(ctx, row.Endpoint) {
		// Bound to a link that cannot take a schedule — on a person's pod the
		// machine program runs AS the login, so its roster row matched first
		// (2026-12-02): move it to that login's own link when one can.
		if ep := s.scheduleEndpoint(ctx, row.Hostname, row.Login); ep != "" && ep != row.Endpoint {
			if s.Store.RebindSchedule(row, row.Endpoint, ep) == nil {
				row.Endpoint = ep
			}
		}
	}
	if row.Endpoint == "" {
		return
	}
	out, e := s.scheduleSend(ctx, row, "apply", "")
	if e != nil {
		_ = s.Store.ScheduleSynced(row, "pending", clipText(e.Error(), 300), "{}")
		return
	}
	b, _ := json.Marshal(out)
	_ = s.Store.ScheduleSynced(row, "synced", "", string(b))
}

// RunScheduleInstalls reconciles requested definitions, never due times. The
// root-owned registry and its existing supervisor remain the only scheduler.
func (s *Server) RunScheduleInstalls(ctx context.Context) {
	t := time.NewTicker(15 * time.Second)
	defer t.Stop()
	lastPrune := time.Time{}
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
			if time.Since(lastPrune) > time.Hour {
				if s.Store.PruneScheduleRuns(time.Now()) == nil {
					lastPrune = time.Now()
				}
			}
			if pending, err := s.Store.ScheduleUnqueued(); err == nil {
				for _, run := range pending {
					s.scheduleNotify(run)
				}
			}
			rows, e := s.Store.PendingSchedules()
			if e != nil {
				continue
			}
			for _, row := range rows {
				if ctx.Err() != nil {
					return
				}
				s.installSchedule(ctx, row)
			}
		}
	}
}

var scheduleSlotRE = regexp.MustCompile(`^[a-zA-Z0-9-]{1,80}$`)

func (s *Server) scheduleRunRequest(w http.ResponseWriter, r *http.Request, owner string, ep *store.Endpoint) {
	if r.Method != http.MethodPost {
		httpError(w, 405, "POST required")
		return
	}
	var in struct {
		ID        string `json:"id"`
		Revision  int64  `json:"revision"`
		Slot      string `json:"slot"`
		Attempt   int    `json:"attempt"`
		Manual    bool   `json:"manual"`
		RunID     string `json:"run_id"`
		State     string `json:"state"`
		Summary   string `json:"summary"`
		Error     string `json:"error"`
		SessionID string `json:"session_id"`
	}
	dec := json.NewDecoder(http.MaxBytesReader(w, r.Body, 256<<10))
	dec.DisallowUnknownFields()
	if e := dec.Decode(&in); e != nil {
		scheduleError(w, e)
		return
	}
	var run store.ScheduleRun
	var e error
	if strings.HasSuffix(r.URL.Path, "/admit") {
		if !schedule.ID.MatchString(in.ID) || !scheduleSlotRE.MatchString(in.Slot) {
			httpError(w, 400, "invalid slot")
			return
		}
		row, err := s.Store.Schedule(owner, in.ID)
		if err != nil {
			scheduleError(w, err)
			return
		}
		// Recovery of an admitted run must not be refused by the capacity
		// that this very run occupies, or by a later pause/edit.
		rid := fmt.Sprintf("%s-%s-%d", in.ID, in.Slot, in.Attempt)
		if previous, err := s.Store.ScheduleRun(owner, rid); err == nil && previous.Endpoint == ep.ID {
			writeJSON(w, 200, map[string]any{"run": previous, "run_limits": scheduleRunLimits(s.scheduleLimitsFor(owner)), "tail": s.scheduleTail(row, previous)})
			return
		}
		if row.Endpoint != ep.ID {
			// moved off this login (to the shared task runner, say): the
			// definition still here is stale, never run
			httpError(w, 409, "schedule moved off this login")
			return
		}
		if !in.Manual && !schedule.DueSlot(row.Spec, in.Slot, time.Now()) {
			httpError(w, 409, "scheduled occurrence expired or does not match")
			return
		}
		target, err := s.scheduleTarget(r.Context(), row)
		if err != nil {
			httpError(w, 503, err.Error())
			return
		}
		budget, err := s.personBudgetState(owner, time.Now())
		if err != nil {
			httpError(w, 503, "usage check unavailable")
			return
		}
		if budget.Over {
			s.scheduleRefused(row, in.Slot, budget, time.Now())
			scheduleDeferred(w, "budget", budget.Message)
			return
		}
		if err = s.checkMemberSessions(target, time.Now()); err != nil {
			scheduleDeferred(w, "sessions", err.Error())
			return
		}
		// The owner's line for a working slot (claude-fleet#5795): a 429 makes
		// the runner defer (exit 75) and ask again with the same run id.
		if err = s.workGate(owner, workLineRef("schedule", rid), "schedule", row.Spec.ID, time.Now()); err != nil {
			scheduleDeferred(w, "work", err.Error())
			return
		}
		run, e = s.Store.AdmitScheduleWithin(s.scheduleLimitsFor(owner), owner, ep.ID, in.ID, in.Slot, in.Revision, in.Attempt, in.Manual, time.Now())
	} else {
		if len(in.Summary) > 128<<10 || len(in.Error) > 2000 || len(in.SessionID) > 200 {
			httpError(w, 400, "result too large")
			return
		}
		// a run that was handed the closing block (scheduleTail) ends with it:
		// taken off the result, its line / verdict / memory kept on the run —
		// the same reading as the shared runner's (runSaid)
		summary, tr, judged, changed := redactLogLine(in.Summary), runTrailer{}, false, false
		if in.State == "succeeded" && strings.TrimSpace(summary) != "" {
			summary, tr, judged, changed = runSaid(summary)
		}
		run, e = s.Store.FinishSchedule(owner, ep.ID, in.RunID, in.State, summary, redactLogLine(in.Error), in.SessionID, time.Now())
		if e == nil {
			if run.State == "succeeded" {
				s.runSettleState(&run, tr, judged, changed)
			}
			s.scheduleNotify(run)
		}
	}
	if e != nil {
		scheduleError(w, e)
		return
	}
	out := map[string]any{"run": run}
	if strings.HasSuffix(r.URL.Path, "/admit") {
		if row, err := s.Store.Schedule(owner, in.ID); err == nil {
			out["tail"] = s.scheduleTail(row, run)
		}
		out["run_limits"] = scheduleRunLimits(s.scheduleLimitsFor(owner))
	}
	writeJSON(w, 200, out)
}

// scheduleTail is what a run on the person's own machine appends to its
// prompt: the task's state and the closing block, as the shared runner's runs
// are told (taskStatePrompt). Empty for a task with neither a result page nor
// the on-change push — and a node that does not read it runs as before.
func (s *Server) scheduleTail(row store.Schedule, run store.ScheduleRun) string {
	if row.Spec.Profile != "" || (row.Spec.Notify != "change" && !s.scheduleArtifactOn(row.Owner)) {
		return ""
	}
	return taskStatePrompt(s.scheduleState(row.Owner, row.Spec.ID), s.scheduleHistory(row.Owner, row.Spec.ID, run),
		row.Spec.Notify == "change", true, scheduleLoc(row.Spec.Timezone))
}

// scheduleRunLimits is what the node's runner holds an admitted run to (issue
// #5800): its first hour always, then on while its transcript keeps growing
// (idle_minutes without growth ends it) up to run_minutes. A node that reads no
// run_limits (an older hub) keeps its own defaults, the same numbers.
func scheduleRunLimits(lim store.ScheduleLimits) map[string]int {
	return map[string]int{"base_minutes": store.ScheduleBaseRunMinutes, "run_minutes": lim.RunCeiling(), "idle_minutes": lim.RunIdle()}
}
func (s *Server) scheduleNotify(run store.ScheduleRun) {
	row, e := s.Store.Schedule(run.Owner, run.ScheduleID)
	if e != nil {
		return
	}
	var snapshot struct {
		Consent schedule.Delivery `json:"consent"`
		Profile string            `json:"profile"`
	}
	_ = json.Unmarshal(run.Delivery, &snapshot)
	if run.State == "failed" && run.Attempt < 3 && snapshot.Profile == "" {
		_ = s.Store.ScheduleQueued(run.Owner, run.ID)
		return
	}
	if row.Spec.Deleted || (run.State == "succeeded" && runSilent(run.Summary)) {
		// (a silent run — nothing to say, or only «本期无变化：…» — tells no one:
		// no card whatever the push mode, its page left as it was)
		_ = s.Store.ScheduleQueued(run.Owner, run.ID)
		return
	}
	// a task's result page first, then its card (fleet_schedule_artifact.go);
	// the legacy private-page option is not run beside it
	if run.State == "succeeded" && s.scheduleArtifactOn(run.Owner) && snapshot.Profile == "" && s.scheduleArtifactNotice(run) {
		_ = s.Store.ScheduleQueued(run.Owner, run.ID)
		return
	}
	if snapshot.Consent.WeChat && row.Spec.Delivery.WeChat && !pushHeld(run, row.Spec.Notify) {
		n := store.Notice{ID: "nt-schedule-" + run.ID, Kind: "schedule_result", Owner: run.Owner, Prefer: store.NotifyWeChat, Refs: []string{run.ID}}
		if e := s.Store.EnqueueNotice(n, time.Now()); e != nil {
			prior, err := s.Store.Notice(n.ID)
			if err != nil || prior == nil || prior.Owner != run.Owner {
				return
			}
		}
		s.notifyKick()
	}
	if snapshot.Consent.LivePage && row.Spec.Delivery.LivePage && run.State == "succeeded" {
		n := store.Notice{ID: "np-schedule-" + run.ID, Kind: "schedule_page", Owner: run.Owner, Refs: []string{run.ID}}
		if e := s.Store.EnqueueNotice(n, time.Now()); e != nil {
			prior, err := s.Store.Notice(n.ID)
			if err != nil || prior == nil || prior.Owner != run.Owner {
				return
			}
		}
		s.notifyKick()
	}
	_ = s.Store.ScheduleQueued(run.Owner, run.ID)
}
