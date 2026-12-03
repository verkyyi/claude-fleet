package api

import (
	"context"
	"errors"
	"strings"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credvault"
)

// worker_start: a Claude model rides params.model (agent claude implied, the
// provider stays claude — never the DeepSeek road); codex or an unknown name is
// refused at parse; the hub's allowlist is held before anything is placed.
func TestWorkerStartClaudeModel(t *testing.T) {
	w, _, err := parseWrite("worker_start", map[string]any{"idempotency_key": "cm1", "issue": float64(3), "repo": writeRepo, "model": "Sonnet"})
	if err != nil || w.params["model"] != "sonnet" || w.params["agent"] != credvault.Claude || w.provider() != credvault.Claude {
		t.Fatalf("parseWrite sonnet = %v %v; want model sonnet, agent claude, provider claude", w.params, err)
	}
	for _, args := range []map[string]any{
		{"idempotency_key": "cm2", "issue": float64(3), "repo": writeRepo, "model": "opus", "agent": "codex"},
		{"idempotency_key": "cm3", "issue": float64(3), "repo": writeRepo, "model": "gpt-5"},
	} {
		if _, _, err := parseWrite("worker_start", args); err == nil || errorObject(err)["code"] != "INVALID_ARGUMENT" {
			t.Fatalf("parseWrite(%v) = %v; want INVALID_ARGUMENT", args, err)
		}
	}
	h := newFleetHarness(t)
	if err := h.srv.Store.SetFleetSetting(MCPModelsKey, "claude=opus;codex=", time.Now()); err != nil {
		t.Fatal(err)
	}
	_, err = h.srv.SubmitWrite(context.Background(), fleetPrincipal{Actor: pAlice, Person: pAlice}, "worker_start",
		map[string]any{"idempotency_key": "cm4", "issue": float64(3), "repo": writeRepo, "model": "haiku"})
	if err == nil || errorObject(err)["code"] != "INVALID_ARGUMENT" || !strings.Contains(err.Error(), "opus") {
		t.Fatalf("haiku off the allowlist = %v; want INVALID_ARGUMENT naming opus", err)
	}
}

// fleet.mcp_models: agent=list;… — parsed, stored canonical, a DeepSeek
// profile or an unknown model refused even when someone lists it.
func TestMCPModelsSettingParse(t *testing.T) {
	m, why := parseMCPModels(mcpModelsDefault)
	if why != "" || strings.Join(m["claude"], ",") != "opus,sonnet,haiku" || len(m["codex"]) != 0 {
		t.Fatalf("default = %v %q; want claude opus,sonnet,haiku and codex none", m, why)
	}
	check := hubSettings[MCPModelsKey].check
	if v, why := check(nil, " codex= ; Claude = Sonnet , opus,sonnet "); why != "" || v != "claude=sonnet,opus;codex=" {
		t.Fatalf("check = %q %q; want the canonical form", v, why)
	}
	for _, bad := range []string{"claude=deepseek", "claude=opus,deepseek-pro", "claude=gpt-5", "gemini=pro", "claude", "claude=opus;claude=haiku", "codex=opus"} {
		if _, why := check(nil, bad); why == "" {
			t.Errorf("%q was accepted", bad)
		}
	}
}

// checkMCPModel: absent = the default; a listed model passes; one not listed
// is an INVALID_ARGUMENT naming the allowed ones; DeepSeek and codex refused.
func TestMCPModelCheck(t *testing.T) {
	h := newFleetHarness(t)
	if m, f := h.srv.checkMCPModel("", ""); f != nil || m != "" {
		t.Fatalf("no model = %q %v; want the default", m, f)
	}
	if m, f := h.srv.checkMCPModel("", "Sonnet"); f != nil || m != "sonnet" {
		t.Fatalf("sonnet = %q %v; want sonnet (no agent = claude)", m, f)
	}
	for _, c := range []struct{ agent, model, want string }{
		{"claude", "deepseek", "DeepSeek"},
		{"claude", "deepseek-pro", "DeepSeek"},
		{"claude", "gpt-5", "opus, sonnet, haiku"},
		{"codex", "opus", "not choosable for agent codex"},
	} {
		_, f := h.srv.checkMCPModel(c.agent, c.model)
		if f == nil || f.Code != "INVALID_ARGUMENT" || !strings.Contains(f.Message, c.want) {
			t.Errorf("%s/%s = %v; want INVALID_ARGUMENT naming %q", c.agent, c.model, f, c.want)
		}
	}
	// the operator narrows it: haiku leaves the list
	if err := h.srv.Store.SetFleetSetting(MCPModelsKey, "claude=opus,sonnet;codex=", time.Now()); err != nil {
		t.Fatal(err)
	}
	if _, f := h.srv.checkMCPModel("claude", "haiku"); f == nil || !strings.Contains(f.Message, "opus, sonnet") {
		t.Fatalf("haiku off the list = %v; want refused naming opus, sonnet", f)
	}
	// a DeepSeek profile stored by hand (past the check) still never passes
	if err := h.srv.Store.SetFleetSetting(MCPModelsKey, "claude=deepseek", time.Now()); err != nil {
		t.Fatal(err)
	}
	if _, f := h.srv.checkMCPModel("claude", "deepseek"); f == nil {
		t.Fatal("a DeepSeek profile passed through a hand-stored allowlist")
	}
}

