package api

import (
	"bytes"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/schedule"
)

// The runner's two engines (task_runner_engine.go, docs/dev/TASK-RUNNER.md
// «Engines»): the switch off changes nothing; on, the rule (or the person)
// picks light, a light-capable runner takes it, escalate hands it to full once.

// runnerEngineNew opens one session for who; agent "" = not named, engine "" = not said.
func runnerEngineNew(t *testing.T, h *harness, who, key, text, agent, engine string) map[string]any {
	t.Helper()
	item := map[string]any{"text": text}
	if agent != "" {
		item["agent"] = agent
	}
	if engine != "" {
		item["engine"] = engine
	}
	out, err := h.srv.CallSessionTool(agentReq(who, "worker:start"), "session_new", map[string]any{
		"idempotency_key": runnerKey(key), "items": []any{item}})
	if err != nil {
		t.Fatal(err)
	}
	it := out.(map[string]any)["sessions"].([]map[string]any)[0]
	if it["state"] != "opened" {
		t.Fatalf("session_new: %v", it)
	}
	return it
}

// runnerEngineClaim claims as runner on site with engines (nil = not said).
func runnerEngineClaim(t *testing.T, h *harness, tok, runner, site string, agents, engines []string) []map[string]any {
	t.Helper()
	body := map[string]any{"runner": runner, "max": 8}
	if site != "" {
		body["site"] = site
	}
	if agents != nil {
		body["agents"] = agents
	}
	if engines != nil {
		body["engines"] = engines
	}
	st, out := svcDo(t, h, http.MethodPost, TaskRunnerPath+"claim", tok, body)
	if st != http.StatusOK {
		t.Fatalf("claim: %d %v", st, out)
	}
	var tasks []map[string]any
	for _, x := range out["tasks"].([]any) {
		tasks = append(tasks, x.(map[string]any))
	}
	return tasks
}

func runnerTaskRow(t *testing.T, h *harness, id string) store.RunnerTask {
	t.Helper()
	tk, err := h.srv.Store.RunnerTask(store.ParseRunnerTaskRef(id))
	if err != nil {
		t.Fatal(err)
	}
	return tk
}

func runnerEventsOf(t *testing.T, h *harness, id string) []store.RunnerEvent {
	t.Helper()
	evs, _, err := h.srv.Store.RunnerEvents(store.ParseRunnerTaskRef(id), 200)
	if err != nil {
		t.Fatal(err)
	}
	return evs
}

var bothEngines = []string{"full", "light"}

// The rule: words that mean code, files, repos or data processing ⇒ full;
// everything else (search, read, summarize, write, deliver) ⇒ light.
func TestTaskRunnerEngineClassify(t *testing.T) {
	for _, c := range []struct {
		text, want string
	}{
		{"Summarize today's AI news and send me the five biggest stories", "light"},
		{"每天早上搜索新能源行业新闻，写一份简报", "light"},
		{"Find the best ramen in Cupertino and write a short guide", "light"},
		{"Compare the pricing pages of Notion and Coda", "light"},
		{"Translate this paragraph into Japanese: hello world", "light"},
		{"Read https://example.com/post and give me the key points", "light"},
		{"profile the description of a scripture", "light"}, // "script" only as a word
		{"filed under travel: plan a weekend in Kyoto", "light"},
		{"Write a Python script that resizes images", "full"},
		{"pip install requests and fetch the page", "full"},
		{"Open the repo and fix the failing test", "full"},
		{"git clone the project and count lines", "full"},
		{"run this in a shell: ls -la", "full"},
		{"Clean up this CSV and give me totals", "full"},
		{"把这个 Excel 表格按月份汇总", "full"},
		{"用 akshare 拉一下今天的 A 股行情", "full"},
		{"analyze sales.py for bugs", "full"},
		{"写一段代码统计字数", "full"},
		{"把附件文件转成 PDF", "full"},
		{"Make a chart of Bitcoin's price this month", "full"},
		{"query the database for last week's orders", "full"},
	} {
		if got, _ := classifyEngine(c.text); got != c.want {
			t.Errorf("classifyEngine(%q) = %s; want %s", c.text, got, c.want)
		}
	}
	// a schedule: the person's word wins; a repo means full
	if got := scheduleEngine(schedule.Spec{Prompt: "write python", Engine: "light", EngineSet: true}); got != "light" {
		t.Errorf("a named engine was overruled: %s", got)
	}
	if got := scheduleEngine(schedule.Spec{Prompt: "summarize the news", Repo: "o/r"}); got != "full" {
		t.Errorf("a schedule with a repo: %s", got)
	}
	if got := scheduleEngine(schedule.Spec{Prompt: "summarize the news", Engine: "full"}); got != "light" {
		t.Errorf("an unnamed engine was not re-read from the prompt: %s", got)
	}
}

