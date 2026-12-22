package api

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// The chain setting: engine:model,… — known engines, model ids, no repeats,
// 1–5 entries; the default is Fable 5.2, Astra 6.3, GPT-6 Sol at high effort.
func TestMaterialsTextModelsSetting(t *testing.T) {
	spec := hubSettings[MaterialsTextModelsKey]
	if spec.def != "claude:claude-fable-5-2,codex:gpt-6.3-astra,codex:gpt-6-sol" || hubSettings[MaterialsTextEffortKey].def != "high" {
		t.Fatalf("defaults = %q / %q", spec.def, hubSettings[MaterialsTextEffortKey].def)
	}
	for _, c := range []struct{ in, want, why string }{
		{" codex:gpt-6.3-astra , claude:claude-fable-5-2 ", "codex:gpt-6.3-astra,claude:claude-fable-5-2", ""},
		{"codex:gpt-6-sol", "codex:gpt-6-sol", ""},
		{"", "", "name 1–5"},
		{"openrouter:anthropic/claude-fable-5.2", "", "not engine:model"},
		{"gpt-6-sol", "", "not engine:model"},
		{"codex:gpt 6", "", "not engine:model"},
		{"codex:gpt-6-sol,codex:gpt-6-sol", "", "named twice"},
		{"codex:a,codex:b,codex:c,codex:d,codex:e,codex:f", "", "name 1–5"},
	} {
		got, why := spec.check(nil, c.in)
		if got != c.want || (c.why == "") != (why == "") || !strings.Contains(why, c.why) {
			t.Errorf("check(%q) = %q, %q; want %q, %q", c.in, got, why, c.want, c.why)
		}
	}
	effort := hubSettings[MaterialsTextEffortKey]
	for in, want := range map[string]string{"HIGH": "high", "max": "max", "xhigh": "xhigh", "ultra": "", "": ""} {
		if got, _ := effort.check(nil, in); got != want {
			t.Errorf("effort check(%q) = %q, want %q", in, got, want)
		}
	}
	// the old keys are retired: refused, pointing at the new ones
	h := materialsHarness(t)
	for _, k := range []string{"fleet.materials.text_engine", "fleet.materials.codex_model", "fleet.materials.claude_model"} {
		if st, why := h.srv.putHubSetting("admin", k, "codex", time.Now()); st != http.StatusBadRequest || !strings.Contains(why, MaterialsTextModelsKey) {
			t.Errorf("put %s = %d %q", k, st, why)
		}
	}
}

type materialsTextCall struct{ engine, model, effort string }

// materialsTextChainStub answers the copy step per model: a model in fail
// errors, any other answers from the list.
func materialsTextChainStub(h *harness, fail map[string]bool, answers ...string) (*[]materialsTextCall, *sync.Mutex) {
	var mu sync.Mutex
	var calls []materialsTextCall
	n := 0
	h.srv.MaterialsText = func(_ context.Context, _, engine, model, effort, _, _ string) (string, int64, int64, error) {
		mu.Lock()
		defer mu.Unlock()
		calls = append(calls, materialsTextCall{engine, model, effort})
		if fail[model] {
			return "", 0, 0, errors.New("文案通道 400：model_not_found")
		}
		i := n
		if n++; i >= len(answers) {
			i = len(answers) - 1
		}
		return answers[i], 100, 50, nil
	}
	return &calls, &mu
}

// The default chain on a hub with no Claude Code road: Fable 5.2 is skipped
// with its reason (never sent as a bare call), Astra 6.3 writes at high
// effort, and the page says so.
func TestMaterialsTextChainDefault(t *testing.T) {
	h := materialsHarness(t)
	materialsOpen(t, h)
	newMaterialsVendors(t, h)
	calls, mu := materialsTextChainStub(h, nil, materialsGoodCopy)
	alice := personCookie(pAlice, "alice")

	r := chatDo(t, h, "GET", "/v1/materials/config", alice, nil, "")
	var cfg struct {
		Text struct {
			Engine, Model, Label, Note, Effort string
			Ready                              bool
			Chain                              []materialTextModel
			Wait                               materialTextWait
		} `json:"text"`
	}
	if err := json.NewDecoder(r.Body).Decode(&cfg); err != nil {
		t.Fatal(err)
	}
	tx := cfg.Text
	if !tx.Ready || tx.Engine != "codex" || tx.Model != "gpt-6.3-astra" || tx.Label != "Astra 6.3 · 高推理" || tx.Effort != "high" ||
		!strings.Contains(tx.Note, "Fable 5.2") || !strings.Contains(tx.Note, "Astra 6.3") || !strings.Contains(tx.Note, "Claude Code") {
		t.Fatalf("config text = %+v", tx)
	}
	if tx.Wait.NewCode != "约 3–5 分钟" || tx.Wait.Revise == "" || !strings.Contains(tx.Wait.Note, "高推理") {
		t.Fatalf("config wait = %+v", tx.Wait)
	}
	if len(tx.Chain) != 3 || tx.Chain[0].Ready || tx.Chain[0].Why == "" || !tx.Chain[1].Ready || !tx.Chain[2].Ready {
		t.Fatalf("chain = %+v", tx.Chain)
	}

	st, it, raw := materialsStart(t, h, alice, `{"pack":"moments","product":"sample-a","topic":"新年活动","driver":"gpt-image"}`)
	if st != http.StatusAccepted || it.TextModel != "gpt-6.3-astra" {
		t.Fatalf("generate = %d %s", st, raw)
	}
	done := materialsWait(t, h, alice, it.ID)
	if done.State != store.MaterialDone || done.TextModel != "gpt-6.3-astra" || done.TextLabel != "Astra 6.3" {
		t.Fatalf("finished = %+v", done)
	}
	mu.Lock()
	defer mu.Unlock()
	if len(*calls) != 1 || (*calls)[0] != (materialsTextCall{"codex", "gpt-6.3-astra", "high"}) {
		t.Fatalf("model calls = %+v", *calls)
	}
}

