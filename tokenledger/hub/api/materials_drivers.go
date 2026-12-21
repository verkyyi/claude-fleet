package api

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"net/http"
	"os"
	"strconv"
	"strings"
	"time"
)

// 物料台's media drivers: one model, one driver, one interface — a prompt, a
// size and (later) reference images in, an image out. The hub runs every one
// itself; nothing goes through a person's own computer.
//
// The first three, checked against the vendors' own lists on 2026-12-21
// (OpenRouter GET /api/v1/images/models; 火山方舟 Seedream-5.5 教程, Model ID
// table): openai/gpt-image-2.6-flare (gpt-image-2 at first; the same size
// rules) and google/gemini-3.1-flash-image through
// OpenRouter's Images API (POST /api/v1/images), doubao-seedream-5-0-pro-260628
// (5.5 at first — a model must be opened in 方舟's console before it answers)
// through 方舟 POST /api/v3/images/generations. Each model is a hub setting,
// so a newer one is a setting, not a release.
//
// A driver name nobody knows is refused (errMaterialDriverUnknown), never
// read as another one. Keys are read from the hub's environment / mounted
// Secret at call time (CCQUOTA_MATERIALS_OPENROUTER_KEY[_FILE],
// CCQUOTA_MATERIALS_ARK_KEY[_FILE]) — never from a setting, a file the repo
// holds, a log line or an answer.

const (
	MaterialsOpenRouterKeyEnv = "CCQUOTA_MATERIALS_OPENROUTER_KEY"
	MaterialsArkKeyEnv        = "CCQUOTA_MATERIALS_ARK_KEY"

	materialImageBytesMax = 20 << 20
	materialUpstreamWait  = 4 * time.Minute
)

var (
	errMaterialDriverUnknown = errors.New("unknown image driver")
	errMaterialNoKey         = errors.New("this driver's upstream key is not set on the hub")
)

// materialImageReq is what a driver is asked: the finished size it is for,
// and whose piece it is (a subscription driver mints that person a pass).
type materialImageReq struct {
	Prompt        string
	Width, Height int
	Refs          []string // data: URLs; phase 2 (reference images), unused today
	Principal, ID string
}

// materialImage is a driver's answer.
type materialImage struct {
	Data    []byte
	Mime    string
	Model   string
	CostUSD float64
}

// materialDriver is one image model.
type materialDriver struct {
	Name   string // the word the page and the ledger use
	Label  string
	KeyEnv string // the vendor key it needs; empty for a subscription driver
	// Sub: the image comes out of the platform's subscription pool through the
	// credential proxy, metered to the person as pool usage; its cost is 0.
	Sub     bool
	model   func(s *Server) string
	run     func(ctx context.Context, s *Server, d materialDriver, req materialImageReq) (materialImage, error)
	readyFn func(s *Server, principal string) (bool, string) // nil: KeyEnv is set
}

// materialDrivers is the table, in the page's order.
var materialDrivers = []materialDriver{
	{Name: "gpt-image", Label: "GPT Image（OpenRouter）", KeyEnv: MaterialsOpenRouterKeyEnv,
		model: func(s *Server) string { return s.setting(MaterialsGPTModelKey) }, run: runOpenRouterImage},
	{Name: "gemini-image", Label: "Gemini Flash Image（OpenRouter）", KeyEnv: MaterialsOpenRouterKeyEnv,
		model: func(s *Server) string { return s.setting(MaterialsGeminiModelKey) }, run: runOpenRouterImage},
	{Name: "seedream", Label: "Seedream（火山方舟）", KeyEnv: MaterialsArkKeyEnv,
		model: func(s *Server) string { return s.setting(MaterialsSeedreamModelKey) }, run: runArkImage},
	{Name: "codex-image", Label: "GPT Image（Codex 订阅）", Sub: true,
		model: func(s *Server) string { return s.setting(MaterialsCodexImageModelKey) }, run: runCodexImage, readyFn: codexImageReady},
}

