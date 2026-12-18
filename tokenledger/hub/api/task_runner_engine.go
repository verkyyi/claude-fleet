package api

import (
	"encoding/json"
	"fmt"
	"log"
	"regexp"
	"strings"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/schedule"
)

// Runner engines (docs/dev/TASK-RUNNER.md «Engines»): each turn runs on one of
// two engines —
//
//	full   the agent's CLI in a throwaway HOME and directory, its shell in a
//	       sandbox (today's road)
//	light  the agent's SDK in-process: web search, a guarded web fetch, its
//	       answer — no shell, no files, no sandbox; many at once per runner
//
// The hub decides per task: a rule reads the words (code, files, repos, data
// processing ⇒ full; else light) unless the person named the engine; the
// switch below holds it all at full until it is turned on. A light run that
// finds it needs a shell calls escalate: its turn is queued again on full —
// once a turn — and the task's events say why.
//
//	fleet.task_runner.engine              full (default: nothing changes) · light
//	fleet.task_runner.engine.<principal>  full · light — that person's, over the switch
//
// With light on but no light-capable runner live in the turn's pool, the turn
// runs on full (said in its events). The no-Claude-in-ACK rule is the agent's,
// so it holds for both engines unchanged.

const (
	TaskRunnerEngineKey    = "fleet.task_runner.engine"
	TaskRunnerEnginePrefix = "fleet.task_runner.engine."
)

func init() {
	taskRunnerSettingKeys[TaskRunnerEngineKey] = true
	hubSettings[TaskRunnerEngineKey] = hubSetting{def: "full",
		help: "the task runner's engine: full (default; every turn runs the agent's CLI with a sandboxed shell) · light (turns the rule finds need no shell run the agent's SDK in-process — search, fetch, write); " + TaskRunnerEnginePrefix + "<principal> overrides it for one person",
		check: func(_ *Server, v string) (string, string) {
			if v = strings.ToLower(strings.TrimSpace(v)); v == store.RunnerEngineFull || v == store.RunnerEngineLight {
				return v, ""
			}
			return "", TaskRunnerEngineKey + " is full or light"
		}}
}

// taskRunnerEnginePersonKey parses fleet.task_runner.engine.<principal>.
func taskRunnerEnginePersonKey(key string) (string, bool) {
	rest, ok := strings.CutPrefix(key, TaskRunnerEnginePrefix)
	if !ok || !isPerson(rest) {
		return "", false
	}
	return rest, true
}

// runnerEngineFor is the engine switch for pid: their own key, else the hub's.
func (s *Server) runnerEngineFor(pid string) string {
	settings, err := s.Store.FleetSettings()
	if err != nil {
		return store.RunnerEngineFull
	}
	v := strings.ToLower(strings.TrimSpace(settings[TaskRunnerEnginePrefix+pid]))
	if v == "" {
		v = strings.ToLower(strings.TrimSpace(settings[TaskRunnerEngineKey]))
	}
	if v == store.RunnerEngineLight {
		return store.RunnerEngineLight
	}
	return store.RunnerEngineFull
}

// runnerFullWords are what a task's words say when it needs a shell, files or
// code: any one ⇒ full. Everything else (search, read, summarize, write,
// deliver) is light. Word-bounded where a short word would hit inside others.
var runnerFullWords = regexp.MustCompile(`(?i)(\bpython\d?\b|\bpip3?\b|\bscripts?\b|\bcode\b|\bcoding\b|\.py\b|\bfiles?\b|\brepos?\b|` +
	`\brepository\b|\bgit\b|github|gitlab|\bshell\b|\bbash\b|\bterminal\b|command[- ]line|\bcli\b|\bcsv\b|\bexcel\b|\bxlsx?\b|` +
	`spreadsheet|akshare|tushare|pandas|numpy|matplotlib|jupyter|notebook|\bsql\b|database|\bcompile\b|\bnpm\b|\bdocker\b|` +
	`\bdownload\b|\bunzip\b|\bpdf\b|\bplot\b|\bchart\b|` +
	`代码|脚本|文件|仓库|命令行|终端|表格|编程|程序|数据库|下载|画图|图表|爬虫|运行)`)

// classifyEngine is the engine a task's words ask for, and the word that said
// so ("" for light).
func classifyEngine(text string) (string, string) {
	if m := runnerFullWords.FindString(text); m != "" {
		return store.RunnerEngineFull, strings.ToLower(m)
	}
	return store.RunnerEngineLight, ""
}

// scheduleEngine is the engine spec's runs ask for: the one the person named,
// else the rule on its prompt (a repo named ⇒ full: it means a checkout).
func scheduleEngine(spec schedule.Spec) string {
	if spec.EngineSet && spec.Engine != "" {
		return spec.Engine
	}
	if spec.Repo != "" {
		return store.RunnerEngineFull
	}
	eng, _ := classifyEngine(spec.Prompt)
	return eng
}

