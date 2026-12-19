package api

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// The task runner (docs/dev/TASK-RUNNER.md): a person who drives the hub over
// MCP has their tasks run by ONE shared runner Deployment instead of waking
// their own pod. The hub keeps the queue (store/runner_tasks.go); the runner,
// a service principal holding the scope tasks:run, claims turns, streams
// progress and hands in each turn's end over three routes of the service door:
//
//	POST /v1/svc/tasks/claim          {runner, max, wait_s?} → {tasks: [...]}, each with a
//	                                  model pass for the task's OWN person
//	POST /v1/svc/tasks/rt<n>/events   {runner, events} → {cancel}; extends the lease
//	POST /v1/svc/tasks/rt<n>/result   {runner, ok, final, thread_id, archive, files, usage, …}
//
// The switch: fleet.task_runner = off (default: the routes answer 503 and the
// MCP tools are untouched) | shadow (the routes serve; MCP untouched) | on (MCP
// routes the people named fleet.task_runner.<principal> = on). Nothing else
// changes for anyone not named.
const (
	TaskRunnerKey         = "fleet.task_runner"
	TaskRunnerPrefix      = "fleet.task_runner."
	TaskRunnerMaxKey      = "fleet.task_runner.max"
	TaskRunnerTurnMinsKey = "fleet.task_runner.turn_minutes"
	TaskRunnerClusterKey  = "fleet.task_runner.cluster"
	TaskRunnerPath        = "/v1/svc/tasks/"
	taskRunnerMachine     = credgate.TaskRunnerMachine
	// taskRunnerEndpoint stands for the runner where an endpoint id goes in
	// the credential proxy's policy reads; no real endpoint id looks like it.
	taskRunnerEndpoint     = credgate.TaskRunnerEndpoint
	taskRunnerWorkerPrefix = store.RunnerWorkerPrefix
	taskRunnerLease        = 90 * time.Second
	taskRunnerPassGrace    = 2 * time.Minute
	taskRunnerQueueTTL     = 24 * time.Hour
	taskRunnerArchiveKeep  = 14 * 24 * time.Hour
	taskRunnerAttempts     = 2
	taskRunnerBodyMax      = 64 << 20 // an archive and up to 25 MB of outputs, base64
	taskRunnerArchiveMax   = 12 << 20 // base64 of ≤ 8 MB gzip, with room
	taskRunnerFilesMax     = 20
	taskRunnerFilesBytes   = 512 << 10
	taskRunnerTextMax      = 20000
	taskRunnerTick         = 15 * time.Second
)

// taskRunnerSettingKeys are the hub settings this file owns (not the
// per-person keys, which fleet_write.go checks).
var taskRunnerSettingKeys = map[string]bool{TaskRunnerKey: true, TaskRunnerMaxKey: true,
	TaskRunnerTurnMinsKey: true, TaskRunnerClusterKey: true}

