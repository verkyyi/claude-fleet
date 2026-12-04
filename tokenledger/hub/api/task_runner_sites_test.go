package api

import (
	"errors"
	"net/http"
	"strings"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// runnerSiteNew opens one session for who with agent and site ("" = none
// given); it answers the item.
func runnerSiteNew(t *testing.T, h *harness, who, key, agent, site string) (map[string]any, error) {
	t.Helper()
	item := map[string]any{"text": "do it", "agent": agent}
	if site != "" {
		item["site"] = site
	}
	out, err := h.srv.CallSessionTool(agentReq(who, "worker:start"), "session_new", map[string]any{
		"idempotency_key": runnerKey(key), "items": []any{item}})
	if err != nil {
		return nil, err
	}
	return out.(map[string]any)["sessions"].([]map[string]any)[0], nil
}

// runnerSiteClaim claims as runner on site (and agents, nil = not said).
func runnerSiteClaim(t *testing.T, h *harness, tok, runner, site string, agents []string) []any {
	t.Helper()
	body := map[string]any{"runner": runner, "max": 8}
	if site != "" {
		body["site"] = site
	}
	if agents != nil {
		body["agents"] = agents
	}
	st, out := svcDo(t, h, http.MethodPost, TaskRunnerPath+"claim", tok, body)
	if st != http.StatusOK {
		t.Fatalf("claim: %d %v", st, out)
	}
	tasks, _ := out["tasks"].([]any)
	return tasks
}

func runnerPoolOf(t *testing.T, h *harness, id string) string {
	t.Helper()
	tk, err := h.srv.Store.RunnerTask(store.ParseRunnerTaskRef(id))
	if err != nil {
		t.Fatal(err)
	}
	return tk.Pool()
}

// The hard rule: a Claude task never reaches a runner in ACK — whatever the
// runner says about itself, whatever site the task asked for.
func TestTaskRunnerClaudeNeverReachesACK(t *testing.T) {
	h, tok := runnerRig(t)
	ackTok := svcSetup(t, h, "tokenman-runner-ack", "tasks:run")
	runnerSet(t, h, TaskRunnerKey, "on", TaskRunnerPrefix+pAlice, "on", TaskRunnerSitesKey, "aws,ack",
		TaskRunnerAckRunnersKey, "svc:tokenman-runner-ack")

	// an ack runner is up, so auto would send Codex there — and Claude stays in aws
	if got := runnerSiteClaim(t, h, ackTok, "a1", "ack", []string{"codex"}); len(got) != 0 {
		t.Fatalf("an empty queue handed %v", got)
	}
	cl, err := runnerSiteNew(t, h, pAlice, "c1", "claude", "auto")
	if err != nil || cl["state"] != "opened" || cl["site"] != "global" {
		t.Fatalf("claude auto: %v %v", cl, err)
	}
	if p := runnerPoolOf(t, h, cl["id"].(string)); p != store.RunnerSiteAWS {
		t.Fatalf("a claude task was placed on %s", p)
	}
	// site cn for Claude is refused at the argument
	if _, err := runnerSiteNew(t, h, pAlice, "c2", "claude", "cn"); err == nil || !strings.Contains(err.Error(), "Codex only") {
		t.Fatalf("claude site cn: %v", err)
	}
	// an ack runner that says it runs claude, says ack, or lies aws with an ack token: no Claude
	for _, c := range []struct {
		runner, site string
		agents       []string
	}{{"a2", "ack", []string{"claude", "codex"}}, {"a3", "ack", nil}, {"a4", "aws", []string{"claude"}}, {"a5", "", nil}} {
		if got := runnerSiteClaim(t, h, ackTok, c.runner, c.site, c.agents); len(got) != 0 {
			t.Fatalf("ack runner %+v was handed %v", c, got)
		}
	}
	// the general runner's own token saying ack gets nothing of Claude either
	if got := runnerSiteClaim(t, h, tok, "a6", "ack", []string{"claude"}); len(got) != 0 {
		t.Fatalf("a runner saying ack was handed %v", got)
	}
	// the store refuses the placement outright
	if _, _, err := h.srv.Store.CreateRunnerTask(store.RunnerTask{Principal: pAlice, Agent: "claude", IdemKey: runnerKey("raw"),
		Prompt: "x", Placed: store.RunnerSiteACK}, time.Now()); !errors.Is(err, store.ErrRunnerClaudeInACK) {
		t.Fatalf("store placed claude on ack: %v", err)
	}
	if ok, err := h.srv.Store.PlaceRunnerTask(store.ParseRunnerTaskRef(cl["id"].(string)), store.RunnerSiteAWS, store.RunnerSiteACK,
		time.Now()); ok || err != nil {
		t.Fatalf("store moved a claude row to ack: %v %v", ok, err)
	}
	// and the aws runner takes it
	got := runnerSiteClaim(t, h, tok, "w1", "aws", nil)
	if len(got) != 1 || got[0].(map[string]any)["agent"] != "claude" {
		t.Fatalf("the aws runner got %v", got)
	}
}

// A cn task waits for a live ack runner; with none it runs in aws after
// fleet.task_runner.cn_wait_seconds and its events say so.
func TestTaskRunnerCNFallsBackToAWS(t *testing.T) {
	h, tok := runnerRig(t)
	runnerSet(t, h, TaskRunnerKey, "on", TaskRunnerPrefix+pAlice, "on", TaskRunnerSitesKey, "aws,ack", TaskRunnerCNWaitKey, "60")
	it, err := runnerSiteNew(t, h, pAlice, "cn1", "codex", "cn")
	if err != nil || it["state"] != "opened" || it["site"] != "cn" {
		t.Fatalf("codex cn: %v %v", it, err)
	}
	id := it["id"].(string)
	if got := runnerSiteClaim(t, h, tok, "w1", "aws", nil); len(got) != 0 {
		t.Fatalf("the aws runner took a cn turn at once: %v", got)
	}
	now := time.Now()
	h.srv.TaskRunnerSweep(now.Add(30 * time.Second))
	if p := runnerPoolOf(t, h, id); p != store.RunnerSiteACK {
		t.Fatalf("moved before the wait: %s", p)
	}
	h.srv.TaskRunnerSweep(now.Add(61 * time.Second))
	if p := runnerPoolOf(t, h, id); p != store.RunnerSiteAWS {
		t.Fatalf("not moved after the wait: %s", p)
	}
	evs, _, _ := h.srv.Store.RunnerEvents(store.ParseRunnerTaskRef(id), 20)
	said := false
	for _, e := range evs {
		said = said || (e.Kind == "note" && strings.Contains(e.Text, "global cluster"))
	}
	if !said {
		t.Fatalf("the fallback is not in the task's events: %+v", evs)
	}
	got := runnerSiteClaim(t, h, tok, "w1", "aws", nil)
	if len(got) != 1 || got[0].(map[string]any)["id"] != id {
		t.Fatalf("the aws runner got %v", got)
	}

	// the ack pool switched off: a cn task goes to aws at once, saying so
	runnerSet(t, h, TaskRunnerSitesKey, "aws")
	it2, err := runnerSiteNew(t, h, pAlice, "cn2", "codex", "cn")
	if err != nil || it2["site"] != "global" || !strings.Contains(it2["note"].(string), "global cluster") {
		t.Fatalf("cn with the pool off: %v %v", it2, err)
	}
}

// auto sends Codex to ack only while an ack runner is live; the ack runner
// then gets it with a Codex pass. site is checked.
func TestTaskRunnerSiteAutoAndValidation(t *testing.T) {
	h, tok := runnerRig(t)
	ackTok := svcSetup(t, h, "tokenman-runner-ack", "tasks:run")
	runnerSet(t, h, TaskRunnerKey, "on", TaskRunnerPrefix+pAlice, "on")
	for _, bad := range []any{"mars", 3, "CN-north"} {
		item := map[string]any{"text": "x", "agent": "codex", "site": bad}
		if _, err := h.srv.CallSessionTool(agentReq(pAlice, "worker:start"), "session_new", map[string]any{
			"idempotency_key": runnerKey("bad"), "items": []any{item}}); err == nil || !strings.Contains(err.Error(), "site") {
			t.Fatalf("site %v: %v", bad, err)
		}
	}
	// the default switch (aws): an ack runner's claim is empty and auto stays aws
	runnerSiteNew(t, h, pAlice, "pre", "codex", "")
	if got := runnerSiteClaim(t, h, ackTok, "a1", "ack", []string{"codex"}); len(got) != 0 {
		t.Fatalf("an ack runner worked with the pool off: %v", got)
	}
	runnerSiteClaim(t, h, tok, "w0", "aws", nil) // clear it

	runnerSet(t, h, TaskRunnerSitesKey, "aws,ack")
	// no live ack runner within ack_live_minutes: auto = aws (the claim above is fresh, so age it)
	if err := h.srv.Store.RunnerSeen("svc:tokenman-runner-ack/a1", "ack", []string{"codex"}, nil, time.Now().Add(-time.Hour)); err != nil {
		t.Fatal(err)
	}
	a1, _ := runnerSiteNew(t, h, pAlice, "au1", "codex", "auto")
	if a1["site"] != "global" {
		t.Fatalf("auto with no live ack runner: %v", a1)
	}
	runnerSiteClaim(t, h, tok, "w0", "aws", nil)
	// an ack runner claims (nothing there): now auto Codex goes to it
	runnerSiteClaim(t, h, ackTok, "a1", "ack", []string{"codex"})
	a2, _ := runnerSiteNew(t, h, pAlice, "au2", "codex", "auto")
	g, _ := runnerSiteNew(t, h, pAlice, "gl", "codex", "global")
	if a2["site"] != "cn" || g["site"] != "global" {
		t.Fatalf("auto %v global %v", a2, g)
	}
	got := runnerSiteClaim(t, h, ackTok, "a1", "ack", []string{"codex"})
	if len(got) != 1 || got[0].(map[string]any)["id"] != a2["id"] || got[0].(map[string]any)["pass"] == "" {
		t.Fatalf("the ack runner got %v", got)
	}
	if got := runnerSiteClaim(t, h, tok, "w1", "aws", nil); len(got) != 1 || got[0].(map[string]any)["id"] != g["id"] {
		t.Fatalf("the aws runner got %v", got)
	}
	// a bad claim body
	if st, _ := svcDo(t, h, http.MethodPost, TaskRunnerPath+"claim", ackTok, map[string]any{"runner": "a1", "site": "moon"}); st != http.StatusBadRequest {
		t.Fatalf("site moon: %d", st)
	}
	if st, _ := svcDo(t, h, http.MethodPost, TaskRunnerPath+"claim", ackTok, map[string]any{"runner": "a1", "agents": []string{"gemini"}}); st != http.StatusBadRequest {
		t.Fatalf("agents gemini: %d", st)
	}
}

// The ack runners run light only (their nodes cannot start a shell sandbox):
// a full Codex turn goes to aws at once (auto and cn alike, saying so), a light
// one still goes to ack, and an ack light turn that escalates moves to aws at once.
func TestTaskRunnerACKLightOnly(t *testing.T) {
	h, tok := runnerRig(t)
	ackTok := svcSetup(t, h, "tokenman-runner-ack", "tasks:run")
	runnerSet(t, h, TaskRunnerKey, "on", TaskRunnerPrefix+pAlice, "on", TaskRunnerEngineKey, "light",
		TaskRunnerSitesKey, "aws,ack", TaskRunnerAckRunnersKey, "svc:tokenman-runner-ack")
	lightOnly := []string{"light"}
	_ = runnerEngineClaim(t, h, ackTok, "a1", "ack", []string{"codex"}, lightOnly)
	_ = runnerEngineClaim(t, h, tok, "w1", "aws", nil, bothEngines)

	// light codex, auto ⇒ ack
	l := runnerEngineNew(t, h, pAlice, "lo1", "Summarize today's AI news", "codex", "")
	if l["engine"] != "light" || l["site"] != "cn" {
		t.Fatalf("light codex auto: %v", l)
	}
	// full codex, auto ⇒ aws at once
	f := runnerEngineNew(t, h, pAlice, "lo2", "write a python script that prints uname", "codex", "")
	if f["engine"] != "full" || f["site"] != "global" {
		t.Fatalf("full codex auto with light-only ack: %v", f)
	}
	// full codex, cn ⇒ aws, the note says why
	out, err := h.srv.CallSessionTool(agentReq(pAlice, "worker:start"), "session_new", map[string]any{
		"idempotency_key": runnerKey("lo3"), "items": []any{map[string]any{"text": "run this shell command", "agent": "codex", "site": "cn", "engine": "full"}}})
	if err != nil {
		t.Fatal(err)
	}
	c := out.(map[string]any)["sessions"].([]map[string]any)[0]
	if c["site"] != "global" || !strings.Contains(c["note"].(string), "light") {
		t.Fatalf("full codex cn with light-only ack: %v", c)
	}
	// the ack runner takes only the light one
	got := runnerEngineClaim(t, h, ackTok, "a1", "ack", []string{"codex"}, lightOnly)
	if len(got) != 1 || got[0]["id"] != l["id"] {
		t.Fatalf("the light-only ack runner got %v", got)
	}
	// it escalates: the full turn moves to aws at once, saying so
	id := l["id"].(string)
	if st, res := svcDo(t, h, http.MethodPost, TaskRunnerPath+id+"/result", ackTok, map[string]any{"runner": "a1", "ok": false,
		"escalate": "needs a shell"}); st != http.StatusOK || res["state"] != store.RunnerQueued {
		t.Fatalf("escalate: %d %v", st, res)
	}
	if p := runnerPoolOf(t, h, id); p != store.RunnerSiteAWS {
		t.Fatalf("the escalated ack turn stayed in %s", p)
	}
	said := false
	for _, e := range runnerEventsOf(t, h, id) {
		said = said || (e.Kind == "note" && strings.Contains(e.Text, "global cluster"))
	}
	if !said {
		t.Fatal("the move is not in the task's events")
	}
	if got := runnerEngineClaim(t, h, ackTok, "a1", "ack", []string{"codex"}, lightOnly); len(got) != 0 {
		t.Fatalf("the ack runner got %v", got)
	}
	got = runnerEngineClaim(t, h, tok, "w1", "aws", nil, bothEngines)
	ids := map[any]string{}
	for _, g := range got {
		ids[g["id"]] = g["engine"].(string)
	}
	if ids[id] != "full" || ids[f["id"]] != "full" || ids[c["id"]] != "full" {
		t.Fatalf("the aws runner got %v", got)
	}

	// a full turn already queued in ack (placed before the ack runner went light only) moves at the sweep, at once
	if err := h.srv.Store.RunnerSeen("svc:tokenman-runner-ack/a1", "ack", []string{"codex"}, nil, time.Now()); err != nil {
		t.Fatal(err)
	}
	q := runnerEngineNew(t, h, pAlice, "lo4", "write a python script", "codex", "")
	if q["site"] != "cn" {
		t.Fatalf("with a full ack runner live a full turn may go to ack: %v", q)
	}
	_ = runnerEngineClaim(t, h, ackTok, "a1", "ack", []string{"codex"}, lightOnly) // a1 says light only now
	if err := h.srv.Store.RunnerSeen("svc:tokenman-runner-ack/a1", "ack", []string{"codex"}, lightOnly, time.Now()); err != nil {
		t.Fatal(err)
	}
	h.srv.TaskRunnerSweep(time.Now())
	if p := runnerPoolOf(t, h, q["id"].(string)); p != store.RunnerSiteAWS {
		t.Fatalf("the sweep left a full turn with light-only ack runners: %s", p)
	}
}