// parseRunnerEngine reads an engine argument: auto ("" too) · light · full.
func parseRunnerEngine(v any) (string, error) {
	if v == nil {
		return "", nil
	}
	sv, ok := v.(string)
	if !ok {
		return "", fault("INVALID_ARGUMENT", "engine is auto, light or full")
	}
	switch sv = strings.ToLower(strings.TrimSpace(sv)); sv {
	case "", "auto":
		return "", nil
	case store.RunnerEngineLight, store.RunnerEngineFull:
		return sv, nil
	}
	return "", fault("INVALID_ARGUMENT", "engine is auto, light or full")
}

// runnerEngine is the engine a new turn of pid's agent task runs on in pool:
// full unless pid's switch is light and the task (asked, else the rule on its
// words) is light and a light-capable runner of that agent is live in pool.
// note says why when light was wanted and full is the answer.
func (s *Server) runnerEngine(pid, agent, asked, text, pool string, now time.Time) (string, string) {
	if s.runnerEngineFor(pid) != store.RunnerEngineLight {
		return store.RunnerEngineFull, ""
	}
	want := asked
	if want == "" {
		want, _ = classifyEngine(text)
	}
	if want != store.RunnerEngineLight {
		return store.RunnerEngineFull, ""
	}
	if !s.runnerLightLive(pool, agent, now) {
		return store.RunnerEngineFull, "no light-engine runner is up; this turn runs on the full engine"
	}
	return store.RunnerEngineLight, ""
}

// runnerLightLive says whether a runner of pool able to run agent on the light
// engine claimed within fleet.task_runner.ack_live_minutes — or, for the aws
// pool while the hub scales it to zero (task_runner_scale.go), within
// runnerScaledLightLookback: a runner put to sleep claims nothing, yet the
// wake a queued turn sends brings the same runner back, so its light engine
// still counts (else every turn of a sleeping runner would be run full).
func (s *Server) runnerLightLive(pool, agent string, now time.Time) bool {
	live := time.Duration(s.taskRunnerInt(TaskRunnerAckLiveKey, 5)) * time.Minute
	if pool != store.RunnerSiteACK {
		if _, _, scaled := s.taskRunnerAutoscale(); scaled && live < runnerScaledLightLookback {
			live = runnerScaledLightLookback
		}
	}
	ok, err := s.Store.RunnerLive(pool, agent, store.RunnerEngineLight, now.Add(-live))
	return err == nil && ok
}

// runnerClaimEngines reads a claim's engines (nil: full only — a runner from
// before engines).
func runnerClaimEngines(said []string) ([]string, error) {
	var out []string
	for _, e := range said {
		switch e = strings.ToLower(strings.TrimSpace(e)); e {
		case store.RunnerEngineFull, store.RunnerEngineLight:
			out = append(out, e)
		default:
			return nil, fmt.Errorf("engines is a list of full, light")
		}
	}
	if len(said) > 0 && len(out) == 0 {
		return nil, fmt.Errorf("engines is a list of full, light")
	}
	return out, nil
}

// runnerUsageEvent is the turn's token count as one event line, so light and
// full can be compared (session_read and the database alike).
func runnerUsageEvent(t store.RunnerTask, raw json.RawMessage) (store.RunnerEvent, bool) {
	var u map[string]any
	if len(raw) == 0 || json.Unmarshal(raw, &u) != nil || len(u) == 0 {
		return store.RunnerEvent{}, false
	}
	out := map[string]any{"engine": t.EngineOf(), "agent": t.Agent}
	for k, v := range u {
		if _, ok := v.(float64); ok && len(k) <= 40 {
			out[k] = v
		}
	}
	b, _ := json.Marshal(out)
	return store.RunnerEvent{TaskID: t.ID, Turn: t.Turn, Role: "system", Kind: "usage", Text: clip(string(b), 1000)}, true
}