var runnerIDRE = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9._-]{0,62}$`)

func init() {
	hubSettings[TaskRunnerKey] = hubSetting{def: "off",
		help: "the shared task runner (docs/dev/TASK-RUNNER.md): off (default) · shadow (the runner's routes serve, MCP untouched) · on (MCP routes each person named " + TaskRunnerPrefix + "<principal>=on to it) · all (every person but those named " + TaskRunnerPrefix + "<principal>=off: no pod is opened, woken or kept for them)",
		check: func(_ *Server, v string) (string, string) {
			switch v = strings.ToLower(strings.TrimSpace(v)); v {
			case "off", "shadow", "on", "all":
				return v, ""
			}
			return "", TaskRunnerKey + " is off, shadow, on or all"
		}}
	hubSettings[TaskRunnerMaxKey] = hubSetting{def: "6",
		help:  "turns the shared task runner runs at once, all people together (1–50)",
		check: intSettingCheck(TaskRunnerMaxKey, 1, 50)}
	hubSettings[TaskRunnerTurnMinsKey] = hubSetting{def: "60",
		help:  "the longest one task-runner turn may run, in minutes (5–240)",
		check: intSettingCheck(TaskRunnerTurnMinsKey, 5, 240)}
	hubSettings[TaskRunnerClusterKey] = hubSetting{def: "",
		help: "the cluster whose tokenman-runner Deployment the hub scales 0 ↔ 1 with demand when " + TaskRunnerAutoscaleKey + " is on; empty = the operator's replicas",
		check: func(_ *Server, v string) (string, string) {
			v = strings.TrimSpace(v)
			if v != "" && !clusterNameRE.MatchString(v) {
				return "", TaskRunnerClusterKey + " is a cluster name, or empty"
			}
			return v, ""
		}}
}

func intSettingCheck(key string, lo, hi int) func(*Server, string) (string, string) {
	return func(_ *Server, v string) (string, string) {
		n, err := strconv.Atoi(strings.TrimSpace(v))
		if err != nil || n < lo || n > hi {
			return "", fmt.Sprintf("%s is an integer %d–%d", key, lo, hi)
		}
		return strconv.Itoa(n), ""
	}
}

// taskRunnerPersonKey parses fleet.task_runner.<person>.
func taskRunnerPersonKey(key string) (string, bool) {
	rest, ok := strings.CutPrefix(key, TaskRunnerPrefix)
	if !ok || taskRunnerSettingKeys[key] || !isPerson(rest) {
		return "", false
	}
	return rest, true
}

// taskRunnerMode is off, shadow, on or all.
func (s *Server) taskRunnerMode() string {
	switch v := strings.ToLower(strings.TrimSpace(s.setting(TaskRunnerKey))); v {
	case "shadow", "on", "all":
		return v
	}
	return "off"
}

// taskRunnerRouting says whether MCP routes anyone to the runner (on or all).
func (s *Server) taskRunnerRouting() bool {
	m := s.taskRunnerMode()
	return m == "on" || m == "all"
}

// taskRunnerRoutedBy is the rule for pid under mode with settings: on — only
// a person named fleet.task_runner.<pid>=on; all — everyone but a person
// named fleet.task_runner.<pid>=off (the internal people, P2).
func taskRunnerRoutedBy(mode, pid string, settings map[string]string) bool {
	if pid == "" {
		return false
	}
	v := strings.ToLower(strings.TrimSpace(settings[TaskRunnerPrefix+pid]))
	switch mode {
	case "on":
		return v == "on"
	case "all":
		return v != "off"
	}
	return false
}

// taskRunnerFor says whether pid's MCP session tools go to the runner.
func (s *Server) taskRunnerFor(pid string) bool {
	if pid == "" || s.Store == nil || !s.taskRunnerRouting() {
		return false
	}
	settings, err := s.Store.FleetSettings()
	if err != nil {
		return false
	}
	return taskRunnerRoutedBy(s.taskRunnerMode(), pid, settings)
}

// taskRunnerOnly says whether pid lives on the runner alone: fleet.task_runner
// is all and pid is routed — no pod is opened, woken or kept for them.
func (s *Server) taskRunnerOnly(pid string) bool {
	return pid != "" && s.taskRunnerMode() == "all" && s.taskRunnerFor(pid)
}

// taskRunnerOnlyWhy is what such a person reads where a machine would open.
const taskRunnerOnlyWhy = "对话和工作台只对内部成员开放；你的任务通过 MCP 交给 Tokenman 运行（session_new / schedule_create）。" +
	" Conversations are for internal members only; your tasks run on Tokenman over MCP (session_new / schedule_create)."

func (s *Server) taskRunnerInt(key string, def int) int {
	n, err := strconv.Atoi(strings.TrimSpace(s.setting(key)))
	if err != nil || n <= 0 {
		return def
	}
	return n
}

// runnerPersonLimit is how many of pid's turns may run at once: their own
// fleet.working_limit.<pid>, else their class's (trial 2 · paid 4) — read
// even while fleet.working_limits is off; a class of 0 (members, admins)
// takes paid's.
func (s *Server) runnerPersonLimit(pid string, settings map[string]string, now time.Time) int {
	if v := strings.TrimSpace(settings[WorkingLimitPrefix+pid]); v != "" {
		if n, err := parseWorkingCount(WorkingLimitPrefix+pid, v); err == nil && n > 0 {
			return n
		}
	}
	l, err := ParseWorkingLimits(settings[WorkingLimitsKey])
	if err != nil || l.Off {
		l = defaultWorkingLimits
	}
	n := 0
	switch s.workingClass(pid, settings, now) {
	case "trial":
		n = l.Trial
	case "paid":
		n = l.Paid
	case "member":
		n = l.Member
	}
	if n <= 0 {
		n = defaultWorkingLimits.Paid
	}
	return n
}

// --- the runner's routes ------------------------------------------------------

func (s *Server) taskRunnerMux(m *http.ServeMux) {
	m.Handle(TaskRunnerPath, s.svcOnly(store.SvcTasksRun, http.HandlerFunc(s.handleTaskRunner)))
}

func (s *Server) handleTaskRunner(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	if r.Method != http.MethodPost {
		w.Header().Set("Allow", "POST")
		httpError(w, http.StatusMethodNotAllowed, "POST")
		return
	}
	if s.taskRunnerMode() == "off" {
		svcRunError(w, http.StatusServiceUnavailable, "task_runner_off", "the task runner is off on this hub ("+TaskRunnerKey+")")
		return
	}
	rest := strings.TrimPrefix(r.URL.Path, TaskRunnerPath)
	if rest == "claim" {
		s.taskRunnerClaim(w, r)
		return
	}
	ref, what, _ := strings.Cut(rest, "/")
	id := store.ParseRunnerTaskRef(ref)
	if id > 0 && what == "mcp" {
		s.handleRuntimeBridge(w, r, id)
		return
	}
	if id == 0 || (what != "events" && what != "result") {
		httpError(w, http.StatusNotFound, "POST "+TaskRunnerPath+"claim, …/rt<n>/events or …/rt<n>/result")
		return
	}
	body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, taskRunnerBodyMax))
	if err != nil {
		httpError(w, http.StatusRequestEntityTooLarge, "the body is at most 16 MB")
		return
	}
	if what == "events" {
		s.taskRunnerEvents(w, id, body)
		return
	}
	s.taskRunnerResult(w, id, body)
}

// runnerTaskView is one claimed turn as the runner gets it.
type runnerTaskView struct {
	Runtime   string `json:"profile,omitempty"`
	ToolLease string `json:"tool_lease,omitempty"`
	ID        string `json:"id"`
	Agent     string `json:"agent"`
	// Engine is full (the CLI, a sandboxed shell) or light (the SDK in-process,
	// search/fetch/answer only); a runner from before engines never gets light.
	Engine   string `json:"engine"`
	Model    string `json:"model,omitempty"`
	Turn     int    `json:"turn"`
	Attempt  int    `json:"attempt"`
	Prompt   string `json:"prompt"`
	ThreadID string `json:"thread_id,omitempty"`
	Archive  string `json:"archive,omitempty"`
	// Files is what the last turn left in its directory, put back before
	// this one starts (the directory itself is thrown away after each turn).
	Files     []runnerFile `json:"files,omitempty"`
	DeadlineS int          `json:"deadline_s"`
	LeaseS    int          `json:"lease_s"`
	Pass      string       `json:"pass"`
	// History (a light turn after the first): the conversation's earlier
	// lines and answers, oldest first — a light run keeps no thread of its own
	History []runnerHistoryItem `json:"history,omitempty"`
}

func (s *Server) taskRunnerClaim(w http.ResponseWriter, r *http.Request) {
	p, _, _ := SvcCallerOf(r.Context())
	var req struct {
		Runtime bool     `json:"runtime_v1"`
		Runner  string   `json:"runner"`
		Max     int      `json:"max"`
		WaitS   int      `json:"wait_s"`
		Site    string   `json:"site"`
		Agents  []string `json:"agents"`
		// Engines is what it runs (none said: full only); MaxFull caps its
		// full turns apart from max (0: max is the only cap).
		Engines []string `json:"engines"`
		MaxFull int      `json:"max_full"`
	}
	if err := readOptionalJSON(r, &req); err != nil || !runnerIDRE.MatchString(req.Runner) {
		svcRunError(w, http.StatusBadRequest, "invalid_argument", "body is {runner: <id>, max: 1–8, site?: aws|ack, agents?: [claude, codex]}")
		return
	}
	if req.Site = strings.ToLower(strings.TrimSpace(req.Site)); req.Site != "" && req.Site != store.RunnerSiteAWS && req.Site != store.RunnerSiteACK {
		svcRunError(w, http.StatusBadRequest, "invalid_argument", "site is aws or ack")
		return
	}
	// the runner's pool: ack when it says so or its principal is listed — and
	// then Codex only, whatever it said it runs (docs/dev/TASK-RUNNER.md «Sites»)
	site := s.runnerSiteOf(p.ID, req.Site)
	agents, err := runnerClaimAgents(site, req.Agents)
	if err != nil {
		svcRunError(w, http.StatusBadRequest, "invalid_argument", err.Error())
		return
	}
	engines, err := runnerClaimEngines(req.Engines)
	if err != nil {
		svcRunError(w, http.StatusBadRequest, "invalid_argument", err.Error())
		return
	}
	// a light-capable runner takes up to 32 at once (each a few MB in one
	// process); full turns stay under max_full, else 8
	top := 8
	if slices.Contains(engines, store.RunnerEngineLight) {
		top = 32
	}
	if req.Max <= 0 {
		req.Max = 1
	}
	req.Max = min(req.Max, top)
	req.MaxFull = min(max(req.MaxFull, 0), 8)
	if !s.passesOn() {
		svcRunError(w, http.StatusServiceUnavailable, SessionCredOff, "session passes are off on this hub")
		return
	}
	now := time.Now()
	settings, err := s.Store.FleetSettings()
	if err != nil {
		credInternal(w, err)
		return
	}
	owner := p.ID + "/" + req.Runner
	if err := s.Store.RunnerSeen(owner, site, agents, engines, now); err != nil {
		log.Printf("task runner: seen %s: %v", owner, err)
	}
	if site == store.RunnerSiteACK && (!s.runnerACKOn() || len(agents) == 0) {
		// the ack pool is off here (or this runner runs nothing ack may): no work
		writeJSON(w, http.StatusOK, map[string]any{"tasks": []runnerTaskView{}, "site": site})
		return
	}
	turn := time.Duration(s.taskRunnerInt(TaskRunnerTurnMinsKey, 60)) * time.Minute
	// a long poll: nothing to claim ⇒ held up to wait_s (≤ 25) for a new turn,
	// so an idle runner asks a few times a minute, not every few seconds
	hold := time.Duration(min(max(req.WaitS, 0), 25)) * time.Second
	deadline := time.NewTimer(hold)
	defer deadline.Stop()
	var claimed []store.RunnerTask
	for {
		changed := s.sessionsChanged.wait() // subscribe before claiming
		claimed, err = s.Store.ClaimRunnerTasks(store.RunnerClaim{Runtime: req.Runtime, Owner: owner, Max: req.Max,
			GlobalMax: s.taskRunnerInt(TaskRunnerMaxKey, 6), Lease: taskRunnerLease, Turn: turn, Site: site, Agents: agents,
			Engines: engines, MaxFull: req.MaxFull, PerPerson: func(pid string) int { return s.runnerPersonLimit(pid, settings, now) },
			Hold: s.runnerHold()}, now)
		if err != nil {
			credInternal(w, err)
			return
		}
		if len(claimed) > 0 || hold == 0 {
			break
		}
		select {
		case <-r.Context().Done():
			return
		case <-deadline.C:
			hold = 0
		case <-changed:
		}
		now = time.Now()
	}
	out := []runnerTaskView{}
	for _, t := range claimed {
		if site == store.RunnerSiteACK && t.Agent != "codex" {
			// never reached (the store's claim refuses it too); if it ever is,
			// the turn goes back to the queue and the runner gets nothing of it
			log.Printf("task runner: %s: a %s turn claimed by ack runner %s — put back", t.Ref(), t.Agent, owner)
			_, _ = s.Store.RequeueRunnerTask(t.ID, now)
			_ = s.Store.FleetAudit(p.ID, "task.runner.claim", t.Ref(), "refused", "claude turn to an ack runner", now)
			continue
		}
		if t.Runtime != "" {
			if _, _, e := s.runtimeTaskProfile(t); e != nil {
				_, _, _ = s.Store.FinishRunnerTurn(t.ID, owner, store.RunnerTurnEnd{State: store.RunnerFailed, ErrorCode: "profile_unavailable", Error: "Review the cloud agent and its approved connections."}, now)
				continue
			}
		}
		pass, passID, err := s.runnerPass(t, now)
		if err != nil {
			log.Printf("task runner: %s: pass: %v", t.Ref(), err)
			if s.runnerPassReturn(t, owner, err, now) {
				continue
			}
			_, _, _ = s.Store.FinishRunnerTurn(t.ID, owner, store.RunnerTurnEnd{State: store.RunnerFailed,
				ErrorCode: "infra_error", Error: "no model pass: " + err.Error()}, now)
			continue
		}
		if s.CredRemote != nil {
			s.runnerReturns.forget(t.ID) // remote only: embedded keeps no such book
		}
		if err := s.Store.SetRunnerPass(t.ID, owner, passID); err != nil {
			log.Printf("task runner: %s: record pass: %v", t.Ref(), err)
		}
		full, err := s.Store.RunnerTask(t.ID)
		if err != nil {
			credInternal(w, err)
			return
		}
		_ = s.Store.FleetAudit(p.ID, "task.runner.claim", t.Ref(), "ok",
			fmt.Sprintf("%s %s turn %d attempt %d for %s · pass %s · %s", t.Agent, t.EngineOf(), t.Turn, t.Attempt, t.Principal, passID, site), now)
		var files []runnerFile
		if full.FilesJSON != "" {
			_ = json.Unmarshal([]byte(full.FilesJSON), &files)
		}
		var history []runnerHistoryItem
		if t.EngineOf() == store.RunnerEngineLight && t.Turn > 1 {
			history = s.runnerLightHistory(t)
		}
		out = append(out, runnerTaskView{Runtime: t.Runtime, ToolLease: t.ToolLease, History: history, Files: files, ID: t.Ref(), Agent: t.Agent, Engine: t.EngineOf(), Model: t.Model, Turn: t.Turn, Attempt: t.Attempt,
			Prompt: t.Prompt, ThreadID: full.ThreadID, Archive: full.Archive, DeadlineS: int(turn.Seconds()),
			LeaseS: int(taskRunnerLease.Seconds()), Pass: pass})
	}
	writeJSON(w, http.StatusOK, map[string]any{"tasks": out, "site": site})
}

// runnerPassReturn (remote only, CRED-GATEWAY.md §5.8 L9): a turn whose
// pass the remote core did not mint because it could not be asked — it did
// not answer, the documents the turn is judged by could not be pushed, or
// one it is judged by has been refused past the window (M1) — is put back in
// the queue unspent (store.ReturnRunnerTask), as a service run's attempt is
// (svcCoreUnavailable): not ended infra_error on the spot. Bounded by time,
// not a count (L-2): returned for runnerReturnsSpan after its first return,
// each return holding the turn back from this replica's claims for a while
// longer (runnerReturnHold: 5 s doubling to 2 min), so a runner polling
// every few seconds does not spend it in seconds; past the span it ends
// infra_error as before. A refusal the core gave (the person revoked, no
// source) is not this: it ends as before. The book is the replica's: a
// runner polling the other replica is not held back by it.
func (s *Server) runnerPassReturn(t store.RunnerTask, owner string, err error, now time.Time) bool {
	if s.CredRemote == nil || !errors.Is(err, credgate.ErrUnavailable) {
		return false
	}
	if !s.runnerReturns.take(t.ID, now) {
		log.Printf("task runner: %s: the core could not be asked for %s — ended", t.Ref(), runnerReturnsSpan)
		return false
	}
	ok, rerr := s.Store.ReturnRunnerTask(t.ID, owner, now)
	if rerr != nil || !ok {
		return false
	}
	_ = s.Store.FleetAudit(owner, "task.runner.claim", t.Ref(), "queued", "credgate_unavailable: "+err.Error(), now)
	return true
}

// runnerHold is the claim's Hold (remote only; embedded nil — nothing held).
func (s *Server) runnerHold() func(int64) bool {
	if s.CredRemote == nil {
		return nil
	}
	return func(id int64) bool { return s.runnerReturns.held(id, time.Now()) }
}

// runnerReturnsSpan bounds the unspent returns of one turn; runnerReturnHold
// is the first hold after a return (doubling to runnerReturnHoldMax).
const (
	runnerReturnsSpan   = 15 * time.Minute
	runnerReturnHold    = 5 * time.Second
	runnerReturnHoldMax = 2 * time.Minute
)

// runnerReturnBook is each returned turn's first return and hold on this
// replica.
type runnerReturnBook struct {
	mu sync.Mutex
	m  map[int64]runnerReturned
}

type runnerReturned struct {
	n     int
	first time.Time
	until time.Time // not claimed here before
}

// take records one more return of id; false past runnerReturnsSpan since
// its first.
func (b *runnerReturnBook) take(id int64, now time.Time) bool {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.m == nil || len(b.m) > 4096 {
		b.m = map[int64]runnerReturned{}
	}
	r := b.m[id]
	if r.n == 0 {
		r.first = now
	}
	if now.Sub(r.first) > runnerReturnsSpan {
		delete(b.m, id)
		return false
	}
	hold := runnerReturnHold << min(r.n, 5)
	r.n++
	r.until = now.Add(min(hold, runnerReturnHoldMax))
	b.m[id] = r
	return true
}

// held: id was returned and its hold has not run out.
func (b *runnerReturnBook) held(id int64, now time.Time) bool {
	b.mu.Lock()
	defer b.mu.Unlock()
	r, ok := b.m[id]
	return ok && now.Before(r.until)
}

func (b *runnerReturnBook) forget(id int64) {
	b.mu.Lock()
	if b.m != nil {
		delete(b.m, id)
	}
	b.mu.Unlock()
}

// runnerPass mints the model pass of one claimed turn: the task's OWN person,
// exactly its agent, good until its deadline (and a little after).
func (s *Server) runnerPass(t store.RunnerTask, now time.Time) (string, string, error) {
	if s.CredRemote != nil {
		return s.runnerPassRemote(t, now)
	}
	var rnd [16]byte
	if _, err := rand.Read(rnd[:]); err != nil {
		return "", "", err
	}
	iat := now.Truncate(time.Second)
	exp := iat.Add(SessionCredTTL)
	if t.DeadlineAt != nil && t.DeadlineAt.Add(taskRunnerPassGrace).Before(exp) {
		exp = t.DeadlineAt.Add(taskRunnerPassGrace)
	}
	v := 1
	if len(s.RelaySignKey) == ed25519.PrivateKeySize {
		v = 2
	}
	worker := taskRunnerWorkerPrefix + t.Ref()
	c := sessionCredClaims{V: v, ID: "sc_" + hex.EncodeToString(rnd[:]), Principal: t.Principal, WorkerID: worker,
		Machine: taskRunnerMachine, Providers: []string{t.Agent}, Iat: iat.Unix(), Exp: exp.Unix()}
	if err := s.Store.AddSessionCred(store.SessionCred{ID: c.ID, PrincipalID: t.Principal, WorkerID: worker,
		WorkerKey: worker, Machine: taskRunnerMachine, Providers: c.Providers, IssuedAt: iat,
		ExpiresAt: time.Unix(c.Exp, 0)}); err != nil {
		return "", "", err
	}
	tok, err := s.signSessionPass(c)
	if err != nil {
		return "", "", err
	}
	return tok, c.ID, nil
}

// runnerPassRemote is runnerPass with a remote core (CRED-GATEWAY.md §7 ⑤a):
// the core mints it — writes its row, on its own clock, its life capped by
// PassTTL — for the same person, session, machine and agent, good until the
// turn's deadline (and the same grace). Embedded, runnerPass is unchanged.
func (s *Server) runnerPassRemote(t store.RunnerTask, now time.Time) (string, string, error) {
	exp := now.Add(SessionCredTTL)
	if t.DeadlineAt != nil && t.DeadlineAt.Add(taskRunnerPassGrace).Before(exp) {
		exp = t.DeadlineAt.Add(taskRunnerPassGrace)
	}
	worker := taskRunnerWorkerPrefix + t.Ref()
	pc, tok, err := s.cred().MintPass(credgate.Claims{Sub: t.Principal, WorkerID: worker, WorkerKey: worker, Machine: taskRunnerMachine},
		credgate.MintRequest{Providers: []string{t.Agent}, TTL: remotePassTTL(exp.Sub(now)), Kind: credgate.PassKindH2}, now)
	if err != nil {
		return "", "", err
	}
	if tok == "" || pc.ID == "" {
		return "", "", ErrRemoteHubPass
	}
	return tok, pc.ID, nil
}

// remotePassTTL is a hub pass's life as the remote core is asked for it: a
// deadline already past is one second, never «the longest» (the core reads a
// life ≤ 0 as PassTTL).
func remotePassTTL(d time.Duration) time.Duration {
	if d < time.Second {
		return time.Second
	}
	return d
}

// runnerPassEnd revokes a turn's pass.
func (s *Server) runnerPassEnd(passID, why string, now time.Time) {
	if passID == "" {
		return
	}
	if s.CredRemote != nil {
		s.hubPassEndRemote(passID, "task-runner", why, now)
		return
	}
	ok, err := s.Store.RevokeSessionCred(passID, "task-runner", why, now)
	if err != nil {
		log.Printf("task runner: revoke pass %s: %v", passID, err)
	}
	s.cred().ForgetPass(passID)
	if row, err := s.Store.SessionCredByID(passID); ok && err == nil {
		s.revRecord([]store.Revocation{{JTI: "fcp:" + row.ID, Machine: revMachine(row.Machine), Principal: row.PrincipalID,
			Exp: row.ExpiresAt.Unix(), Src: "session:" + row.ID, Reason: why}}, now)
	}
}

var runnerEventKinds = map[string]bool{"tool": true, "note": true, "error": true, "message": true}

func (s *Server) taskRunnerEvents(w http.ResponseWriter, id int64, body []byte) {
	var in struct {
		Runner string `json:"runner"`
		Events []struct {
			Kind string `json:"kind"`
			Text string `json:"text"`
		} `json:"events"`
	}
	if json.Unmarshal(body, &in) != nil || !runnerIDRE.MatchString(in.Runner) || len(in.Events) > 50 {
		svcRunError(w, http.StatusBadRequest, "invalid_argument", "body is {runner, events: [{kind, text}] (≤ 50)}")
		return
	}
	now := time.Now()
	t, ok, err := s.runnerOwned(w, id, in.Runner, now)
	if !ok {
		_ = err
		return
	}
	var evs []store.RunnerEvent
	for _, e := range in.Events {
		if !runnerEventKinds[e.Kind] || strings.TrimSpace(e.Text) == "" {
			continue
		}
		role := "assistant"
		if e.Kind == "note" || e.Kind == "error" {
			role = "system"
		}
		evs = append(evs, store.RunnerEvent{TaskID: id, Turn: t.Turn, Role: role, Kind: e.Kind, Text: clipTurn(e.Text, 4000)})
	}
	if err := s.Store.AddRunnerEvents(evs, now); err != nil {
		credInternal(w, err)
		return
	}
	if len(evs) > 0 {
		s.sessionsChanged.fire()
	}
	writeJSON(w, http.StatusOK, map[string]any{"cancel": t.Cancel, "lease_s": int(taskRunnerLease.Seconds())})
}

// runnerOwned extends id's lease for the runner that holds it, or answers why
// not (409: not running under that runner any more — stop the turn).
func (s *Server) runnerOwned(w http.ResponseWriter, id int64, runner string, now time.Time) (store.RunnerTask, bool, error) {
	t, err := s.Store.RunnerTask(id)
	if errors.Is(err, sql.ErrNoRows) {
		httpError(w, http.StatusNotFound, "no such task")
		return t, false, err
	}
	if err != nil {
		credInternal(w, err)
		return t, false, err
	}
	owner := ""
	if i := strings.LastIndex(t.LeaseOwner, "/"); i >= 0 {
		owner = t.LeaseOwner[i+1:]
	}
	if t.State != store.RunnerRunning || owner != runner {
		httpError(w, http.StatusConflict, "this turn is not yours to run any more (state "+t.State+")")
		return t, false, nil
	}
	t, ok, err := s.Store.HeartbeatRunnerTask(id, t.LeaseOwner, now.Add(taskRunnerLease), now)
	if err != nil {
		credInternal(w, err)
		return t, false, err
	}
	if !ok {
		httpError(w, http.StatusConflict, "this turn is not yours to run any more")
		return t, false, nil
	}
	return t, true, nil
}

// runnerFile is one text file a turn handed in.
type runnerFile struct {
	Path    string `json:"path"`
	Content string `json:"content"`
}

var runnerPathRE = regexp.MustCompile(`^[^/\\\x00][^\\\x00]{0,199}$`)

func (s *Server) taskRunnerResult(w http.ResponseWriter, id int64, body []byte) {
	var in struct {
		Runner   string           `json:"runner"`
		OK       bool             `json:"ok"`
		Final    string           `json:"final"`
		ThreadID string           `json:"thread_id"`
		Archive  string           `json:"archive"`
		Files    []runnerFile     `json:"files"`
		Outputs  []runnerOutputIn `json:"outputs"`
		Usage    json.RawMessage  `json:"usage"`
		// Escalate (a light turn only): the turn needs the full engine, for
		// this reason — it is queued again there, once a turn
		Escalate  string `json:"escalate"`
		ErrorCode string `json:"error_code"`
		Error     string `json:"error"`
	}
	if json.Unmarshal(body, &in) != nil || !runnerIDRE.MatchString(in.Runner) {
		svcRunError(w, http.StatusBadRequest, "invalid_argument", "body is {runner, ok, final, thread_id?, archive?, files?, usage?, error_code?, error?}")
		return
	}
	if len(in.Archive) > taskRunnerArchiveMax {
		in.Archive = "" // too big to keep: a follow-up starts a fresh thread
	}
	size := 0
	var files []runnerFile
	for _, f := range in.Files {
		if len(files) >= taskRunnerFilesMax || !runnerPathRE.MatchString(f.Path) || strings.Contains("/"+f.Path+"/", "/../") {
			continue
		}
		if size += len(f.Content); size > taskRunnerFilesBytes {
			break
		}
		files = append(files, f)
	}
	now := time.Now()
	t, ok, _ := s.runnerOwned(w, id, in.Runner, now)
	if !ok {
		return
	}
	if esc := strings.TrimSpace(in.Escalate); esc != "" && !t.Cancel {
		if s.runnerEscalate(t, t.LeaseOwner, esc, in.Usage, now) {
			writeJSON(w, http.StatusOK, map[string]any{"id": t.Ref(), "state": store.RunnerQueued, "engine": store.RunnerEngineFull})
			return
		}
		// not light, or escalated once already this turn: the turn fails, saying so
		in.OK, in.ErrorCode = false, "escalate_refused"
		in.Error = clip("the turn asked for the full engine again ("+esc+"); a turn escalates once", 1000)
	}
	end := store.RunnerTurnEnd{State: store.RunnerIdle, Final: clipTurn(in.Final, taskRunnerTextMax), ThreadID: in.ThreadID,
		Archive: in.Archive, ErrorCode: clip(in.ErrorCode, 64), Error: clip(in.Error, 1000)}
	if len(in.Usage) > 0 && json.Valid(in.Usage) && len(in.Usage) < 4096 {
		end.UsageJSON = string(in.Usage)
	}
	if len(files) > 0 {
		b, _ := json.Marshal(files)
		end.FilesJSON = string(b)
	}
	switch {
	case t.Cancel:
		end.State, end.ErrorCode = store.RunnerIdle, "stopped"
	case !in.OK:
		end.State = store.RunnerFailed
		if end.ErrorCode == "" {
			end.ErrorCode = "failed"
		}
	}
	ended, changed, err := s.Store.FinishRunnerTurn(id, t.LeaseOwner, end, now)
	if err != nil {
		credInternal(w, err)
		return
	}
	if !changed {
		httpError(w, http.StatusConflict, "this turn is not yours to end any more")
		return
	}
	var evs []store.RunnerEvent
	if end.Final != "" {
		evs = append(evs, store.RunnerEvent{TaskID: id, Turn: t.Turn, Role: "assistant", Kind: "message", Text: end.Final})
	}
	for _, f := range files {
		evs = append(evs, store.RunnerEvent{TaskID: id, Turn: t.Turn, Role: "assistant", Kind: "file",
			Text: fmt.Sprintf("%s (%d bytes)", f.Path, len(f.Content))})
	}
	switch {
	case end.ErrorCode == "stopped":
		evs = append(evs, store.RunnerEvent{TaskID: id, Turn: t.Turn, Role: "system", Kind: "stopped", Text: "the turn was stopped"})
	case end.State == store.RunnerFailed:
		evs = append(evs, store.RunnerEvent{TaskID: id, Turn: t.Turn, Role: "system", Kind: "error",
			Text: strings.TrimSpace(end.ErrorCode + ": " + end.Error)})
	}
	if ev, ok := runnerUsageEvent(t, in.Usage); ok {
		evs = append(evs, ev)
	}
	if err := s.Store.AddRunnerEvents(evs, now); err != nil {
		log.Printf("task runner: %s: events: %v", t.Ref(), err)
	}
	if len(in.Outputs) > 0 {
		kept := t
		kept.Turn = ended.Turn
		ctx, cancel := context.WithTimeout(context.Background(), 2*time.Minute)
		note := s.keepRunnerOutputs(ctx, kept, in.Outputs, now)
		cancel()
		if note != "" {
			_ = s.Store.AddRunnerEvents([]store.RunnerEvent{{TaskID: id, Turn: t.Turn, Role: "system", Kind: "note", Text: note}}, now)
		}
	}
	s.runnerPassEnd(t.PassID, "turn ended", now)
	if end.State == store.RunnerFailed && strings.Contains(end.Error, PersonBudgetExceeded) {
		s.tmTrialNotice(t.Principal, now) // a spent trial: tell them what to buy (once)
	}
	_ = s.Store.FleetAudit(t.LeaseOwner, "task.runner.end", t.Ref(), ended.State, end.ErrorCode, now)
	s.sessionsChanged.fire()
	writeJSON(w, http.StatusOK, map[string]any{"id": ended.Ref(), "state": ended.State})
}

// --- the sweep ------------------------------------------------------------------

// RunTaskRunner sweeps the runner's queue until ctx ends (on the replica that
// leads it); with the switch off it does nothing.
func (s *Server) RunTaskRunner(ctx context.Context) {
	t := time.NewTicker(taskRunnerTick)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case now := <-t.C:
			if s.Store == nil {
				continue
			}
			if s.taskRunnerMode() == "off" {
				// only to hand runner-bound schedules back to their pods
				if s.runnerSchedulesBound() && s.Elector.Leader(ctx, "task-runner") {
					s.taskRunnerSchedules(now)
				}
				continue
			}
			if !s.Elector.Leader(ctx, "task-runner") {
				continue
			}
			s.TaskRunnerSweep(now)
			s.taskRunnerSchedules(now)
			s.taskRunnerScaleStep(now, true)
		}
	}
}

// TaskRunnerSweep ends what no runner will: a lapsed lease (re-queued once,
// then failed runner_lost), a turn past its deadline, a queued turn nobody
// took in a day; and forgets archives past their 14 days.
func (s *Server) TaskRunnerSweep(now time.Time) {
	running, err := s.Store.RunnerTasksIn(store.RunnerRunning)
	if err != nil {
		log.Printf("task runner: sweep: %v", err)
		return
	}
	changed := false
	for _, t := range running {
		end := func(e store.RunnerTurnEnd, text string) {
			if _, ok, err := s.Store.FinishRunnerTurn(t.ID, "", e, now); err == nil && ok {
				_ = s.Store.AddRunnerEvents([]store.RunnerEvent{{TaskID: t.ID, Turn: t.Turn, Role: "system", Kind: "error", Text: text}}, now)
				s.runnerPassEnd(t.PassID, e.ErrorCode, now)
				changed = true
			}
		}
		switch {
		case t.DeadlineAt != nil && now.After(*t.DeadlineAt):
			end(store.RunnerTurnEnd{State: store.RunnerFailed, ErrorCode: "turn_timeout", Error: "the turn ran past its deadline"},
				"turn_timeout: the turn ran past its deadline")
		case t.LeaseUntil != nil && now.After(*t.LeaseUntil):
			if t.Cancel {
				end(store.RunnerTurnEnd{State: store.RunnerIdle, ErrorCode: "stopped"}, "the turn was stopped")
				continue
			}
			if t.Runtime != "" {
				end(store.RunnerTurnEnd{State: store.RunnerFailed, ErrorCode: "runner_lost", Error: "Runner disconnected. Check tool receipts before retrying."}, "runner_lost: check tool receipts before retrying")
				continue
			}
			if t.Attempt < taskRunnerAttempts {
				if ok, err := s.Store.RequeueRunnerTask(t.ID, now); err == nil && ok {
					s.runnerPassEnd(t.PassID, "runner went silent", now)
					changed = true
				}
				continue
			}
			end(store.RunnerTurnEnd{State: store.RunnerFailed, ErrorCode: "runner_lost", Error: "the runner went silent twice"},
				"runner_lost: the runner went silent twice")
		}
	}
	if queued, err := s.Store.RunnerTasksIn(store.RunnerQueued); err == nil {
		if s.runnerEnginesSweep(queued, now) {
			changed = true
		}
		for _, t := range queued {
			if now.Sub(t.Updated) < taskRunnerQueueTTL {
				continue
			}
			if ok, err := s.Store.ExpireRunnerTask(t.ID, now); err == nil && ok {
				_ = s.Store.AddRunnerEvents([]store.RunnerEvent{{TaskID: t.ID, Turn: t.Turn, Role: "system", Kind: "error",
					Text: "queue_timeout: no runner took the turn in a day"}}, now)
				changed = true
			}
		}
	}
	if s.runnerSitesSweep(now) {
		changed = true
	}
	if _, err := s.Store.DropRunnerArchives(now.Add(-taskRunnerArchiveKeep)); err != nil {
		log.Printf("task runner: drop archives: %v", err)
	}
	if _, err := s.Store.DropRunnerOutputs(now.Add(-taskRunnerOutputsKeep)); err != nil {
		log.Printf("task runner: drop outputs: %v", err)
	}
	if changed {
		s.sessionsChanged.fire()
	}
}

// --- the MCP side -----------------------------------------------------------------

// runnerRow is a runner task as the session tools show it.
func (s *Server) runnerRow(r *http.Request, t store.RunnerTask) SessionRow {
	ref := t.Ref()
	row := SessionRow{ID: ref, Profile: t.Runtime, Title: t.Title, Agent: t.Agent, Machine: taskRunnerMachine, ref: ref, histID: ref,
		aliases: []string{ref}, runner: t.ID, turn: t.Turn}
	if t.Finished != nil && t.State != store.RunnerQueued && t.State != store.RunnerRunning {
		row.turnEnded = *t.Finished
	}
	switch t.State {
	case store.RunnerQueued:
		row.Status, row.State = "working", "queued"
	case store.RunnerRunning:
		row.Status, row.State = "working", "working"
	case store.RunnerIdle:
		row.Status, row.State, row.CanTalk = "idle", "turn_done", true
		if t.ErrorCode == "stopped" {
			row.State = "stopped"
		}
	case store.RunnerFailed:
		row.Status, row.State, row.CanTalk = "needs_you", "failed", true
		row.Why = strings.TrimSpace(t.ErrorCode + ": " + t.Error)
		row.Asking = &SessionAsk{Kind: "failed", Text: clip(row.Why, 500)}
	default:
		row.Status, row.State = "ended", "stopped"
	}
	row.Updated = t.Updated.UTC().Format(time.RFC3339)
	row.URL = s.nodeHubURL(r) + AppPrefix + "/s/" + ref
	return row
}

// runnerRows is pid's runner conversations of the last boardGoneDays, as rows.
func (s *Server) runnerRows(r *http.Request, pid string) []SessionRow {
	ts, err := s.Store.RunnerTasksOf(pid, time.Now().Add(-time.Duration(boardGoneDays)*24*time.Hour))
	if err != nil {
		log.Printf("task runner: rows of %s: %v", pid, err)
		return nil
	}
	out := make([]SessionRow, 0, len(ts))
	for _, t := range ts {
		if strings.HasPrefix(t.IdemKey, sayIdemPrefix) {
			continue // a sentence read for a result page (fleet_schedule_say.go): not a conversation
		}
		out = append(out, s.runnerRow(r, t))
	}
	return out
}

// runnerTaskOf is the caller's own runner task args["id"] names; ok false when
// it names none (the caller falls through to the pod's road).
func (s *Server) runnerTaskOf(pid string, args map[string]any) (store.RunnerTask, bool) {
	id, _ := args["id"].(string)
	n := store.ParseRunnerTaskRef(strings.TrimPrefix(strings.TrimSpace(id), "fid:"))
	if n == 0 {
		return store.RunnerTask{}, false
	}
	t, err := s.Store.RunnerTask(n)
	if err != nil || t.Principal != pid {
		return store.RunnerTask{}, false
	}
	return t, true
}

// runnerSessionTool serves a session tool for a person the runner holds.
// handled false: not the runner's (a pod session of theirs, or a list tool —
// sessionSnapshot merges those).
func (s *Server) runnerSessionTool(r *http.Request, p fleetPrincipal, name string, args map[string]any) (any, bool, error) {
	pid := p.Person
	switch name {
	case "session_new":
		out, err := s.runnerNew(r, p, args)
		return out, true, err
	case "session_read", "session_say", "session_stop", "session_answer":
	default:
		return nil, false, nil
	}
	t, ok := s.runnerTaskOf(pid, args)
	if !ok {
		if id, _ := args["id"].(string); store.ParseRunnerTaskRef(id) != 0 {
			return nil, true, fault("NOT_FOUND", "no such session of yours")
		}
		return nil, false, nil
	}
	switch name {
	case "session_read":
		out, err := s.runnerRead(r, t, args)
		return out, true, err
	case "session_say":
		out, err := s.runnerSay(r, p, t, args)
		return out, true, err
	case "session_stop":
		if err := checkFields(args, []string{"id"}); err != nil {
			return nil, true, err
		}
		after, err := s.Store.StopRunnerTask(t.ID, pid, time.Now())
		if err != nil {
			return nil, true, err
		}
		s.sessionsChanged.fire()
		row := s.runnerRow(r, after)
		return map[string]any{"id": row.ID, "url": row.URL, "state": row.State,
			"meaning": "The task's current turn is being stopped; the conversation stays open (session_say starts its next turn)."}, true, nil
	}
	return nil, true, fault("INVALID_STATE", "this session is not asking anything: a runner task never asks")
}

func (s *Server) runnerNew(r *http.Request, p fleetPrincipal, args map[string]any) (any, error) {
	if err := checkFields(args, []string{"items", "idempotency_key"}); err != nil {
		return nil, err
	}
	key, err := idemKey(args)
	if err != nil {
		return nil, err
	}
	items, err := s.sessionNewItems(args)
	if err != nil {
		return nil, err
	}
	now := time.Now()
	for _, item := range items {
		if item.Profile != "" {
			if err := s.authorize(p, "runtime:use", ""); err != nil {
				return nil, err
			}
		}
	}
	results := make([]map[string]any, len(items))
	opened := 0
	for i, it := range items {
		res := map[string]any{"index": i}
		agent := it.Agent
		if !it.AgentSaid && it.Model == "" && s.runnerEngineFor(p.Person) == store.RunnerEngineLight {
			agent = "codex" // no agent named, the light engine on: Codex, so it may run in either cluster
		}
		placed, engine, siteNote, engineNote := s.runnerPlaceTurn(p.Person, agent, it.Site, it.Engine, it.Text, now)
		if it.Profile != "" {
			profile, _, e := s.runtimeProfileFor(p.Person, it.Profile)
			if e == nil {
				placed, engine, e = s.runtimePlacement(p.Person, profile, it.Text, now)
			}
			if e != nil {
				res["state"], res["error"] = "failed", e.Error()
				results[i] = res
				continue
			}
			agent, it.Model, it.Site = profile.Agent, profile.Model, profile.Site
			siteNote, engineNote = "", ""
		}
		t, created, err := s.Store.CreateRunnerTask(store.RunnerTask{Runtime: it.Profile, Principal: p.Person, Agent: agent, Model: it.Model,
			Title: runnerTitle(it.Text), IdemKey: key + "#" + strconv.Itoa(i), Prompt: it.Text, Site: it.Site, Placed: placed,
			Engine: engine}, now)
		if err != nil {
			res["state"], res["error"] = "failed", errorObject(err)
			results[i] = res
			continue
		}
		if t.Runtime != it.Profile {
			res["state"], res["error"] = "failed", "idempotency key already used with another profile"
			results[i] = res
			continue
		}
		opened++
		row := s.runnerRow(r, t)
		res["state"], res["id"], res["url"], res["agent"], res["engine"] = "opened", row.ID, row.URL, t.Agent, t.EngineOf()
		if t.Model != "" {
			res["model"] = t.Model
		}
		if !created {
			res["replayed"] = true
		}
		res["site"] = runnerSiteWord(t.Pool())
		if t.Runtime != "" {
			res["profile"] = t.Runtime
		}
		var notes []string
		for _, n := range []string{siteNote, engineNote} {
			if created && n != "" {
				notes = append(notes, n)
				_ = s.Store.AddRunnerEvents([]store.RunnerEvent{{TaskID: t.ID, Turn: 1, Role: "system", Kind: "note", Text: n}}, now)
			}
		}
		if it.Repo != "" {
			notes = append(notes, "repo "+it.Repo+" was not used: a task here starts in a fresh, empty directory")
		}
		if it.Machine != "" && it.Machine != "auto" {
			notes = append(notes, "machine "+it.Machine+" was not used: tasks run on the shared task runner")
		}
		if len(notes) > 0 {
			res["note"] = strings.Join(notes, "; ")
		}
		results[i] = res
	}
	if opened > 0 {
		s.sessionsChanged.fire()
		s.taskRunnerNudge()
	}
	return map[string]any{"sessions": results, "opened": opened, "failed": len(results) - opened,
		"meaning": "Each opened session has its first line as its first turn. A session's row can take a few seconds to reach sessions_list."}, nil
}

func runnerTitle(text string) string {
	line := strings.TrimSpace(text)
	if i := strings.IndexByte(line, '\n'); i >= 0 {
		line = strings.TrimSpace(line[:i])
	}
	if utf8.RuneCountInString(line) > 80 {
		line = string([]rune(line)[:80]) + "…"
	}
	return line
}

func (s *Server) runnerRead(r *http.Request, t store.RunnerTask, args map[string]any) (any, error) {
	if err := checkFields(args, []string{"id"}, "limit"); err != nil {
		return nil, err
	}
	limit := 20
	if v, ok := args["limit"]; ok {
		n, err := argInt(v, "limit", 1, 50)
		if err != nil {
			return nil, err
		}
		limit = n
	}
	evs, more, err := s.Store.RunnerEvents(t.ID, limit)
	if err != nil {
		return nil, err
	}
	turns := []map[string]any{}
	for _, e := range evs {
		turns = append(turns, map[string]any{"role": e.Role, "kind": e.Kind, "text": clipTurn(e.Text, 2000)})
	}
	row := s.runnerRow(r, t)
	out := map[string]any{"id": row.ID, "turns": turns, "more_before": more, "source": "task-runner",
		"note": "Each turn's text is clipped to 2000 characters; a step's output is never included. outputs holds the files the last turn left in its directory.",
		"url":  row.URL}
	if t.Runtime != "" {
		out["profile"] = t.Runtime
	}
	if t.FilesJSON != "" {
		var files []runnerFile
		if json.Unmarshal([]byte(t.FilesJSON), &files) == nil && len(files) > 0 {
			out["outputs"] = files
		}
	}
	if links := s.runnerOutputLinks(r, t); len(links) > 0 {
		out["output_files"] = links
		out["note"] = out["note"].(string) + " output_files are the files the task left in outputs/ (kept 30 days); each url opens or downloads one (a signed link lasts an hour — read again for a fresh one)."
	}
	return out, nil
}

func (s *Server) runnerSay(r *http.Request, p fleetPrincipal, t store.RunnerTask, args map[string]any) (any, error) {
	if err := checkFields(args, []string{"id", "text", "idempotency_key"}, "engine"); err != nil {
		return nil, err
	}
	asked, err := parseRunnerEngine(args["engine"])
	if err != nil {
		return nil, err
	}
	key, err := idemKey(args)
	if err != nil {
		return nil, err
	}
	text, _ := args["text"].(string)
	if strings.TrimSpace(text) == "" {
		return nil, fault("INVALID_ARGUMENT", "text is empty")
	}
	if utf8.RuneCountInString(text) > taskRunnerTextMax {
		return nil, fault("INVALID_ARGUMENT", "text is at most 20000 characters")
	}
	if t.Runtime != "" {
		if e := s.authorize(p, "runtime:use", ""); e != nil {
			return nil, e
		}
	}
	out, err, replay := sessionIdems.once("say\x00"+p.Actor+"\x00"+key, argsDigest([]string{t.Ref(), text, asked}), func() (any, error) {
		now := time.Now()
		placed, engine, siteNote, engineNote := s.runnerPlaceTurn(p.Person, t.Agent, t.Site, asked, text, now)
		if t.Runtime != "" {
			if asked != "" {
				return nil, fault("INVALID_ARGUMENT", "a saved profile controls the engine")
			}
			profile, _, e := s.runtimeProfileFor(p.Person, t.Runtime)
			if e != nil {
				return nil, fault("INVALID_STATE", e.Error())
			}
			placed, engine, e = s.runtimePlacement(p.Person, profile, text, now)
			if e != nil {
				return nil, fault("INVALID_STATE", e.Error())
			}
			siteNote, engineNote = "", ""
		}
		next, err := s.Store.FollowUpRunnerTask(t.ID, p.Person, text, placed, engine, now)
		for _, n := range []string{siteNote, engineNote} {
			if err == nil && n != "" {
				_ = s.Store.AddRunnerEvents([]store.RunnerEvent{{TaskID: t.ID, Turn: next.Turn, Role: "system", Kind: "note", Text: n}}, now)
			}
		}
		if errors.Is(err, store.ErrRunnerState) {
			cur, _ := s.Store.RunnerTask(t.ID)
			if cur.State == store.RunnerCancelled {
				return nil, fault("INVALID_STATE", "this session has ended; start a new one with session_new")
			}
			return nil, fault("INVALID_STATE", "this session is still working on its turn; wait until it is done, then say")
		}
		if err != nil {
			return nil, err
		}
		s.sessionsChanged.fire()
		s.taskRunnerNudge()
		row := s.runnerRow(r, next)
		return map[string]any{"id": row.ID, "delivery": deliveryID(p.Actor, key), "state": "sent", "url": row.URL,
			"meaning": "The session took the line as its next turn. Read it with session_read or wait."}, nil
	})
	if replay && err == nil {
		if m, ok := out.(map[string]any); ok {
			c := map[string]any{"replayed": true}
			for k, v := range m {
				c[k] = v
			}
			return c, nil
		}
	}
	return out, err
}