// materialDriverOf is the driver called name; an unknown name is an error.
func materialDriverOf(name string) (materialDriver, error) {
	for _, d := range materialDrivers {
		if d.Name == name {
			return d, nil
		}
	}
	names := make([]string, 0, len(materialDrivers))
	for _, d := range materialDrivers {
		names = append(names, d.Name)
	}
	return materialDriver{}, fmt.Errorf("%w %q (known: %s)", errMaterialDriverUnknown, name, strings.Join(names, ", "))
}

// materialsSecret reads name[_FILE] from the hub's environment.
func (s *Server) materialsSecret(name string) string {
	getenv := os.Getenv
	if s.MaterialsEnv != nil {
		getenv = s.MaterialsEnv
	}
	if p := strings.TrimSpace(getenv(name + "_FILE")); p != "" {
		if b, err := os.ReadFile(p); err == nil {
			return strings.TrimSpace(string(b))
		}
		return ""
	}
	return strings.TrimSpace(getenv(name))
}

// ready says whether the driver can run on this hub for principal.
func (d materialDriver) ready(s *Server, principal string) bool {
	ok, _ := d.readyWhy(s, principal)
	return ok
}

// readyWhy is ready and, when not, why — in words the page shows.
func (d materialDriver) readyWhy(s *Server, principal string) (bool, string) {
	if d.readyFn != nil {
		return d.readyFn(s, principal)
	}
	if s.materialsSecret(d.KeyEnv) == "" {
		return false, "上游 key 没有配置"
	}
	return true, ""
}

func (s *Server) materialsClient() *http.Client {
	if s.MaterialsHTTP != nil {
		return s.MaterialsHTTP
	}
	return &http.Client{Timeout: materialUpstreamWait}
}

// generate runs the driver and re-encodes its image (materialNormalize).
func (d materialDriver) generate(ctx context.Context, s *Server, req materialImageReq) (materialImage, error) {
	if ok, why := d.readyWhy(s, req.Principal); !ok {
		if d.Sub {
			return materialImage{}, errors.New(why)
		}
		return materialImage{}, errMaterialNoKey
	}
	img, err := d.run(ctx, s, d, req)
	if err != nil {
		return img, err
	}
	// every driver's answer is kept the same way: one JPEG sized for the canvas
	return materialNormalize(img, req.Width, req.Height)
}

// up16 rounds n up to a multiple of 16.
func up16(n float64) int { return int(math.Ceil(n/16)) * 16 }

// gptImageSize is GPT Image's explicit size for a w×h piece: the long edge
// 1536, both edges multiples of 16, long:short at most 3:1 (OpenRouter's
// rules for gpt-image-2, -2.5-* and -2.6-* alike).
func gptImageSize(w, h int) string {
	r := float64(w) / float64(h)
	r = math.Max(1.0/3, math.Min(3, r))
	if r >= 1 {
		return strconv.Itoa(1536) + "x" + strconv.Itoa(up16(1536/r))
	}
	return strconv.Itoa(up16(1536*r)) + "x" + strconv.Itoa(1536)
}

// geminiAspects are the ratios Gemini Flash Image takes (OpenRouter's list).
var geminiAspects = []string{"1:1", "2:3", "3:2", "3:4", "4:3", "4:5", "5:4", "9:16", "16:9", "21:9", "1:4", "4:1"}

// nearestAspect is the listed ratio closest to w:h.
func nearestAspect(w, h int, list []string) string {
	r := float64(w) / float64(h)
	best, err := list[0], math.Inf(1)
	for _, a := range list {
		var x, y float64
		if _, e := fmt.Sscanf(a, "%g:%g", &x, &y); e != nil || y == 0 {
			continue
		}
		if d := math.Abs(math.Log(x / y / r)); d < err {
			best, err = a, d
		}
	}
	return best
}