// runnerEscalate hands owner's running light turn t to the full engine
// (queued again, the same words); false when it cannot (not light, already
// escalated this turn) — the caller ends the turn as failed instead.
func (s *Server) runnerEscalate(t store.RunnerTask, owner, reason string, usage json.RawMessage, now time.Time) bool {
	if t.Runtime != "" {
		p, _, e := s.runtimeTaskProfile(t)
		if e != nil || p.Engine != "auto" || p.Site == "cn" || len(p.Tools) > 0 {
			return false
		}
	}
	if t.EngineOf() != store.RunnerEngineLight {
		return false
	}
	ok, err := s.Store.EscalateRunnerTask(t.ID, owner, now)
	if err != nil || !ok {
		return false
	}
	reason = clip(strings.TrimSpace(reason), 500)
	if reason == "" {
		reason = "it needs a shell or files"
	}
	evs := []store.RunnerEvent{{TaskID: t.ID, Turn: t.Turn, Role: "system", Kind: "note",
		Text: "the light engine handed this turn to the full engine: " + reason}}
	if ev, ok := runnerUsageEvent(t, usage); ok {
		evs = append([]store.RunnerEvent{ev}, evs...)
	}
	_ = s.Store.AddRunnerEvents(evs, now)
	s.runnerPassEnd(t.PassID, "escalated", now)
	_ = s.Store.FleetAudit(owner, "task.runner.escalate", t.Ref(), "full", reason, now)
	// an ack turn's full run is aws's when the ack runners run light only: at once
	if t.Pool() == store.RunnerSiteACK && s.runnerACKLightOnly(t.Agent, now) {
		s.runnerMoveToAWS(t, runnerACKFullNote, now)
	}
	s.sessionsChanged.fire()
	s.taskRunnerNudge()
	return true
}

// runnerEnginesSweep moves a queued light turn to full when no light runner
// can take it: the person's switch went back to full (at once), or none of
// its pool and agent live for cn_wait_seconds since it was queued.
func (s *Server) runnerEnginesSweep(queued []store.RunnerTask, now time.Time) bool {
	wait := time.Duration(s.taskRunnerInt(TaskRunnerCNWaitKey, 60)) * time.Second
	changed := false
	for _, t := range queued {
		if t.Runtime != "" || t.EngineOf() != store.RunnerEngineLight {
			continue
		}
		var why string
		switch {
		case s.runnerEngineFor(t.Principal) != store.RunnerEngineLight:
			why = "the light engine was switched off"
		case s.runnerLightLive(t.Pool(), t.Agent, now) || now.Sub(t.Updated) < wait:
			continue
		default:
			why = fmt.Sprintf("no light-engine runner answered within %d s", int(wait.Seconds()))
		}
		if ok, err := s.Store.SetRunnerEngine(t.ID, store.RunnerEngineLight, store.RunnerEngineFull, now); err != nil || !ok {
			continue
		}
		_ = s.Store.AddRunnerEvents([]store.RunnerEvent{{TaskID: t.ID, Turn: t.Turn, Role: "system", Kind: "note",
			Text: why + "; this turn runs on the full engine instead"}}, now)
		_ = s.Store.FleetAudit("hub", "task.runner.engine.fallback", t.Ref(), "full", why, now)
		changed = true
	}
	return changed
}

// runnerSchedulesEngineBackfill gives every runner-bound schedule of a person
// on the light switch that has no engine yet the rule's answer on its prompt
// (the leader's pass; once per schedule — the spec then carries it).
func (s *Server) runnerSchedulesEngineBackfill(rows []store.Schedule, now time.Time) {
	for _, row := range rows {
		if row.Spec.Engine != "" || row.Spec.Deleted || s.runnerEngineFor(row.Owner) != store.RunnerEngineLight {
			continue
		}
		eng, why := scheduleEngine(row.Spec), ""
		if eng == store.RunnerEngineFull {
			if _, w := classifyEngine(row.Spec.Prompt); w != "" {
				why = "(" + w + ")"
			} else {
				why = "(repo)"
			}
		}
		if err := s.Store.SetScheduleEngine(row.Owner, row.Spec.ID, row.Spec.Revision, eng); err != nil {
			log.Printf("task runner: schedule %s engine: %v", row.Spec.ID, err)
			continue
		}
		_ = s.Store.FleetAudit("hub", "schedule.runner.engine", row.Spec.ID, row.Owner, strings.TrimSpace(eng+" "+why), now)
	}
}

// runnerHistoryItem is one earlier line (user) or answer (assistant).
type runnerHistoryItem struct {
	Role string `json:"role"`
	Text string `json:"text"`
}

// runnerLightHistory is t's earlier turns — each person's line and the
// answer, the last 8, each clipped to 4000 characters — oldest first: what a
// light run is told of the conversation so far.
func (s *Server) runnerLightHistory(t store.RunnerTask) []runnerHistoryItem {
	evs, _, err := s.Store.RunnerEvents(t.ID, 200)
	if err != nil {
		return nil
	}
	var out []runnerHistoryItem
	for _, e := range evs {
		if e.Turn < t.Turn && e.Kind == "message" && (e.Role == "user" || e.Role == "assistant") {
			out = append(out, runnerHistoryItem{Role: e.Role, Text: clipTurn(e.Text, 4000)})
		}
	}
	if len(out) > 8 {
		out = out[len(out)-8:]
	}
	return out
}