// Off (the default): every turn is full, an unnamed agent is claude, a runner
// from before engines takes everything as before, and nothing is said.
func TestTaskRunnerEngineOffAddsNothing(t *testing.T) {
	h, tok := runnerRig(t)
	runnerSet(t, h, TaskRunnerKey, "on", TaskRunnerPrefix+pAlice, "on")
	_ = runnerEngineClaim(t, h, tok, "l0", "", nil, bothEngines) // a light runner is even up
	it := runnerEngineNew(t, h, pAlice, "o1", "summarize the news", "", "light")
	if it["agent"] != "claude" || it["engine"] != "full" || it["note"] != nil {
		t.Fatalf("off: %v", it)
	}
	got := runnerEngineClaim(t, h, tok, "old", "", nil, nil)
	if len(got) != 1 || got[0]["engine"] != "full" || got[0]["history"] != nil {
		t.Fatalf("a runner from before engines got %v", got)
	}
}

// A light Codex turn end to end: classified light, an unnamed agent is Codex,
// only a light-capable runner takes it, its usage is one event; a follow-up
// that needs a shell runs full; a light follow-up carries the history.
func TestTaskRunnerLightCodexTurn(t *testing.T) {
	h, tok := runnerRig(t)
	runnerSet(t, h, TaskRunnerKey, "on", TaskRunnerPrefix+pAlice, "on", TaskRunnerEngineKey, "light")
	_ = runnerEngineClaim(t, h, tok, "l1", "", nil, bothEngines)
	it := runnerEngineNew(t, h, pAlice, "x1", "Summarize today's AI news", "", "")
	id := it["id"].(string)
	if it["agent"] != "codex" || it["engine"] != "light" {
		t.Fatalf("light codex: %v", it)
	}
	if got := runnerEngineClaim(t, h, tok, "old", "", nil, nil); len(got) != 0 {
		t.Fatalf("a full-only runner took a light turn: %v", got)
	}
	got := runnerEngineClaim(t, h, tok, "l1", "", nil, bothEngines)
	if len(got) != 1 || got[0]["engine"] != "light" || got[0]["agent"] != "codex" {
		t.Fatalf("the light runner got %v", got)
	}
	if st, res := svcDo(t, h, http.MethodPost, TaskRunnerPath+id+"/result", tok, map[string]any{"runner": "l1", "ok": true,
		"final": "Five stories.", "usage": map[string]any{"input_tokens": 1200, "output_tokens": 300, "cached_input_tokens": 0}}); st != http.StatusOK || res["state"] != store.RunnerIdle {
		t.Fatalf("result: %d %v", st, res)
	}
	var usage map[string]any
	for _, e := range runnerEventsOf(t, h, id) {
		if e.Kind == "usage" {
			_ = json.Unmarshal([]byte(e.Text), &usage)
		}
	}
	if usage["engine"] != "light" || usage["agent"] != "codex" || usage["input_tokens"] != float64(1200) {
		t.Fatalf("usage event %v", usage)
	}
	// a follow-up that needs a shell: full, whoever claims
	if _, err := h.srv.CallSessionTool(agentReq(pAlice, "worker:message"), "session_say",
		map[string]any{"id": id, "text": "now write a python script that does this daily", "idempotency_key": runnerKey("x2")}); err != nil {
		t.Fatal(err)
	}
	if tk := runnerTaskRow(t, h, id); tk.EngineOf() != "full" {
		t.Fatalf("a shell follow-up runs %s", tk.EngineOf())
	}
	got = runnerEngineClaim(t, h, tok, "l1", "", nil, bothEngines)
	if len(got) != 1 || got[0]["engine"] != "full" {
		t.Fatalf("follow-up %v", got)
	}
	svcDo(t, h, http.MethodPost, TaskRunnerPath+id+"/result", tok, map[string]any{"runner": "l1", "ok": true, "final": "Script written."})
	// a light follow-up is told the conversation so far
	if _, err := h.srv.CallSessionTool(agentReq(pAlice, "worker:message"), "session_say",
		map[string]any{"id": id, "text": "make the summary shorter", "idempotency_key": runnerKey("x3")}); err != nil {
		t.Fatal(err)
	}
	got = runnerEngineClaim(t, h, tok, "l1", "", nil, bothEngines)
	if len(got) != 1 || got[0]["engine"] != "light" {
		t.Fatalf("light follow-up %v", got)
	}
	hist, _ := got[0]["history"].([]any)
	if len(hist) != 4 || hist[0].(map[string]any)["text"] != "Summarize today's AI news" || hist[3].(map[string]any)["text"] != "Script written." {
		t.Fatalf("history %v", hist)
	}
}