// seedreamSize is 方舟 Seedream's explicit size for a w×h piece: about 2K
// (2048²) pixels in the piece's shape, kept inside the model's documented
// range (1280×720 … 2880×2880 pixels in total).
func seedreamSize(w, h int) string {
	r := float64(w) / float64(h)
	area := 2048.0 * 2048.0
	ww := math.Sqrt(area * r)
	hh := ww / r
	W, H := up16(ww), up16(hh)
	for W*H > 2880*2880 {
		W, H = up16(float64(W)*0.95), up16(float64(H)*0.95)
	}
	for W*H < 1280*720 {
		W, H = up16(float64(W)*1.05), up16(float64(H)*1.05)
	}
	return strconv.Itoa(W) + "x" + strconv.Itoa(H)
}

// runOpenRouterImage asks OpenRouter's Images API.
func runOpenRouterImage(ctx context.Context, s *Server, d materialDriver, req materialImageReq) (materialImage, error) {
	model := d.model(s)
	body := map[string]any{"model": model, "prompt": req.Prompt, "n": 1}
	if d.Name == "gpt-image" {
		body["size"] = gptImageSize(req.Width, req.Height)
		body["quality"] = s.setting(MaterialsGPTQualityKey)
		body["output_format"] = "jpeg"
	} else {
		body["aspect_ratio"] = nearestAspect(req.Width, req.Height, geminiAspects)
		body["resolution"] = "2K"
	}
	if len(req.Refs) > 0 {
		refs := make([]map[string]any, 0, len(req.Refs))
		for _, u := range req.Refs {
			refs = append(refs, map[string]any{"type": "image_url", "image_url": map[string]string{"url": u}})
		}
		body["input_references"] = refs
	}
	hdr := map[string]string{"Authorization": "Bearer " + s.materialsSecret(d.KeyEnv), "X-Title": "materials desk"}
	img, err := s.materialImageCall(ctx, strings.TrimRight(s.setting(MaterialsOpenRouterURLKey), "/")+"/images", hdr, body)
	img.Model = model
	return img, err
}

// runArkImage asks 方舟 for a Seedream image. watermark:false is not
// optional: without it 方舟 stamps its own corner mark, and says nothing.
func runArkImage(ctx context.Context, s *Server, d materialDriver, req materialImageReq) (materialImage, error) {
	model := d.model(s)
	body := map[string]any{"model": model, "prompt": req.Prompt, "size": seedreamSize(req.Width, req.Height),
		"response_format": "b64_json", "watermark": false, "output_format": "jpeg"}
	if len(req.Refs) == 1 {
		body["image"] = req.Refs[0]
	} else if len(req.Refs) > 1 {
		body["image"] = req.Refs
	}
	hdr := map[string]string{"Authorization": "Bearer " + s.materialsSecret(d.KeyEnv)}
	img, err := s.materialImageCall(ctx, strings.TrimRight(s.setting(MaterialsArkURLKey), "/")+"/images/generations", hdr, body)
	img.Model = model
	if err != nil && strings.Contains(err.Error(), "ModelNotOpen") {
		err = fmt.Errorf("%w（%s 没有在方舟控制台开通：先开通，或把 %s 换成已开通的型号）", err, model, MaterialsSeedreamModelKey)
	}
	if err == nil {
		// 方舟's answer carries no cost: the per-image price the hub is told
		img.CostUSD, _ = strconv.ParseFloat(s.setting(MaterialsSeedreamUSDKey), 64)
	}
	return img, err
}

