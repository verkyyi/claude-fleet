package api

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"regexp"
	"strings"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// The copy step's models (docs/dev/MATERIALS.md «文案模型»): an ordered chain
// of subscription models, each tried in turn — the first that can run for the
// person answers, one that cannot (or fails) hands over to the next, and the
// page says which one wrote. Subscriptions only: no entry is ever a
// pay-per-use road.
//
//	fleet.materials.text_models  engine:model,… (default below)
//	fleet.materials.text_effort  the reasoning effort every entry is asked at
//
// codex entries go to the Codex (ChatGPT) subscription through the cluster
// credential proxy, metered to the person. claude entries name a Claude
// subscription model: a Claude subscription takes Claude Code's own traffic
// only (a bare Messages call is 429) and the hub runs no Claude Code, so a
// claude entry is skipped with its reason — never sent as a bare call.
const (
	MaterialsTextModelsKey = "fleet.materials.text_models"
	MaterialsTextEffortKey = "fleet.materials.text_effort"

	// Fable 5.2 first, then Astra 6.3, then the Codex model the desk had
	// (2026-12-21: the 发起人 asked for the best model at high effort, on
	// subscriptions only)
	materialsTextModelsDef = "claude:claude-fable-5-2,codex:gpt-6.3-astra,codex:gpt-6-sol"
	materialsTextEffortDef = "high"
	materialsTextChainMax  = 5
)

// materialsClaudeWhy is why a claude entry does not run on the hub.
const materialsClaudeWhy = "Claude 订阅只接 Claude Code 自己的调用，物料台（hub）上没有这条路"