// A light Claude turn: aws only, whatever ack runner is light-capable; and
// the claim of an ack runner saying light still gets no Claude.
func TestTaskRunnerLightClaudeNeverOnACK(t *testing.T) {
	h, tok := runnerRig(t)
	ackTok := svcSetup(t, h, "tokenman-runner-ack", "tasks:run")
	runnerSet(t, h, TaskRunnerKey, "on", TaskRunnerPrefix+pAlice, "on", TaskRunnerEngineKey, "light",
		TaskRunnerSitesKey, "aws,ack", TaskRunnerAckRunnersKey, "svc:tokenman-runner-ack")
	_ = runnerEngineClaim(t, h, ackTok, "a1", "ack", []string{"codex"}, bothEngines)
	_ = runnerEngineClaim(t, h, tok, "w1", "aws", nil, bothEngines)
	it := runnerEngineNew(t, h, pAlice, "c1", "Find three good hiking trails near Cupertino", "claude", "")
	id := it["id"].(string)
	if it["engine"] != "light" || it["agent"] != "claude" || it["site"] != "global" {
		t.Fatalf("light claude: %v", it)
	}
	for _, c := range []struct {
		runner string
		agents []string
	}{{"a2", []string{"claude", "codex"}}, {"a3", nil}, {"a4", []string{"claude"}}} {
		if got := runnerEngineClaim(t, h, ackTok, c.runner, "ack", c.agents, bothEngines); len(got) != 0 {
			t.Fatalf("ack runner %+v was handed light claude %v", c, got)
		}
	}
	got := runnerEngineClaim(t, h, tok, "w1", "aws", nil, bothEngines)
	if len(got) != 1 || got[0]["id"] != id || got[0]["engine"] != "light" {
		t.Fatalf("the aws light runner got %v", got)
	}
	// and an escalated light claude turn stays in aws
	if st, res := svcDo(t, h, http.MethodPost, TaskRunnerPath+id+"/result", tok, map[string]any{"runner": "w1", "ok": false,
		"escalate": "needs a shell"}); st != http.StatusOK || res["state"] != store.RunnerQueued {
		t.Fatalf("escalate: %d %v", st, res)
	}
	if p := runnerPoolOf(t, h, id); p != store.RunnerSiteAWS {
		t.Fatalf("an escalated claude turn moved to %s", p)
	}
	if got := runnerEngineClaim(t, h, ackTok, "a1", "ack", []string{"codex"}, bothEngines); len(got) != 0 {
		t.Fatalf("ack runner got the escalated claude turn %v", got)
	}
}