// session_new: a model rides the item into the home's /api/open; the home's
// echo becomes the item's model, its absence (an older chat service) a notice —
// never a failed open; a refused model fails the whole call before anything opens.
func TestSessionNewModel(t *testing.T) {
	if b := sessionOpenBody("claude", "hi", ""); len(b) != 2 || b["model"] != nil {
		t.Fatalf("no model = %v; want the body as it always was", b)
	}
	if b := sessionOpenBody("claude", "hi", "sonnet"); b["model"] != "sonnet" {
		t.Fatalf("body = %v; want model sonnet forwarded", b)
	}
	res := map[string]any{}
	sessionModelResult(res, map[string]any{"fid": "x", "model": "sonnet"}, "sonnet")
	if res["model"] != "sonnet" || res["notice"] != nil {
		t.Fatalf("applied = %v; want model sonnet, no notice", res)
	}
	res = map[string]any{"notice": "queued"}
	sessionModelResult(res, map[string]any{"fid": "x"}, "sonnet")
	if res["model"] != nil || res["notice"] != "queued; "+mcpModelNotApplied {
		t.Fatalf("old home = %v; want the not-applied notice beside the home's", res)
	}
	res = map[string]any{}
	sessionModelResult(res, map[string]any{"fid": "x"}, "")
	if len(res) != 0 {
		t.Fatalf("no model asked = %v; want nothing added", res)
	}

	h, _, _ := sessionsFixture(t)
	for i, bad := range []map[string]any{
		{"text": "x", "model": "deepseek"},
		{"text": "x", "model": "gpt-5"},
		{"text": "x", "agent": "codex", "model": "opus"},
		{"text": "x", "model": 7},
	} {
		args := map[string]any{"idempotency_key": "m-bad-" + string(rune('a'+i)), "items": []any{bad}}
		_, err := h.srv.CallSessionTool(agentReq(pAlice, "worker:start"), "session_new", args)
		var f *FleetFault
		if !errors.As(err, &f) || f.Code != "INVALID_ARGUMENT" {
			t.Errorf("%v = %v; want INVALID_ARGUMENT", bad, err)
		}
	}
	args := map[string]any{"idempotency_key": "m-ok", "items": []any{map[string]any{"text": "x", "model": "haiku"}}}
	out, err := h.srv.CallSessionTool(agentReq(pAlice, "worker:start"), "session_new", args)
	if err != nil {
		t.Fatalf("a listed model refused the call: %v", err)
	}
	// no live home here: the item fails on the chat road, not on its model
	r := out.(map[string]any)["sessions"].([]map[string]any)[0]
	if e, _ := r["error"].(map[string]string); e["code"] == "model" || e["code"] == "INVALID_ARGUMENT" {
		t.Fatalf("item = %v; want it past the model check (relayed home, not the DeepSeek road)", r)
	}
}

// Schedules: model stored in the spec and echoed, cleared with "", held to the
// allowlist (DeepSeek, an unlisted model and codex refused).
func TestScheduleModelRoundTrip(t *testing.T) {
	h := newFleetHarness(t)
	create := map[string]any{"name": "早报", "prompt": "Write a brief.", "cron": "0 8 * * *", "model": "sonnet", "idempotency_key": "cm1"}
	got, err := h.srv.CallSessionTool(agentReq(pAlice, "worker:start"), "schedule_create", create)
	if err != nil {
		t.Fatal(err)
	}
	id := got.(map[string]any)["schedule"].(map[string]any)["spec"].(map[string]any)["id"].(string)
	row, err := h.srv.Store.Schedule(pAlice, id)
	if err != nil {
		t.Fatal(err)
	}
	if row.Spec.Model != "sonnet" || row.Spec.Agent != "claude" {
		t.Fatalf("spec = %+v; want model sonnet, agent claude said", row.Spec)
	}
	one, err := h.srv.CallSessionTool(agentReq(pAlice), "schedule_get", map[string]any{"id": id})
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(mustJSON(one)), `"model":"sonnet"`) {
		t.Fatalf("schedule_get = %s; want the spec's model", string(mustJSON(one)))
	}
	upd := map[string]any{"id": id, "revision": float64(row.Spec.Revision), "action": "update", "model": "", "idempotency_key": "um1"}
	if _, err := h.srv.CallSessionTool(agentReq(pAlice, "worker:start"), "schedule_update", upd); err != nil {
		t.Fatal(err)
	}
	if after, _ := h.srv.Store.Schedule(pAlice, id); after.Spec.Model != "" {
		t.Fatalf("model \"\" left %q; want the machine's default again", after.Spec.Model)
	}
	for i, bad := range []map[string]any{{"model": "deepseek"}, {"model": "gpt-5"}, {"agent": "codex", "model": "opus"}} {
		c := map[string]any{"name": "x", "prompt": "y", "cron": "0 9 * * *", "idempotency_key": "cb" + string(rune('a'+i))}
		for k, v := range bad {
			c[k] = v
		}
		if _, err := h.srv.CallSessionTool(agentReq(pAlice, "worker:start"), "schedule_create", c); err == nil {
			t.Errorf("%v was stored", bad)
		}
	}
	// an existing schedule switched to codex while keeping a model: refused
	c := map[string]any{"name": "x", "prompt": "y", "cron": "0 10 * * *", "model": "opus", "idempotency_key": "cm2"}
	got, err = h.srv.CallSessionTool(agentReq(pAlice, "worker:start"), "schedule_create", c)
	if err != nil {
		t.Fatal(err)
	}
	id = got.(map[string]any)["schedule"].(map[string]any)["spec"].(map[string]any)["id"].(string)
	row, _ = h.srv.Store.Schedule(pAlice, id)
	upd = map[string]any{"id": id, "revision": float64(row.Spec.Revision), "action": "update", "agent": "codex", "idempotency_key": "um2"}
	if _, err := h.srv.CallSessionTool(agentReq(pAlice, "worker:start"), "schedule_update", upd); err == nil {
		t.Fatal("agent codex with a model kept was stored")
	}
}