var (
	materialsModelRE  = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9._-]{0,79}$`)
	materialsEfforts  = []string{"low", "medium", "high", "xhigh", "max"}
	materialsTextName = map[string]string{
		"claude-fable-5-2": "Fable 5.2", "claude-opus-5-5": "Opus 5.5", "claude-sonnet-5-5": "Sonnet 5.5",
		"gpt-6.3-astra": "Astra 6.3", "gpt-6.2-astra": "Astra 6.2", "gpt-6-astra": "Astra 6",
		"gpt-6.2-sol": "GPT-6.2 Sol", "gpt-6.1-sol": "GPT-6.1 Sol", "gpt-6-sol": "GPT-6 Sol", "gpt-6-luna": "GPT-6 Luna",
	}
	materialsEffortWords = map[string]string{"low": "低推理", "medium": "中推理", "high": "高推理", "xhigh": "更高推理", "max": "最高推理"}
)

// materialTextModel is one entry of the chain.
type materialTextModel struct {
	Engine string `json:"engine"` // claude · codex
	Model  string `json:"model"`
	Label  string `json:"label"`
	Ready  bool   `json:"ready"`
	Why    string `json:"why,omitempty"` // not ready: why
}

func materialsTextLabel(model string) string {
	if l, ok := materialsTextName[model]; ok {
		return l
	}
	return model
}

// parseMaterialsTextModels reads engine:model,… — every entry an engine the
// desk knows and a model id, no repeats, 1–5 entries.
func parseMaterialsTextModels(v string) ([]materialTextModel, error) {
	var out []materialTextModel
	seen := map[string]bool{}
	for _, part := range strings.Split(v, ",") {
		part = strings.TrimSpace(part)
		if part == "" {
			continue
		}
		engine, model, ok := strings.Cut(part, ":")
		engine, model = strings.TrimSpace(engine), strings.TrimSpace(model)
		if !ok || (engine != credgate.Claude && engine != credgate.Codex) || !materialsModelRE.MatchString(model) {
			return nil, fmt.Errorf("%q is not engine:model (engine claude or codex)", part)
		}
		if seen[engine+":"+model] {
			return nil, fmt.Errorf("%s:%s is named twice", engine, model)
		}
		seen[engine+":"+model] = true
		out = append(out, materialTextModel{Engine: engine, Model: model, Label: materialsTextLabel(model)})
	}
	if len(out) == 0 || len(out) > materialsTextChainMax {
		return nil, fmt.Errorf("name 1–%d models", materialsTextChainMax)
	}
	return out, nil
}

func init() {
	hubSettings[MaterialsTextModelsKey] = hubSetting{def: materialsTextModelsDef,
		help: "物料台: the copy / design / revise models, tried in order — engine:model,… (claude · codex; subscriptions only). The first that can run answers, the next takes over when one cannot or fails, and the page says which wrote. A claude entry is skipped: a Claude subscription takes Claude Code's own traffic only",
		check: func(_ *Server, v string) (string, string) {
			chain, err := parseMaterialsTextModels(v)
			if err != nil {
				return "", MaterialsTextModelsKey + ": " + err.Error()
			}
			parts := make([]string, len(chain))
			for i, e := range chain {
				parts[i] = e.Engine + ":" + e.Model
			}
			return strings.Join(parts, ","), ""
		}}
	hubSettings[MaterialsTextEffortKey] = hubSetting{def: materialsTextEffortDef,
		help: "物料台: the reasoning effort the copy / design / revise models are asked at — low · medium · high (default) · xhigh · max; a model that does not take it fails over to the next",
		check: func(_ *Server, v string) (string, string) {
			v = strings.ToLower(strings.TrimSpace(v))
			for _, e := range materialsEfforts {
				if v == e {
					return v, ""
				}
			}
			return "", MaterialsTextEffortKey + " is " + strings.Join(materialsEfforts, ", ")
		}}
}

// materialsTextChain is the chain as it stands for the hub: each entry with
// whether it can run. The setting was checked on its way in; a row that no
// longer parses reads as the default.
func (s *Server) materialsTextChain() []materialTextModel {
	chain, err := parseMaterialsTextModels(s.setting(MaterialsTextModelsKey))
	if err != nil {
		chain, _ = parseMaterialsTextModels(materialsTextModelsDef)
	}
	codexReady := s.setting(MaterialsCredproxyURLKey) != "" || s.MaterialsText != nil
	for i := range chain {
		switch chain[i].Engine {
		case credgate.Codex:
			chain[i].Ready = codexReady
			if !codexReady {
				chain[i].Why = "文案通道没有配置（" + MaterialsCredproxyURLKey + "）"
			}
		default:
			chain[i].Why = materialsClaudeWhy
		}
	}
	return chain
}

// materialsTextReady: some entry of the chain can run.
func (s *Server) materialsTextReady() bool {
	for _, e := range s.materialsTextChain() {
		if e.Ready {
			return true
		}
	}
	return false
}

// materialsTextFirst is the entry a new piece expects to be written by, and
// when that is not the chain's first, the page's one line saying why.
func (s *Server) materialsTextFirst() (materialTextModel, string) {
	chain := s.materialsTextChain()
	for i, e := range chain {
		if !e.Ready {
			continue
		}
		if i == 0 {
			return e, ""
		}
		return e, fmt.Sprintf("首选的 %s 现在用不了（%s），文案和排版改用 %s", chain[0].Label, chain[0].Why, e.Label)
	}
	return chain[0], ""
}

// materialsTextExpect is the model a new row is filed under until one answers.
func (s *Server) materialsTextExpect() string {
	first, _ := s.materialsTextFirst()
	return first.Model
}

// materialTextWait is what the page tells a person to expect: per way a piece
// is made, and one line beside the model. The times are the ones measured
// with Astra 6.3 (MATERIALS.md «文案模型»); below high effort the old ones.
type materialTextWait struct {
	NewCode string `json:"new_code"` // a new 纯代码 piece
	New     string `json:"new"`      // a new piece made another way
	Revise  string `json:"revise"`   // one round of the conversation
	Note    string `json:"note,omitempty"`
}

func materialsTextWaitOf(effort string) materialTextWait {
	switch effort {
	case "high", "xhigh", "max":
		return materialTextWait{NewCode: "约 3–5 分钟", New: "约 2 分钟", Revise: "约 1.5–2 分钟",
			Note: "高推理写得慢：纯代码一件约 3–5 分钟，其他出法约 2 分钟，改一句约 1.5–2 分钟；体检不过要再修一轮时再多 2 分钟左右"}
	}
	return materialTextWait{NewCode: "约一到两分钟", New: "约半分钟到两分钟", Revise: "约半分钟"}
}

// materialsTextWho is how a piece names its writer: the model and the effort.
func materialsTextWho(model, effort string) string {
	if model == "" {
		return ""
	}
	if w := materialsEffortWords[effort]; w != "" {
		return materialsTextLabel(model) + " · " + w
	}
	return materialsTextLabel(model)
}

// materialsTextCall is one model call for the copy, the design or a revise,
// as the person: down the chain until one answers. Each codex entry is a pass
// minted for them (the shared task runner's machine, so the same subscription
// policy holds), sent to the cluster credential proxy, revoked after; the
// proxy meters it to them (pool_usage, worker materials/<id>). m.TextModel
// becomes the model that answered.
func (s *Server) materialsTextCall(ctx context.Context, m *store.Material, system, user string) (string, int64, int64, error) {
	effort := s.setting(MaterialsTextEffortKey)
	var tried []string
	var tin, tout int64
	for _, e := range s.materialsTextChain() {
		if !e.Ready {
			continue
		}
		if ctx.Err() != nil {
			break
		}
		t0 := time.Now()
		text, in, out, err := s.materialsTextOne(ctx, m, e, effort, system, user)
		tin, tout = tin+in, tout+out
		log.Printf("materials: %s: text %s/%s: %.0fs %d in / %d out err=%v", m.ID, e.Model, effort, time.Since(t0).Seconds(), in, out, err)
		if err == nil {
			m.TextModel = e.Model
			return text, tin, tout, nil
		}
		tried = append(tried, e.Label+"："+err.Error())
	}
	if len(tried) == 0 {
		_, why := s.materialsTextFirst()
		if why == "" {
			why = "文案模型都用不了：" + s.materialsTextChain()[0].Why
		}
		return "", tin, tout, errors.New(why)
	}
	return "", tin, tout, errors.New(strings.Join(tried, "；"))
}

func (s *Server) materialsTextOne(ctx context.Context, m *store.Material, e materialTextModel, effort, system, user string) (string, int64, int64, error) {
	if s.MaterialsText != nil {
		return s.MaterialsText(ctx, m.Principal, e.Engine, e.Model, effort, system, user)
	}
	proxy := strings.TrimRight(s.setting(MaterialsCredproxyURLKey), "/")
	tok, end, err := s.materialsPass(m.Principal, m.ID, e.Engine, "copy")
	if err != nil {
		return "", 0, 0, err
	}
	defer end()
	ctx, cancel := context.WithTimeout(ctx, materialsTextWait)
	defer cancel()
	return materialsCodexCall(ctx, proxy, tok, e.Model, effort, system, user)
}

// materialsCodexCall asks the Responses API through the proxy's Codex road,
// which streams: the text deltas, and the usage on response.completed.
func materialsCodexCall(ctx context.Context, proxy, pass, model, effort, system, user string) (string, int64, int64, error) {
	req := map[string]any{"model": model, "instructions": system, "stream": true, "store": false,
		"input": []map[string]any{{"type": "message", "role": "user",
			"content": []map[string]string{{"type": "input_text", "text": user}}}}}
	if effort != "" {
		req["reasoning"] = map[string]string{"effort": effort}
	}
	body, _ := json.Marshal(req)
	rq, err := http.NewRequestWithContext(ctx, http.MethodPost, proxy+"/v1/proxy/codex/responses", strings.NewReader(string(body)))
	if err != nil {
		return "", 0, 0, err
	}
	rq.Header.Set("Content-Type", "application/json")
	rq.Header.Set("Accept", "text/event-stream")
	rq.Header.Set("Authorization", "Bearer "+pass)
	resp, err := http.DefaultClient.Do(rq)
	if err != nil {
		return "", 0, 0, fmt.Errorf("文案通道不通：%s", materialNetWhy(err))
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		b, _ := io.ReadAll(io.LimitReader(resp.Body, 64<<10))
		var e struct {
			Error json.RawMessage `json:"error"`
		}
		_ = json.Unmarshal(b, &e)
		return "", 0, 0, fmt.Errorf("文案通道 %d：%s", resp.StatusCode, materialUpstreamWhy(e.Error))
	}
	var text strings.Builder
	var in, out int64
	sc := bufio.NewScanner(resp.Body)
	sc.Buffer(make([]byte, 64<<10), 4<<20)
	for sc.Scan() {
		line := sc.Text()
		if !strings.HasPrefix(line, "data:") {
			continue
		}
		var ev struct {
			Type     string `json:"type"`
			Delta    string `json:"delta"`
			Response struct {
				Usage struct {
					In  int64 `json:"input_tokens"`
					Out int64 `json:"output_tokens"`
				} `json:"usage"`
				Error json.RawMessage `json:"error"`
			} `json:"response"`
		}
		if json.Unmarshal([]byte(strings.TrimSpace(strings.TrimPrefix(line, "data:"))), &ev) != nil {
			continue
		}
		switch ev.Type {
		case "response.output_text.delta":
			text.WriteString(ev.Delta)
		case "response.completed":
			in, out = ev.Response.Usage.In, ev.Response.Usage.Out
		case "response.failed", "error":
			if len(ev.Response.Error) == 0 || string(ev.Response.Error) == "null" {
				return "", in, out, errors.New("文案通道：模型没有完成这一稿")
			}
			return "", in, out, errors.New("文案通道：模型没有完成这一稿（" + materialUpstreamWhy(ev.Response.Error) + "）")
		}
	}
	if err := sc.Err(); err != nil {
		return "", in, out, fmt.Errorf("文案通道中断：%s", materialNetWhy(err))
	}
	if strings.TrimSpace(text.String()) == "" {
		return "", in, out, errors.New("文案通道：模型没有回字")
	}
	return text.String(), in, out, nil
}