// Escalate: the light run ends, the same turn is queued on full with the
// reason in its events, once; a second escalate fails the turn.
func TestTaskRunnerEscalate(t *testing.T) {
	h, tok := runnerRig(t)
	runnerSet(t, h, TaskRunnerKey, "on", TaskRunnerPrefix+pAlice, "on", TaskRunnerEngineKey, "light")
	_ = runnerEngineClaim(t, h, tok, "l1", "", nil, bothEngines)
	id := runnerEngineNew(t, h, pAlice, "e1", "Look up the weather in Shanghai", "codex", "")["id"].(string)
	got := runnerEngineClaim(t, h, tok, "l1", "", nil, []string{"light"})
	if len(got) != 1 || got[0]["engine"] != "light" {
		t.Fatalf("claimed %v", got)
	}
	pass := got[0]["pass"].(string)
	// another runner may not escalate it
	if st, _ := svcDo(t, h, http.MethodPost, TaskRunnerPath+id+"/result", tok, map[string]any{"runner": "l2", "ok": false,
		"escalate": "x"}); st != http.StatusConflict {
		t.Fatalf("another runner's escalate: %d", st)
	}
	st, res := svcDo(t, h, http.MethodPost, TaskRunnerPath+id+"/result", tok, map[string]any{"runner": "l1", "ok": false,
		"escalate": "the page needs a CSV parsed", "usage": map[string]any{"input_tokens": 50, "output_tokens": 5}})
	if st != http.StatusOK || res["state"] != store.RunnerQueued || res["engine"] != "full" {
		t.Fatalf("escalate: %d %v", st, res)
	}
	tk := runnerTaskRow(t, h, id)
	if tk.State != store.RunnerQueued || tk.EngineOf() != "full" || tk.Escalations != 1 || tk.Turn != 1 || tk.Attempt != 0 {
		t.Fatalf("escalated row %+v", tk)
	}
	if v, _ := h.srv.verifySessionCred(pass, pAlice, "codex", true, time.Now()); v.Valid {
		t.Fatal("the light run's pass outlived it")
	}
	var note, usage bool
	for _, e := range runnerEventsOf(t, h, id) {
		note = note || (e.Kind == "note" && strings.Contains(e.Text, "the page needs a CSV parsed"))
		usage = usage || (e.Kind == "usage" && strings.Contains(e.Text, `"engine":"light"`))
	}
	if !note || !usage {
		t.Fatalf("events: note %v usage %v", note, usage)
	}
	// a light-only runner does not take it; a full one does, the same words
	if got := runnerEngineClaim(t, h, tok, "l1", "", nil, []string{"light"}); len(got) != 0 {
		t.Fatalf("a light-only runner took the escalated turn %v", got)
	}
	got = runnerEngineClaim(t, h, tok, "f1", "", nil, nil)
	if len(got) != 1 || got[0]["engine"] != "full" || got[0]["prompt"] != "Look up the weather in Shanghai" || got[0]["turn"] != float64(1) {
		t.Fatalf("the full runner got %v", got)
	}
	// escalating again (the full run said so): refused, the turn fails saying why
	st, res = svcDo(t, h, http.MethodPost, TaskRunnerPath+id+"/result", tok, map[string]any{"runner": "f1", "ok": true, "escalate": "again"})
	if st != http.StatusOK || res["state"] != store.RunnerFailed {
		t.Fatalf("second escalate: %d %v", st, res)
	}
	if tk := runnerTaskRow(t, h, id); tk.ErrorCode != "escalate_refused" || tk.Escalations != 1 {
		t.Fatalf("after a second escalate %+v", tk)
	}
	// the store's own guard: one a turn
	if ok, _ := h.srv.Store.EscalateRunnerTask(tk.ID, "svc:tokenman-runner/f1", time.Now()); ok {
		t.Fatal("the store escalated a turn twice")
	}
}

