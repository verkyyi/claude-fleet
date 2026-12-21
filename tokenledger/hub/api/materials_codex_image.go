package api

import (
	"bufio"
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strings"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// 物料台's subscription driver, codex-image: the image comes out of the
// platform's Codex (ChatGPT) subscriptions, not a vendor key. The hub mints
// the person a pass, as for the copy step, and asks the cluster credential
// proxy's Codex road (/v1/proxy/codex/responses) for one turn whose only tool
// is the hosted image_generation tool — what Codex CLI's own image_generation
// feature sends. The proxy meters the turn to the person (pool_usage, worker
// materials/<id>); the ledger files its cost as 0.
//
// Measured against a real subscription on 2026-12-21 (docs/dev/MATERIALS.md
// «订阅出图»): the upstream rewrites the tool to its own image model
// (gpt-image-2-codex) with size and quality "auto", so the tool's size and
// quality are not obeyed — the picture's shape is set by the words: the
// canvas's orientation and ratio go into the prompt (2:3 → 1024×1536,
// 9:16 → 941×1672). About 20–25 s an image.

const (
	MaterialsCodexImageModelKey = "fleet.materials.codex_image_model"
	MaterialsDefaultDriverKey   = "fleet.materials.default_driver"

	materialsCodexImageEventMax = 32 << 20 // one SSE line carries the whole image, base64
)

func init() {
	hubSettings[MaterialsCodexImageModelKey] = hubSetting{def: "gpt-6-luna",
		help: "物料台: the Codex model that hosts the codex-image driver's turn (it only calls the image_generation tool; the picture is the subscription's own image model) — one the ChatGPT accounts' Codex catalog lists",
		check: func(_ *Server, v string) (string, string) {
			if v = strings.TrimSpace(v); v == "" {
				return "", MaterialsCodexImageModelKey + " names a Codex model"
			}
			return v, ""
		}}
	hubSettings[MaterialsDefaultDriverKey] = hubSetting{def: "codex-image",
		help: "物料台: the image driver the page starts on — gpt-image · gemini-image · seedream · codex-image; one that cannot run here falls back to the first that can, and the page says so",
		check: func(_ *Server, v string) (string, string) {
			v = strings.TrimSpace(v)
			if _, err := materialDriverOf(v); err != nil {
				return "", MaterialsDefaultDriverKey + ": " + err.Error()
			}
			return v, ""
		}}
}

// materialsDefaultDriver is the driver the page starts on: the setting's
// when it can run, else the first that can — with a sentence saying so.
func (s *Server) materialsDefaultDriver(p string) (name, note string) {
	want, err := materialDriverOf(s.setting(MaterialsDefaultDriverKey))
	why := ""
	if err == nil {
		ok, w := want.readyWhy(s, p)
		if ok {
			return want.Name, ""
		}
		why = w
	}
	for _, d := range materialDrivers {
		if d.ready(s, p) {
			if err != nil {
				return d.Name, ""
			}
			return d.Name, fmt.Sprintf("默认的%s现在用不了（%s），已改用%s", want.Label, why, d.Label)
		}
	}
	if err != nil {
		return "", ""
	}
	return "", fmt.Sprintf("默认的%s现在用不了（%s），也没有别的出图模型可用", want.Label, why)
}

// codexImageReady: the proxy is configured and the gateway would hand this
// person a Codex account now (credgate Preflight: not revoked, the task
// runner's machine lets them, some Codex source is theirs). It writes nothing.
func codexImageReady(s *Server, principal string) (bool, string) {
	if strings.TrimSpace(s.setting(MaterialsCredproxyURLKey)) == "" {
		return false, "凭据代理没有配置（" + MaterialsCredproxyURLKey + "）"
	}
	var verdict, reason string
	if s.MaterialsSubCheck != nil {
		verdict, reason = s.MaterialsSubCheck(principal)
	} else {
		verdict, reason, _ = s.cred().Preflight(credgate.Claims{Sub: principal, Machine: credgate.TaskRunnerMachine}, credgate.Codex)
	}
	if verdict != "ok" {
		return false, "没有可用的 Codex 订阅：" + reason // whole: every account's refusal, never cut
	}
	return true, ""
}

// materialsPass mints the person a pass for one provider, its worker the
// piece's (materials/<id>); end revokes it.
func (s *Server) materialsPass(principal, id, provider, step string) (string, func(), error) {
	worker := store.MaterialsWorkerPrefix + id
	pc, tok, err := s.cred().MintPass(credgate.Claims{Sub: principal, WorkerID: worker, WorkerKey: worker, Machine: credgate.TaskRunnerMachine},
		credgate.MintRequest{Providers: []string{provider}, TTL: materialsPassTTL, Kind: credgate.PassKindH2}, time.Now())
	if err != nil {
		return "", nil, fmt.Errorf("没有拿到你的模型通行证：%v", err)
	}
	return tok, func() { s.runnerPassEnd(pc.ID, "the materials "+step+" step ended", time.Now()) }, nil
}

// codexImageToolSize is the nearest size the image tool lists. The upstream
// answers "auto" anyway; the words carry the real shape (codexImagePrompt).
func codexImageToolSize(w, h int) string {
	switch {
	case w*10 > h*11:
		return "1536x1024"
	case h*10 > w*11:
		return "1024x1536"
	}
	return "1024x1024"
}

// codexImageRatio is w:h in small whole numbers, else to two decimals.
func codexImageRatio(w, h int) string {
	a, b := w, h
	for b != 0 {
		a, b = b, a%b
	}
	if a > 0 && w/a <= 32 && h/a <= 32 {
		return fmt.Sprintf("%d:%d", w/a, h/a)
	}
	return fmt.Sprintf("%.2f:1", float64(w)/float64(h))
}

// codexImagePrompt is the driver's words: the textless prompt, then the
// canvas — the only way the upstream is told the picture's shape.
func codexImagePrompt(prompt string, w, h int) string {
	shape := "square"
	switch {
	case w > h:
		shape = "landscape (wider than tall)"
	case h > w:
		shape = "portrait (taller than wide)"
	}
	return fmt.Sprintf("%s\n\nCanvas: %d×%d pixels — %s, aspect ratio %s. Compose the image for exactly this shape.", prompt, w, h, shape, codexImageRatio(w, h))
}

// runCodexImage asks the subscription for the image, as the person.
func runCodexImage(ctx context.Context, s *Server, d materialDriver, req materialImageReq) (materialImage, error) {
	proxy := strings.TrimRight(s.setting(MaterialsCredproxyURLKey), "/")
	if req.Principal == "" || req.ID == "" {
		return materialImage{}, errors.New("no person to meter the image to")
	}
	tok, end, err := s.materialsPass(req.Principal, req.ID, credgate.Codex, "image")
	if err != nil {
		return materialImage{}, err
	}
	defer end()
	host := d.model(s)
	body, _ := json.Marshal(map[string]any{
		"model":        host,
		"instructions": "You make exactly one image with the image_generation tool, using the user's description as its prompt. Call the tool once. Do not answer in text.",
		"stream":       true, "store": false,
		"input": []map[string]any{{"type": "message", "role": "user",
			"content": []map[string]string{{"type": "input_text", "text": codexImagePrompt(req.Prompt, req.Width, req.Height)}}}},
		"tools":       []map[string]any{{"type": "image_generation", "size": codexImageToolSize(req.Width, req.Height), "output_format": "jpeg"}},
		"tool_choice": map[string]string{"type": "image_generation"},
	})
	ctx, cancel := context.WithTimeout(ctx, materialUpstreamWait)
	defer cancel()
	rq, err := http.NewRequestWithContext(ctx, http.MethodPost, proxy+"/v1/proxy/codex/responses", bytes.NewReader(body))
	if err != nil {
		return materialImage{}, err
	}
	rq.Header.Set("Content-Type", "application/json")
	rq.Header.Set("Accept", "text/event-stream")
	rq.Header.Set("Authorization", "Bearer "+tok)
	resp, err := s.materialsClient().Do(rq)
	if err != nil {
		return materialImage{}, fmt.Errorf("订阅通道不通：%s", materialNetWhy(err))
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		b, _ := io.ReadAll(io.LimitReader(resp.Body, 64<<10))
		var e struct {
			Error json.RawMessage `json:"error"`
		}
		_ = json.Unmarshal(b, &e)
		return materialImage{}, fmt.Errorf("订阅通道 %d：%s", resp.StatusCode, materialUpstreamWhy(e.Error))
	}
	return readCodexImageStream(resp.Body, host)
}

// readCodexImageStream reads the turn's events: the image_generation_call's
// result (base64), the image model the upstream names on response.completed,
// and a failure in the provider's own words.
func readCodexImageStream(r io.Reader, host string) (materialImage, error) {
	var b64, model, said string
	var text strings.Builder
	sc := bufio.NewScanner(r)
	sc.Buffer(make([]byte, 64<<10), materialsCodexImageEventMax)
	for sc.Scan() {
		line := sc.Bytes()
		if !bytes.HasPrefix(line, []byte("data:")) {
			continue
		}
		var ev struct {
			Type    string `json:"type"`
			Delta   string `json:"delta"`
			Message string `json:"message"`
			Item    struct {
				Type   string `json:"type"`
				Status string `json:"status"`
				Result string `json:"result"`
			} `json:"item"`
			Response struct {
				Tools []struct {
					Type  string `json:"type"`
					Model string `json:"model"`
				} `json:"tools"`
				Error json.RawMessage `json:"error"`
			} `json:"response"`
			Error json.RawMessage `json:"error"`
		}
		if json.Unmarshal(bytes.TrimSpace(line[5:]), &ev) != nil {
			continue
		}
		switch ev.Type {
		case "response.output_text.delta":
			if text.Len() < 400 {
				text.WriteString(ev.Delta)
			}
		case "response.output_item.done":
			if ev.Item.Type == "image_generation_call" {
				if ev.Item.Result == "" {
					said = "图片调用没有结果（" + clip(ev.Item.Status, 40) + "）"
				} else {
					b64 = ev.Item.Result
				}
			}
		case "response.completed":
			for _, t := range ev.Response.Tools {
				if t.Type == "image_generation" && t.Model != "" {
					model = t.Model
				}
			}
		case "response.failed", "response.incomplete":
			if len(ev.Response.Error) > 0 && string(ev.Response.Error) != "null" {
				said = materialUpstreamWhy(ev.Response.Error)
			} else if said == "" {
				said = "模型没有完成这一轮"
			}
		case "error":
			if ev.Message != "" {
				said = clip(ev.Message, 200)
			} else {
				said = materialUpstreamWhy(ev.Error)
			}
		}
	}
	if err := sc.Err(); err != nil {
		if errors.Is(err, bufio.ErrTooLong) {
			return materialImage{}, fmt.Errorf("订阅通道回的图超过 %d MB", materialsCodexImageEventMax>>20)
		}
		return materialImage{}, fmt.Errorf("订阅通道中断：%s", materialNetWhy(err))
	}
	if b64 == "" {
		switch {
		case said != "":
			return materialImage{}, errors.New("订阅出图失败：" + said)
		case strings.TrimSpace(text.String()) != "":
			return materialImage{}, errors.New("模型没有出图，只回了字：" + clip(strings.TrimSpace(text.String()), 200))
		}
		return materialImage{}, errors.New("订阅通道没有回图")
	}
	data, err := base64.StdEncoding.DecodeString(b64)
	if err != nil {
		return materialImage{}, errors.New("订阅通道回的图不是 base64")
	}
	if len(data) == 0 || len(data) > materialImageBytesMax {
		return materialImage{}, fmt.Errorf("订阅通道回的图是空的或超过 %d MB", materialImageBytesMax>>20)
	}
	mime := http.DetectContentType(data)
	if !strings.HasPrefix(mime, "image/") {
		return materialImage{}, fmt.Errorf("订阅通道回的是 %s，不是图片", mime)
	}
	if model == "" {
		model = "image_generation"
	}
	return materialImage{Data: data, Mime: mime, Model: model}, nil
}