// A model that fails hands over to the next, the piece names the one that
// wrote; the effort setting reaches every call; all failing says each one.
func TestMaterialsTextChainFallback(t *testing.T) {
	h := materialsHarness(t)
	materialsOpen(t, h)
	newMaterialsVendors(t, h)
	if err := h.srv.Store.SetFleetSetting(MaterialsTextEffortKey, "xhigh", time.Now()); err != nil {
		t.Fatal(err)
	}
	calls, mu := materialsTextChainStub(h, map[string]bool{"gpt-6.3-astra": true}, materialsGoodCopy)
	alice := personCookie(pAlice, "alice")

	_, it, raw := materialsStart(t, h, alice, `{"pack":"moments","product":"sample-a","topic":"新年活动","driver":"gpt-image"}`)
	done := materialsWait(t, h, alice, it.ID)
	if done.State != store.MaterialDone || done.TextModel != "gpt-6-sol" {
		t.Fatalf("finished = %+v (%s)", done, raw)
	}
	mu.Lock()
	got := append([]materialsTextCall(nil), *calls...)
	mu.Unlock()
	want := []materialsTextCall{{"codex", "gpt-6.3-astra", "xhigh"}, {"codex", "gpt-6-sol", "xhigh"}}
	if len(got) != 2 || got[0] != want[0] || got[1] != want[1] {
		t.Fatalf("model calls = %+v", got)
	}

	// every subscription model fails: the piece fails naming each, never
	// another road
	materialsTextChainStub(h, map[string]bool{"gpt-6.3-astra": true, "gpt-6-sol": true}, materialsGoodCopy)
	_, it, _ = materialsStart(t, h, alice, `{"pack":"moments","product":"sample-a","topic":"新年活动 2","driver":"gpt-image"}`)
	failed := materialsWait(t, h, alice, it.ID)
	if failed.State != store.MaterialFailed || !strings.Contains(failed.Error, "Astra 6.3：") || !strings.Contains(failed.Error, "GPT-6 Sol：") {
		t.Fatalf("all failing = %+v", failed)
	}

	// a chain of Claude only: nothing can run — refused before a row
	if err := h.srv.Store.SetFleetSetting(MaterialsTextModelsKey, "claude:claude-fable-5-2", time.Now()); err != nil {
		t.Fatal(err)
	}
	if st, _, raw := materialsStart(t, h, alice, `{"pack":"moments","product":"sample-a","topic":"新年活动 3","driver":"gpt-image"}`); st != http.StatusServiceUnavailable || !strings.Contains(raw, "text_off") {
		t.Fatalf("claude-only chain = %d %s", st, raw)
	}
}

// The Codex call asks for the model at the effort, and reads the stream.
func TestMaterialsCodexCallEffort(t *testing.T) {
	var body map[string]any
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		raw, _ := io.ReadAll(r.Body)
		_ = json.Unmarshal(raw, &body)
		if r.URL.Path != "/v1/proxy/codex/responses" || r.Header.Get("Authorization") != "Bearer pass" {
			http.Error(w, "no", 404)
			return
		}
		w.Header().Set("Content-Type", "text/event-stream")
		_, _ = io.WriteString(w, "data: {\"type\":\"response.output_text.delta\",\"delta\":\"好\"}\n\n"+
			"data: {\"type\":\"response.completed\",\"response\":{\"usage\":{\"input_tokens\":7,\"output_tokens\":9}}}\n\n")
	}))
	defer srv.Close()
	text, in, out, err := materialsCodexCall(context.Background(), srv.URL, "pass", "gpt-6.3-astra", "high", "sys", "user")
	if err != nil || text != "好" || in != 7 || out != 9 {
		t.Fatalf("call = %q %d %d %v", text, in, out, err)
	}
	if body["model"] != "gpt-6.3-astra" || body["reasoning"].(map[string]any)["effort"] != "high" || body["instructions"] != "sys" {
		t.Fatalf("request = %v", body)
	}
}

// One call's cap covers Astra 6.3 at high effort writing a 纯代码 page —
// 150–250 s measured on 2026-12-22, when a 3-minute cap sent 4 pieces in 5 to
// the next model — and a copy, a design and a fix round at the cap still end
// inside the job's deadline. Below high effort the page keeps the old words.
func TestMaterialsTextWait(t *testing.T) {
	if materialsTextWait < 2*250*time.Second {
		t.Fatalf("one text call is capped at %v: Astra · high took 250 s for a 纯代码 page", materialsTextWait)
	}
	if 3*materialsTextWait > materialsStale-time.Minute {
		t.Fatalf("copy + design + fix round at %v each overrun the job's %v", materialsTextWait, materialsStale-time.Minute)
	}
	if w := materialsTextWaitOf("medium"); w.Note != "" || w.New != "约半分钟到两分钟" {
		t.Fatalf("medium wait = %+v", w)
	}
}