// Light wanted, no light runner: the turn runs full and says so; a queued
// light turn falls to full when the switch goes off or no light runner answers.
func TestTaskRunnerLightFallsBackToFull(t *testing.T) {
	h, tok := runnerRig(t)
	runnerSet(t, h, TaskRunnerKey, "on", TaskRunnerPrefix+pAlice, "on", TaskRunnerEngineKey, "light")
	it := runnerEngineNew(t, h, pAlice, "f1", "summarize the news", "codex", "")
	if it["engine"] != "full" || !strings.Contains(it["note"].(string), "no light-engine runner") {
		t.Fatalf("no light runner: %v", it)
	}
	_ = runnerEngineClaim(t, h, tok, "f1", "", nil, nil)

	_ = runnerEngineClaim(t, h, tok, "l1", "", nil, []string{"light"}) // light-only, takes nothing full
	id := runnerEngineNew(t, h, pAlice, "f2", "summarize the news", "codex", "")["id"].(string)
	if tk := runnerTaskRow(t, h, id); tk.EngineOf() != "light" {
		t.Fatalf("with a light runner up: %s", tk.EngineOf())
	}
	// the person's own key turns it off: the queued light turn falls to full at once
	runnerSet(t, h, TaskRunnerEnginePrefix+pAlice, "full")
	h.srv.TaskRunnerSweep(time.Now())
	if tk := runnerTaskRow(t, h, id); tk.EngineOf() != "full" {
		t.Fatalf("switched off, still %s", tk.EngineOf())
	}
	runnerSet(t, h, TaskRunnerEnginePrefix+pAlice, "")
	id = runnerEngineNew(t, h, pAlice, "f3", "summarize the news again", "codex", "")["id"].(string)
	if tk := runnerTaskRow(t, h, id); tk.EngineOf() != "light" {
		t.Fatalf("back on: %s", tk.EngineOf())
	}
	// the light runner goes silent: within cn_wait the turn waits; after it, full
	later := time.Now().Add(10 * time.Minute)
	h.srv.TaskRunnerSweep(later)
	tk := runnerTaskRow(t, h, id)
	if tk.EngineOf() != "full" {
		t.Fatalf("no light runner for 10 minutes, still %s", tk.EngineOf())
	}
	var said bool
	for _, e := range runnerEventsOf(t, h, id) {
		said = said || strings.Contains(e.Text, "no light-engine runner answered")
	}
	if !said {
		t.Fatal("the fallback was not said")
	}
}

// The settings: the switch and a person's key take full · light only.
func TestTaskRunnerEngineSettings(t *testing.T) {
	h, _ := runnerRig(t)
	if _, f := hubSettings[TaskRunnerEngineKey].check(h.srv, "turbo"); f == "" {
		t.Fatal("the switch took turbo")
	}
	if v, f := hubSettings[TaskRunnerEngineKey].check(h.srv, " Light "); f != "" || v != "light" {
		t.Fatalf("light: %q %q", v, f)
	}
	if _, ok := taskRunnerEnginePersonKey(TaskRunnerEnginePrefix + pAlice); !ok {
		t.Fatal("a person's engine key is not one")
	}
	if _, ok := taskRunnerPersonKey(TaskRunnerEnginePrefix + pAlice); ok {
		t.Fatal("a person's engine key reads as a person on the runner")
	}
	if got := h.srv.runnerEngineFor(pAlice); got != "full" {
		t.Fatalf("default %s", got)
	}
	runnerSet(t, h, TaskRunnerEngineKey, "light", TaskRunnerEnginePrefix+pBob, "full")
	if h.srv.runnerEngineFor(pAlice) != "light" || h.srv.runnerEngineFor(pBob) != "full" {
		t.Fatal("the person's key does not win over the switch")
	}
}