// materialImageCall posts body and reads an OpenAI-shaped images answer:
// data[0].b64_json (or a url, fetched now — it expires), usage.cost in USD.
func (s *Server) materialImageCall(ctx context.Context, url string, hdr map[string]string, body any) (materialImage, error) {
	raw, _ := json.Marshal(body)
	ctx, cancel := context.WithTimeout(ctx, materialUpstreamWait)
	defer cancel()
	rq, err := http.NewRequestWithContext(ctx, http.MethodPost, url, bytes.NewReader(raw))
	if err != nil {
		return materialImage{}, err
	}
	rq.Header.Set("Content-Type", "application/json")
	for k, v := range hdr {
		rq.Header.Set(k, v)
	}
	resp, err := s.materialsClient().Do(rq)
	if err != nil {
		return materialImage{}, fmt.Errorf("upstream unreachable: %s", materialNetWhy(err))
	}
	defer resp.Body.Close()
	b, err := io.ReadAll(io.LimitReader(resp.Body, materialImageBytesMax*2))
	if err != nil {
		return materialImage{}, fmt.Errorf("upstream answer unreadable")
	}
	var out struct {
		Data []struct {
			B64  string `json:"b64_json"`
			URL  string `json:"url"`
			Mime string `json:"media_type"`
		} `json:"data"`
		Usage struct {
			Cost *float64 `json:"cost"`
		} `json:"usage"`
		Error json.RawMessage `json:"error"`
	}
	_ = json.Unmarshal(b, &out)
	if resp.StatusCode/100 != 2 || len(out.Data) == 0 {
		return materialImage{}, fmt.Errorf("upstream %d: %s", resp.StatusCode, materialUpstreamWhy(out.Error))
	}
	var img materialImage
	if out.Usage.Cost != nil && *out.Usage.Cost >= 0 {
		img.CostUSD = *out.Usage.Cost
	}
	switch {
	case out.Data[0].B64 != "":
		img.Data, err = base64.StdEncoding.DecodeString(out.Data[0].B64)
		if err != nil {
			return materialImage{}, fmt.Errorf("upstream image is not base64")
		}
	case out.Data[0].URL != "":
		img.Data, err = s.materialFetch(ctx, out.Data[0].URL)
		if err != nil {
			return materialImage{}, err
		}
	default:
		return materialImage{}, fmt.Errorf("upstream answered no image")
	}
	if len(img.Data) == 0 || len(img.Data) > materialImageBytesMax {
		return materialImage{}, fmt.Errorf("upstream image is empty or over %d MB", materialImageBytesMax>>20)
	}
	img.Mime = http.DetectContentType(img.Data)
	if !strings.HasPrefix(img.Mime, "image/") {
		return materialImage{}, fmt.Errorf("upstream answered %s, not an image", img.Mime)
	}
	return img, nil
}

// materialFetch reads an image a vendor answered as a link.
func (s *Server) materialFetch(ctx context.Context, url string) ([]byte, error) {
	if !strings.HasPrefix(url, "https://") {
		return nil, fmt.Errorf("upstream image link is not https")
	}
	rq, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	if err != nil {
		return nil, err
	}
	resp, err := s.materialsClient().Do(rq)
	if err != nil {
		return nil, fmt.Errorf("upstream image link unreachable: %s", materialNetWhy(err))
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("upstream image link answered %d", resp.StatusCode)
	}
	return io.ReadAll(io.LimitReader(resp.Body, materialImageBytesMax+1))
}

// materialUpstreamWhy is a vendor's error in at most 200 characters: its
// message, never a header or the request.
func materialUpstreamWhy(raw json.RawMessage) string {
	if len(raw) == 0 {
		return "no detail"
	}
	var e struct {
		Message string `json:"message"`
		Code    any    `json:"code"`
	}
	if json.Unmarshal(raw, &e) == nil && (e.Message != "" || e.Code != nil) {
		return clip(strings.TrimSpace(fmt.Sprintf("%v %s", orEmpty(e.Code), e.Message)), 200)
	}
	var s string
	if json.Unmarshal(raw, &s) == nil {
		return clip(s, 200)
	}
	return clip(string(raw), 200)
}

func orEmpty(v any) any {
	if v == nil {
		return ""
	}
	return v
}

// materialNetWhy is a transport error without its URL (which is ours, but
// a proxy's could carry a token in its query some day).
func materialNetWhy(err error) string {
	if errors.Is(err, context.DeadlineExceeded) {
		return "timed out"
	}
	var ue interface{ Unwrap() error }
	if errors.As(err, &ue) {
		if in := ue.Unwrap(); in != nil {
			return clip(in.Error(), 160)
		}
	}
	return clip(err.Error(), 160)
}