// Schedules: classified at create/update (a named engine kept), runs on the
// engine, an unnamed agent is Codex while light is on, and the backfill gives
// an older schedule its engine without touching its revision.
func TestTaskRunnerScheduleEngine(t *testing.T) {
	h, tok := runnerRig(t)
	runnerSet(t, h, TaskRunnerKey, "on", TaskRunnerPrefix+pAlice, "on")
	create := func(key, prompt string, extra map[string]any) store.Schedule {
		t.Helper()
		m := map[string]any{"action": "create", "idempotency_key": runnerKey(key), "name": "n", "prompt": prompt,
			"at": runnerScheduleAt(time.Now().Truncate(time.Minute), 5*time.Minute)}
		for k, v := range extra {
			m[k] = v
		}
		body, _ := json.Marshal(m)
		w := httptest.NewRecorder()
		h.srv.scheduleRequest(w, httptest.NewRequest(http.MethodPost, SchedulesPath, bytes.NewReader(body)), pAlice, nil)
		if w.Code != 200 {
			t.Fatalf("create: %d %s", w.Code, w.Body.String())
		}
		var out struct {
			Schedule store.Schedule `json:"schedule"`
		}
		_ = json.Unmarshal(w.Body.Bytes(), &out)
		row, err := h.srv.Store.Schedule(pAlice, out.Schedule.Spec.ID)
		if err != nil {
			t.Fatal(err)
		}
		return row
	}
	// an older schedule with no engine: the backfill, only once light is on
	old := create("s4", "write a morning brief", nil)
	raw, _ := json.Marshal(old.Spec)
	var spec map[string]any
	_ = json.Unmarshal(raw, &spec)
	delete(spec, "engine")
	raw, _ = json.Marshal(spec)
	if _, err := h.srv.Store.DB().Exec(`UPDATE fleet_schedules SET spec=? WHERE id=?`, string(raw), old.Spec.ID); err != nil {
		t.Fatal(err)
	}
	now := time.Now().Truncate(time.Minute)
	bound, _ := h.srv.Store.SchedulesOn(taskRunnerEndpoint)
	h.srv.runnerSchedulesEngineBackfill(bound, now)
	if r, _ := h.srv.Store.Schedule(pAlice, old.Spec.ID); r.Spec.Engine != "" {
		t.Fatalf("backfilled while off: %+v", r.Spec)
	}
	runnerSet(t, h, TaskRunnerEngineKey, "light")
	_ = runnerEngineClaim(t, h, tok, "l1", "", nil, bothEngines)
	h.srv.taskRunnerSchedules(now)
	r, _ := h.srv.Store.Schedule(pAlice, old.Spec.ID)
	if r.Spec.Engine != "light" || r.Spec.Revision != old.Spec.Revision {
		t.Fatalf("backfill %+v (was revision %d)", r.Spec, old.Spec.Revision)
	}
	// its run: light, and Codex (no agent named)
	runs := runnerScheduleRuns(t, h, old.Spec.ID)
	if len(runs) != 1 {
		t.Fatalf("runs %+v", runs)
	}
	task, err := h.srv.Store.RunnerTaskByIdem(pAlice, taskRunnerScheduleIdem+runs[0].ID)
	if err != nil {
		t.Fatal(err)
	}
	if task.EngineOf() != "light" || task.Agent != "codex" {
		t.Fatalf("scheduled run task %+v", task)
	}
	// classified at create (after the run above: three at once is the owner's limit)
	if r := create("s1", "summarize the news", nil); r.Spec.Engine != "light" || r.Spec.EngineSet {
		t.Fatalf("classified %+v", r.Spec)
	}
	if r := create("s2", "run my python script", nil); r.Spec.Engine != "full" {
		t.Fatalf("classified %+v", r.Spec)
	}
	if r := create("s3", "run my python script", map[string]any{"engine": "light"}); r.Spec.Engine != "light" || !r.Spec.EngineSet {
		t.Fatalf("named %+v", r.Spec)
	}
	body, _ := json.Marshal(map[string]any{"action": "create", "idempotency_key": runnerKey("bad"), "name": "n", "prompt": "p",
		"at": "09:00", "engine": "turbo"})
	w := httptest.NewRecorder()
	h.srv.scheduleRequest(w, httptest.NewRequest(http.MethodPost, SchedulesPath, bytes.NewReader(body)), pAlice, nil)
	if w.Code != 400 {
		t.Fatalf("engine turbo: %d", w.Code)
	}

}
