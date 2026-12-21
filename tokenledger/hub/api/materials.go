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
	"log"
	"net/http"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// 快速物料台 (materials desk), phase 1: an internal page of the console
// (/app/materials) where a member of ONE organization picks a scene pack, a
// product and a topic and gets one finished piece — a textless hero image
// from one of three image models, its copy from the pool's text channel, the
// platform's size — kept in the hub's own storage, in their history,
// downloadable, and filed by person and organization.
//
// The gate is one rule, read in three places (/v1/me's `materials`, the page
// at /app/materials, every /v1/materials/ route): the caller is a person
// signed in as themselves (not the operator's door, not an admin's view-as,
// not a read-only ticket, not a connected agent, not a trial) whose
// organization (hub_orgs, PersonOrg) is fleet.materials.org. Empty — the
// default — closes it for everyone: no entry in the menu, the page a 404,
// the API a 403.
//
// Nothing runs on a person's own computer: the copy step is a model call
// the hub makes through the cluster credential proxy with a pass minted for
// the person (metered to them, as a shared task's turn), the image a call to
// the vendor with the hub's own key (materials_drivers.go). Chinese text —
// the title, the QR code, the brand — is set by the page over the textless
// image: an image model writes Chinese wrong.

const (
	MaterialsPathPrefix = "/v1/materials/"
	materialsPagePath   = AppPrefix + "/materials"

	MaterialsOrgKey           = "fleet.materials.org"
	MaterialsFactsKey         = "fleet.materials.facts"
	MaterialsDailyImagesKey   = "fleet.materials.daily_images"
	MaterialsDailyVideosKey   = "fleet.materials.daily_videos"
	MaterialsGPTModelKey      = "fleet.materials.gpt_image_model"
	MaterialsGPTQualityKey    = "fleet.materials.gpt_image_quality"
	MaterialsGeminiModelKey   = "fleet.materials.gemini_image_model"
	MaterialsSeedreamModelKey = "fleet.materials.seedream_model"
	MaterialsSeedreamUSDKey   = "fleet.materials.seedream_usd"
	MaterialsOpenRouterURLKey = "fleet.materials.openrouter_url"
	MaterialsArkURLKey        = "fleet.materials.ark_url"
	MaterialsCredproxyURLKey  = "fleet.materials.credproxy_url"
	MaterialsTextEngineKey    = "fleet.materials.text_engine"
	MaterialsClaudeModelKey   = "fleet.materials.claude_model"
	MaterialsCodexModelKey    = "fleet.materials.codex_model"

	materialsTopicMax   = 300
	materialsPGBytesMax = 6 << 20
	materialsStale      = 15 * time.Minute
	materialsTextWait   = 3 * time.Minute
	materialsPassTTL    = 10 * time.Minute
	materialsObjPrefix  = "materials/"
)

// materialsDay is the day a daily limit counts: Beijing time.
var materialsDay = time.FixedZone("CST", 8*3600)

func materialsDayStart(now time.Time) time.Time {
	t := now.In(materialsDay)
	return time.Date(t.Year(), t.Month(), t.Day(), 0, 0, 0, 0, materialsDay)
}

func init() {
	text := func(def, help string) hubSetting {
		return hubSetting{def: def, help: help, check: func(_ *Server, v string) (string, string) {
			return strings.TrimSpace(v), ""
		}}
	}
	count := func(key, def, help string) hubSetting {
		return hubSetting{def: def, help: help, check: func(_ *Server, v string) (string, string) {
			v = strings.TrimSpace(v)
			if n, err := strconv.Atoi(v); err != nil || n < 0 || n > 10000 {
				return "", key + " is a whole number 0–10000"
			}
			return v, ""
		}}
	}
	url := func(key, def, help string) hubSetting {
		return hubSetting{def: def, help: help, check: func(_ *Server, v string) (string, string) {
			v = strings.TrimRight(strings.TrimSpace(v), "/")
			if v != "" && !strings.HasPrefix(v, "https://") && !strings.HasPrefix(v, "http://") {
				return "", key + " is an http(s) URL, or empty"
			}
			return v, ""
		}}
	}
	hubSettings[MaterialsFactsKey] = hubSetting{def: "",
		help: "物料台's business fact book as JSON ({version, brand, products:[{id, name, positioning, selling_points, prices, cases, url}]}, every fact {value, source}; schema docs/dev/MATERIALS.md); empty (default) reads the file CCQUOTA_MATERIALS_FACTS_FILE names, else the desk says 事实库未配置 and makes nothing",
		check: func(s *Server, v string) (string, string) {
			v = strings.TrimSpace(v)
			if v == "" {
				return "", ""
			}
			if _, err := parseMaterialFacts([]byte(v)); err != nil {
				return "", MaterialsFactsKey + ": " + err.Error()
			}
			return v, ""
		}}
	hubSettings[MaterialsOrgKey] = hubSetting{def: "",
		help: "物料台 (/app/materials): the ONE organization (hub_orgs org_id) whose members may use it; empty (default) closes it for everyone — the platform and trial organizations are refused",
		check: func(s *Server, v string) (string, string) {
			v = strings.TrimSpace(v)
			if v == "" {
				return "", ""
			}
			if v == store.OrgPlatform || v == store.OrgTrial {
				return "", MaterialsOrgKey + " names a dedicated organization, never " + store.OrgPlatform + " or " + store.OrgTrial
			}
			if s != nil && s.Store != nil {
				if _, err := s.Store.Org(v); err != nil {
					return "", MaterialsOrgKey + ": no organization " + v + " (create it first)"
				}
			}
			return v, ""
		}}
	hubSettings[MaterialsDailyImagesKey] = count(MaterialsDailyImagesKey, "20", "物料台: images one person may generate per day (Beijing time); 0 = none")
	hubSettings[MaterialsDailyVideosKey] = count(MaterialsDailyVideosKey, "0", "物料台: videos one person may generate per day (Beijing time; video is phase 2); 0 = none")
	// openai/gpt-image-2 until 2026-12-21: 2.6-flare is the same price per
	// token, takes the same size/quality, and is the speed tier (MATERIALS.md)
	hubSettings[MaterialsGPTModelKey] = text("openai/gpt-image-2.6-flare", "物料台: the OpenRouter model of the gpt-image driver")
	hubSettings[MaterialsGPTQualityKey] = hubSetting{def: "medium", help: "物料台: gpt-image quality — low · medium · high",
		check: func(_ *Server, v string) (string, string) {
			switch v = strings.TrimSpace(v); v {
			case "low", "medium", "high":
				return v, ""
			}
			return "", MaterialsGPTQualityKey + " is low, medium or high"
		}}
	hubSettings[MaterialsGeminiModelKey] = text("google/gemini-3.1-flash-image", "物料台: the OpenRouter model of the gemini-image driver")
	// doubao-seedream-5-5-261028 until 2026-12-21: a model must be opened in
	// 方舟's console first, and 5.5 answered 404 ModelNotOpen where 5.0 pro was open
	hubSettings[MaterialsSeedreamModelKey] = text("doubao-seedream-5-0-pro-260628", "物料台: the 方舟 model (or ep-… endpoint) of the seedream driver — it must be opened (开通) in 方舟's console first")
	hubSettings[MaterialsSeedreamUSDKey] = hubSetting{def: "0", help: "物料台: what one Seedream image costs in USD (方舟 answers no cost; the ledger files this); 0 = not recorded",
		check: func(_ *Server, v string) (string, string) {
			v = strings.TrimSpace(v)
			if f, err := strconv.ParseFloat(v, 64); err != nil || f < 0 || f > 10 {
				return "", MaterialsSeedreamUSDKey + " is a price in USD, 0–10"
			}
			return v, ""
		}}
	hubSettings[MaterialsOpenRouterURLKey] = url(MaterialsOpenRouterURLKey, "https://openrouter.ai/api/v1", "物料台: OpenRouter's API base (a relay in front of it may stand here)")
	hubSettings[MaterialsArkURLKey] = url(MaterialsArkURLKey, "https://ark.cn-beijing.volces.com/api/v3", "物料台: 火山方舟's API base")
	hubSettings[MaterialsCredproxyURLKey] = url(MaterialsCredproxyURLKey, "http://fleet-credproxy.fleet-workers.svc.cluster.local",
		"物料台: the cluster credential proxy the copy step's model call goes through, metered to the person; empty = no copy step")
	// codex since 2026-12-21: a bare Messages call on a Claude subscription is
	// refused (429) — the subscription takes Claude Code's own traffic only
	hubSettings[MaterialsTextEngineKey] = hubSetting{def: credgate.Codex, help: "物料台: the copy step's engine — codex (default) · claude (a bare Messages call: a Claude subscription refuses it with 429; only an API-key source answers)",
		check: func(_ *Server, v string) (string, string) {
			switch v = strings.TrimSpace(v); v {
			case credgate.Claude, credgate.Codex:
				return v, ""
			}
			return "", MaterialsTextEngineKey + " is claude or codex"
		}}
	hubSettings[MaterialsClaudeModelKey] = text("claude-sonnet-5-5", "物料台: the copy step's Claude model")
	// gpt-5.5 was the default until 2026-12-21: the ChatGPT accounts' Codex
	// catalog does not list it (400 model_not_in_accessible_catalog)
	hubSettings[MaterialsCodexModelKey] = text("gpt-6-sol", "物料台: the copy step's Codex model — one the ChatGPT accounts' Codex catalog lists")
}

// materialsPerson is the gate: whom a request is, when they may use the desk.
func (s *Server) materialsPerson(r *http.Request) (principal, org string, ok bool) {
	want := strings.TrimSpace(s.setting(MaterialsOrgKey))
	if want == "" || want == store.OrgPlatform || want == store.OrgTrial || s.Store == nil {
		return "", "", false
	}
	if viewAsAsked(r) != "" || viewAsOf(r.Context()) != nil || doorOf(r.Context()) == doorAgent {
		return "", "", false
	}
	if sess := sessionOf(r.Context()); sess != nil && sess.RO {
		return "", "", false
	}
	p, _, code, _ := s.chatPerson(r)
	if code != "" || p == "" {
		return "", "", false
	}
	if role, err := s.personRole(p); err != nil || role == "" || role == roleTrial {
		return "", "", false
	}
	got, _, err := s.Store.PersonOrg(p)
	if err != nil || got != want {
		return "", "", false
	}
	return p, got, true
}

func (s *Server) materialsAllowed(r *http.Request) bool {
	_, _, ok := s.materialsPerson(r)
	return ok
}

// materialsRun keeps one generation per person starting at a time on this
// replica, so two clicks cannot both pass the daily count.
var materialsRun sync.Map // principal → *sync.Mutex

func materialsLock(p string) func() {
	m, _ := materialsRun.LoadOrStore(p, &sync.Mutex{})
	mu := m.(*sync.Mutex)
	mu.Lock()
	return mu.Unlock
}

// handleMaterials serves MaterialsPathPrefix + config · generate · history ·
// item/<id> · asset/<id>.
func (s *Server) handleMaterials(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	p, org, ok := s.materialsPerson(r)
	if !ok {
		refuseJSON(w, http.StatusNotFound, "materials_off", "物料台未对你开放")
		return
	}
	name := strings.TrimPrefix(r.URL.Path, MaterialsPathPrefix)
	get := func() bool {
		if r.Method != http.MethodGet && r.Method != http.MethodHead {
			w.Header().Set("Allow", "GET")
			httpError(w, http.StatusMethodNotAllowed, "GET only")
			return false
		}
		return true
	}
	switch {
	case name == "config":
		if get() {
			s.materialsConfig(w, p)
		}
	case name == "history":
		if get() {
			s.materialsHistory(w, p)
		}
	case strings.HasPrefix(name, "item/"):
		if get() {
			s.materialsItem(w, p, strings.TrimPrefix(name, "item/"))
		}
	case strings.HasPrefix(name, "asset/"):
		if get() {
			s.materialsAsset(w, r, p, strings.TrimPrefix(name, "asset/"))
		}
	case name == "generate":
		if r.Method != http.MethodPost {
			w.Header().Set("Allow", "POST")
			httpError(w, http.StatusMethodNotAllowed, "POST only")
			return
		}
		if r.Header.Get("X-Fleet-Webchat") != "1" {
			refuseJSON(w, http.StatusForbidden, "forbidden", "X-Fleet-Webchat: 1 is required")
			return
		}
		s.materialsGenerate(w, r, p, org)
	case strings.HasPrefix(name, "thread/"):
		if get() {
			s.materialsThreadGet(w, p, strings.TrimPrefix(name, "thread/"))
		}
	case name == "revise" || name == "revert":
		if r.Method != http.MethodPost {
			w.Header().Set("Allow", "POST")
			httpError(w, http.StatusMethodNotAllowed, "POST only")
			return
		}
		if r.Header.Get("X-Fleet-Webchat") != "1" {
			refuseJSON(w, http.StatusForbidden, "forbidden", "X-Fleet-Webchat: 1 is required")
			return
		}
		if name == "revise" {
			s.materialsRevisePost(w, r, p, org)
		} else {
			s.materialsRevertPost(w, r, p, org)
		}
	default:
		http.NotFound(w, r)
	}
}

// materialsLimit is one daily limit and what stands against it today.
type materialsLimit struct {
	Limit int       `json:"limit"`
	Used  int       `json:"used"`
	Reset time.Time `json:"reset"`
}

func (s *Server) materialsLimitOf(p, kind string, now time.Time) (materialsLimit, error) {
	key := MaterialsDailyImagesKey
	if kind == store.MaterialVideo {
		key = MaterialsDailyVideosKey
	}
	limit, _ := strconv.Atoi(s.setting(key))
	day := materialsDayStart(now)
	used, err := s.Store.MaterialsCounted(p, kind, day)
	return materialsLimit{Limit: limit, Used: used, Reset: day.AddDate(0, 0, 1).UTC()}, err
}

func (s *Server) materialsConfig(w http.ResponseWriter, p string) {
	now := time.Now()
	img, err := s.materialsLimitOf(p, store.MaterialImage, now)
	if err != nil {
		httpError(w, http.StatusInternalServerError, err.Error())
		return
	}
	vid, err := s.materialsLimitOf(p, store.MaterialVideo, now)
	if err != nil {
		httpError(w, http.StatusInternalServerError, err.Error())
		return
	}
	type driverView struct {
		Name  string `json:"name"`
		Label string `json:"label"`
		Model string `json:"model"`
		Ready bool   `json:"ready"`
		Why   string `json:"why,omitempty"` // not ready: why
		Sub   bool   `json:"sub"`           // on the subscription pool, cost 0
	}
	drivers := make([]driverView, 0, len(materialDrivers))
	for _, d := range materialDrivers {
		ok, why := d.readyWhy(s, p)
		drivers = append(drivers, driverView{Name: d.Name, Label: d.Label, Model: d.model(s), Ready: ok, Why: why, Sub: d.Sub})
	}
	defDriver, defNote := s.materialsDefaultDriver(p)
	type productView struct {
		materialProduct
		Has map[string]bool `json:"has"`
	}
	book, booked := s.materialFacts()
	products := make([]productView, 0, len(book.Products))
	for _, pr := range book.Products {
		has := map[string]bool{}
		for k := range materialFactWords {
			has[k] = pr.has(k)
		}
		products = append(products, productView{materialProduct: pr, Has: has})
	}
	engine := s.setting(MaterialsTextEngineKey)
	writeJSON(w, http.StatusOK, map[string]any{
		"facts_configured": booked, "brand": book.Brand, "packs": materialPacks, "products": products, "facts_version": book.Version,
		"fact_words": materialFactWords, "drivers": drivers, "default_driver": defDriver, "default_note": defNote,
		"limits": map[string]materialsLimit{store.MaterialImage: img, store.MaterialVideo: vid},
		"text":   map[string]any{"engine": engine, "model": s.materialsTextModel(engine), "ready": s.setting(MaterialsCredproxyURLKey) != "" || s.MaterialsText != nil},
		// phase 2: the ways a piece can be made; render false = only the
		// phase-1 way (no renderer on this hub)
		"render": s.materialsRenderReady(),
		"modes": []map[string]string{{"key": materialModeAuto, "label": "自动"}, {"key": materialModeMix, "label": materialModeWords[materialModeMix]},
			{"key": materialModeCode, "label": materialModeWords[materialModeCode]}, {"key": materialModeImage, "label": materialModeWords[materialModeImage]}},
	})
}

// materialItem is a generation as the page reads it.
type materialItem struct {
	ID       string            `json:"id"`
	Pack     string            `json:"pack"`
	Product  string            `json:"product"`
	Topic    string            `json:"topic"`
	Driver   string            `json:"driver"`
	Model    string            `json:"model"`
	State    string            `json:"state"`
	Error    string            `json:"error,omitempty"`
	Copy     *materialCopy     `json:"copy,omitempty"`
	Missing  []materialMissing `json:"missing,omitempty"`
	Width    int               `json:"width"`
	Height   int               `json:"height"`
	CostUSD  float64           `json:"cost_usd"`
	Asset    string            `json:"asset,omitempty"`
	Created  time.Time         `json:"created"`
	Finished *time.Time        `json:"finished,omitempty"`

	// phase 2 (materials_v2.go): the way it was made ("" = composed on the
	// page, phase 1), its thread and version, the round's words, what the
	// check found on the final render, its picture
	Mode     string          `json:"mode,omitempty"`
	Thread   string          `json:"thread,omitempty"`
	Version  int             `json:"version,omitempty"`
	Parent   string          `json:"parent,omitempty"`
	Ask      string          `json:"ask,omitempty"`
	Reply    string          `json:"reply,omitempty"`
	Change   string          `json:"change,omitempty"`
	Checks   []materialIssue `json:"checks,omitempty"`
	Bg       string          `json:"bg,omitempty"`
	Images   int             `json:"images"`
	Rendered bool            `json:"rendered"` // the asset is the finished piece, not a picture to compose
}

func materialItemOf(book materialFactBook, m store.Material) materialItem {
	it := materialItem{ID: m.ID, Pack: m.Pack, Product: m.Product, Topic: m.Topic, Driver: m.Driver, Model: m.Model,
		State: m.State, Error: m.Error, Width: m.Width, Height: m.Height, CostUSD: m.CostUSD, Created: m.Created, Finished: m.Finished}
	if m.CopyJSON != "" {
		var c materialCopy
		if json.Unmarshal([]byte(m.CopyJSON), &c) == nil {
			it.Copy = &c
		}
	}
	if pack, ok := materialPackOf(m.Pack); ok {
		if prod, ok := book.product(m.Product); ok {
			_, it.Missing, _ = materialPlan(pack, prod)
		}
	}
	if m.State == store.MaterialDone {
		it.Asset = MaterialsPathPrefix + "asset/" + m.ID
	}
	it.Mode, it.Thread, it.Version, it.Parent, it.Ask, it.Reply, it.Change, it.Images = m.Mode, m.Thread, m.Version, m.Parent, m.Ask, m.Reply, m.Change, m.Images
	if m.Mode != "" {
		it.Rendered = true
		if m.BgFrom != "" && m.State != store.MaterialRunning {
			it.Bg = MaterialsPathPrefix + "asset/" + m.ID + "?part=bg"
		}
		if m.Checks != "" {
			_ = json.Unmarshal([]byte(m.Checks), &it.Checks)
		}
	}
	return it
}

func (s *Server) materialsHistory(w http.ResponseWriter, p string) {
	now := time.Now()
	if _, err := s.Store.FailStaleMaterials(now.Add(-materialsStale), now); err != nil {
		log.Printf("materials: stale: %v", err)
	}
	rows, err := s.Store.Materials(p, 100)
	if err != nil {
		httpError(w, http.StatusInternalServerError, err.Error())
		return
	}
	book, _ := s.materialFacts()
	out := make([]materialItem, 0, len(rows))
	for _, m := range rows {
		out = append(out, materialItemOf(book, m))
	}
	writeJSON(w, http.StatusOK, map[string]any{"items": out})
}

func (s *Server) materialsItem(w http.ResponseWriter, p, id string) {
	m, err := s.Store.Material(p, id)
	if errors.Is(err, store.ErrNoMaterial) {
		refuseJSON(w, http.StatusNotFound, "not_found", "没有这条生成记录")
		return
	}
	if err != nil {
		httpError(w, http.StatusInternalServerError, err.Error())
		return
	}
	if m.State == store.MaterialRunning && time.Since(m.Created) > materialsStale {
		_, _ = s.Store.FailStaleMaterials(time.Now().Add(-materialsStale), time.Now())
		if m2, err := s.Store.Material(p, id); err == nil {
			m = m2
		}
	}
	book, _ := s.materialFacts()
	writeJSON(w, http.StatusOK, materialItemOf(book, m))
}

// materialsAsset hands the owner their image, from the hub itself — the
// page draws it on a canvas, which a cross-origin link would taint.
func (s *Server) materialsAsset(w http.ResponseWriter, r *http.Request, p, id string) {
	m, err := s.Store.Material(p, id)
	if err != nil || m.State != store.MaterialDone {
		http.NotFound(w, r)
		return
	}
	if r.URL.Query().Get("part") == "bg" {
		// the picture under a v2 design (maybe an earlier version's)
		data, mime, err := s.materialsBg(r.Context(), p, m.BgFrom)
		if err != nil || len(data) == 0 {
			http.NotFound(w, r)
			return
		}
		w.Header().Set("Cache-Control", "private, max-age=86400")
		w.Header().Set("Content-Type", mime)
		w.Header().Set("X-Content-Type-Options", "nosniff")
		if r.URL.Query().Get("download") == "1" {
			w.Header().Set("Content-Disposition", `attachment; filename="materials-`+m.Pack+"-"+m.ID+"-bg"+materialExt(mime)+`"`)
		}
		_, _ = w.Write(data)
		return
	}
	var data []byte
	switch {
	case m.S3Key != "":
		b := s.runnerBucket()
		if b == nil {
			http.Error(w, "the hub's bucket is not set", http.StatusServiceUnavailable)
			return
		}
		u, err := b.PresignGet(r.Context(), m.S3Key, m.ID+materialExt(m.Mime), time.Minute, time.Now())
		if err == nil {
			data, err = s.materialObject(r.Context(), u)
		}
		if err != nil {
			http.Error(w, "the image could not be read from the bucket", http.StatusBadGateway)
			return
		}
	default:
		if data, err = base64.StdEncoding.DecodeString(m.Content); err != nil {
			http.Error(w, "unreadable", http.StatusInternalServerError)
			return
		}
	}
	w.Header().Set("Cache-Control", "private, max-age=86400")
	w.Header().Set("Content-Type", m.Mime)
	w.Header().Set("X-Content-Type-Options", "nosniff")
	if r.URL.Query().Get("download") == "1" {
		w.Header().Set("Content-Disposition", `attachment; filename="materials-`+m.Pack+"-"+m.ID+materialExt(m.Mime)+`"`)
	}
	_, _ = w.Write(data)
}

func (s *Server) materialObject(ctx context.Context, url string) ([]byte, error) {
	rq, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	if err != nil {
		return nil, err
	}
	resp, err := (&http.Client{Timeout: time.Minute}).Do(rq)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("bucket answered %d", resp.StatusCode)
	}
	return io.ReadAll(io.LimitReader(resp.Body, materialImageBytesMax+1))
}

func materialExt(mime string) string {
	switch mime {
	case "image/png":
		return ".png"
	case "image/webp":
		return ".webp"
	}
	return ".jpg"
}

// materialsGenerateIn is POST generate's body. From names an earlier
// generation whose copy is kept: the same piece, re-drawn by another model.
type materialsGenerateIn struct {
	Pack    string `json:"pack"`
	Product string `json:"product"`
	Topic   string `json:"topic"`
	Driver  string `json:"driver"`
	From    string `json:"from"`
	// Mode: auto (default) · code · mix · image — phase 2's ways
	// (materials_design.go); ignored on a hub with no renderer
	Mode string `json:"mode"`
}

func (s *Server) materialsGenerate(w http.ResponseWriter, r *http.Request, p, org string) {
	var in materialsGenerateIn
	if err := json.NewDecoder(io.LimitReader(r.Body, 16<<10)).Decode(&in); err != nil {
		refuseJSON(w, http.StatusBadRequest, "invalid_argument", "body is {pack, product, topic, driver, mode?, from?}")
		return
	}
	in.Topic = strings.TrimSpace(in.Topic)
	mode, ok := materialModeOf(in.Mode)
	if !ok {
		refuseJSON(w, http.StatusBadRequest, "unknown_mode", "出法只有 auto · code · mix · image："+in.Mode)
		return
	}
	var from *store.Material
	if in.From != "" {
		if fm, err := s.Store.Material(p, in.From); err == nil && fm.Mode != "" {
			// a v2 piece: the same design, a picture from another model — a
			// new version of its thread
			s.materialsRedrawPost(w, p, org, in.From, in.Driver)
			return
		}
		m, err := s.Store.Material(p, in.From)
		if err != nil || m.CopyJSON == "" || m.Prompt == "" {
			refuseJSON(w, http.StatusNotFound, "not_found", "要换模型重出的那一件不存在，或还没有文案")
			return
		}
		from = &m
		in.Pack, in.Product, in.Topic = m.Pack, m.Product, m.Topic
	}
	pack, ok := materialPackOf(in.Pack)
	if !ok {
		refuseJSON(w, http.StatusBadRequest, "unknown_pack", "没有这个场景包："+in.Pack)
		return
	}
	book, booked := s.materialFacts()
	if !booked {
		refuseJSON(w, http.StatusServiceUnavailable, "facts_unset", "事实库未配置：管理员设置 "+MaterialsFactsKey+" 或 CCQUOTA_MATERIALS_FACTS_FILE 后才能生成")
		return
	}
	prod, ok := book.product(in.Product)
	if !ok {
		refuseJSON(w, http.StatusBadRequest, "unknown_product", "事实库里没有这个产品："+in.Product)
		return
	}
	if in.Topic == "" || len([]rune(in.Topic)) > materialsTopicMax {
		refuseJSON(w, http.StatusBadRequest, "invalid_topic", fmt.Sprintf("主题必填，最多 %d 字", materialsTopicMax))
		return
	}
	drv, err := materialDriverOf(in.Driver)
	if err != nil {
		refuseJSON(w, http.StatusBadRequest, "unknown_driver", err.Error())
		return
	}
	if ok, why := drv.readyWhy(s, p); !ok {
		refuseJSON(w, http.StatusServiceUnavailable, "driver_off", drv.Label+" 现在用不了（"+why+"），换一个模型或联系管理员")
		return
	}
	sections, missing, ok := materialPlan(pack, prod)
	if !ok {
		writeJSON(w, http.StatusUnprocessableEntity, map[string]any{"code": "facts_missing",
			"error": prod.Name + " 在事实库里缺「一句话定位」，不生成；请先补事实库", "missing": missing})
		return
	}
	if from == nil && s.setting(MaterialsCredproxyURLKey) == "" && s.MaterialsText == nil {
		refuseJSON(w, http.StatusServiceUnavailable, "text_off", "文案通道没有配置（"+MaterialsCredproxyURLKey+"）")
		return
	}
	unlock := materialsLock(p)
	defer unlock()
	now := time.Now()
	lim, err := s.materialsLimitOf(p, store.MaterialImage, now)
	if err != nil {
		httpError(w, http.StatusInternalServerError, err.Error())
		return
	}
	v2 := from == nil && s.materialsRenderReady()
	// a way that calls an image model needs the day's room for it; 自动 and
	// 纯代码 never do (自动 falls back to the design alone)
	if lim.Used >= lim.Limit && (!v2 || materialModeNeedsImage(mode)) {
		writeJSON(w, http.StatusTooManyRequests, map[string]any{"code": "daily_limit",
			"error": fmt.Sprintf("今天的图片额度用完了（%d/%d 张），北京时间明天 0 点恢复；纯代码和「自动」不占图片额度", lim.Used, lim.Limit), "limit": lim})
		return
	}
	m := store.Material{ID: materialsNewID(), Principal: p, OrgID: org, Kind: store.MaterialImage,
		Pack: pack.Key, Product: prod.ID, Topic: in.Topic, Driver: drv.Name, Model: drv.model(s), State: store.MaterialRunning,
		Width: pack.Width, Height: pack.Height, Created: now, Images: 1}
	if v2 {
		m.Images, m.Mode, m.Thread, m.Version, m.Change = 0, mode, m.ID, 1, "new"
		m.TextModel = s.materialsTextModel(s.setting(MaterialsTextEngineKey))
		if !materialModeNeedsImage(mode) {
			m.Model = ""
		}
		if err := s.Store.AddMaterial(m); err != nil {
			httpError(w, http.StatusInternalServerError, err.Error())
			return
		}
		s.chatAudit(p, "materials_generate", pack.Key+" "+prod.ID+" "+mode+" "+drv.Name+" "+m.ID)
		go s.materialsJobV2(m, materialJob{pack: pack, prod: prod, sections: sections, drv: drv, mode: mode})
		it := materialItemOf(book, m)
		it.Missing = missing
		writeJSON(w, http.StatusAccepted, it)
		return
	}
	if from != nil {
		m.CopyJSON, m.Prompt, m.TextModel = from.CopyJSON, from.Prompt, from.TextModel
	} else {
		m.TextModel = s.materialsTextModel(s.setting(MaterialsTextEngineKey))
	}
	if err := s.Store.AddMaterial(m); err != nil {
		httpError(w, http.StatusInternalServerError, err.Error())
		return
	}
	s.chatAudit(p, "materials_generate", pack.Key+" "+prod.ID+" "+drv.Name+" "+m.ID)
	go s.materialsJob(m, pack, prod, sections, drv)
	it := materialItemOf(book, m)
	it.Missing = missing
	writeJSON(w, http.StatusAccepted, it)
}

// materialsJob runs one generation to its end: the copy (unless kept), the
// image, the bytes kept, the row finished — done or failed, never left.
func (s *Server) materialsJob(m store.Material, pack materialPack, prod materialProduct, sections []materialSection, drv materialDriver) {
	ctx, cancel := context.WithTimeout(context.Background(), materialsStale-time.Minute)
	defer cancel()
	fail := func(why string) {
		m.State, m.Error = store.MaterialFailed, clip(why, 500)
		if err := s.Store.FinishMaterial(m, time.Now()); err != nil {
			log.Printf("materials: %s: finish: %v", m.ID, err)
		}
	}
	defer func() {
		if v := recover(); v != nil {
			log.Printf("materials: %s: panic: %v", m.ID, v)
			fail("internal error")
		}
	}()
	if m.CopyJSON == "" {
		c, in, out, err := s.materialsCopy(ctx, m, pack, prod, sections)
		if err != nil {
			fail("文案：" + err.Error())
			return
		}
		if strings.TrimSpace(c.ImagePrompt) == "" {
			fail("文案：the copy step left out the image prompt")
			return
		}
		raw, _ := json.Marshal(c)
		m.CopyJSON, m.Prompt = string(raw), materialImagePrompt(c.ImagePrompt)
		if err := s.Store.SetMaterialCopy(m.ID, m.CopyJSON, m.Prompt, in, out); err != nil {
			log.Printf("materials: %s: copy: %v", m.ID, err)
		}
	}
	img, err := drv.generate(ctx, s, materialImageReq{Prompt: m.Prompt, Width: m.Width, Height: m.Height, Principal: m.Principal, ID: m.ID})
	if err != nil {
		fail("出图（" + drv.Label + "）：" + err.Error())
		return
	}
	m.Model, m.Mime, m.Size, m.CostUSD = img.Model, img.Mime, int64(len(img.Data)), img.CostUSD
	if b := s.runnerBucket(); b != nil {
		key := materialsObjPrefix + m.ID + materialExt(img.Mime)
		if err := b.Put(ctx, key, img.Mime, img.Data); err == nil {
			m.S3Key = key
		} else {
			log.Printf("materials: %s: to s3: %v", m.ID, err)
		}
	}
	if m.S3Key == "" {
		if len(img.Data) > materialsPGBytesMax {
			fail(fmt.Sprintf("图片 %d MB，hub 没有配置存储桶（%s），存不下", len(img.Data)>>20, TaskRunnerBucketKey))
			return
		}
		m.Content = base64.StdEncoding.EncodeToString(img.Data)
	}
	m.State = store.MaterialDone
	if err := s.Store.FinishMaterial(m, time.Now()); err != nil {
		log.Printf("materials: %s: finish: %v", m.ID, err)
	}
}

// materialsCopy writes the piece's copy; a draft carrying a number the facts
// and the topic do not is sent back once, then refused.
func (s *Server) materialsCopy(ctx context.Context, m store.Material, pack materialPack, prod materialProduct, sections []materialSection, modes ...string) (materialCopy, int64, int64, error) {
	book, _ := s.materialFacts()
	system, user := materialPrompts(book.Brand, pack, prod, sections, m.Topic, modes...)
	allowed := materialFactLines(prod, sections) + "\n" + m.Topic
	var tin, tout int64
	for attempt := 0; attempt < 2; attempt++ {
		text, in, out, err := s.materialsTextCall(ctx, m, system, user)
		tin, tout = tin+in, tout+out
		if err != nil {
			return materialCopy{}, tin, tout, err
		}
		c, err := parseMaterialCopy(text, sections)
		if err != nil {
			if attempt == 0 {
				user += "\n\n上一稿不是合格的 JSON 或缺了部分，请严格按格式重新输出完整 JSON。"
				continue
			}
			return materialCopy{}, tin, tout, err
		}
		stray := materialsStrayNumbers(c, allowed)
		if len(stray) == 0 {
			return c, tin, tout, nil
		}
		if attempt == 0 {
			user += "\n\n上一稿出现了事实表和主题里都没有的数字：" + strings.Join(stray, "、") + "。重写，删掉这些数字，不要换成别的数字。"
			continue
		}
		return materialCopy{}, tin, tout, fmt.Errorf("稿件里出现了事实库以外的数字（%s），已拒绝", strings.Join(stray, "、"))
	}
	return materialCopy{}, tin, tout, errors.New("no copy")
}

func (s *Server) materialsTextModel(engine string) string {
	if engine == credgate.Codex {
		return s.setting(MaterialsCodexModelKey)
	}
	return s.setting(MaterialsClaudeModelKey)
}

// materialsTextCall is one model call for the copy, as the person: a pass
// minted for them (the shared task runner's machine, so the same
// subscription policy holds), sent to the cluster credential proxy, revoked
// after. The proxy meters it to them (pool_usage, worker materials/<id>).
func (s *Server) materialsTextCall(ctx context.Context, m store.Material, system, user string) (string, int64, int64, error) {
	engine := s.setting(MaterialsTextEngineKey)
	model := s.materialsTextModel(engine)
	if s.MaterialsText != nil {
		return s.MaterialsText(ctx, m.Principal, engine, model, system, user)
	}
	proxy := strings.TrimRight(s.setting(MaterialsCredproxyURLKey), "/")
	if proxy == "" {
		return "", 0, 0, errors.New("文案通道没有配置")
	}
	tok, end, err := s.materialsPass(m.Principal, m.ID, engine, "copy")
	if err != nil {
		return "", 0, 0, err
	}
	defer end()
	ctx, cancel := context.WithTimeout(ctx, materialsTextWait)
	defer cancel()
	if engine == credgate.Codex {
		return materialsCodexCall(ctx, proxy, tok, model, system, user)
	}
	return materialsClaudeCall(ctx, proxy, tok, model, system, user)
}

func materialsClaudeCall(ctx context.Context, proxy, pass, model, system, user string) (string, int64, int64, error) {
	body, _ := json.Marshal(map[string]any{"model": model, "max_tokens": 16000, "system": system,
		"messages": []map[string]any{{"role": "user", "content": user}}})
	rq, err := http.NewRequestWithContext(ctx, http.MethodPost, proxy+"/v1/proxy/anthropic/v1/messages", bytes.NewReader(body))
	if err != nil {
		return "", 0, 0, err
	}
	rq.Header.Set("Content-Type", "application/json")
	rq.Header.Set("Authorization", "Bearer "+pass)
	rq.Header.Set("anthropic-version", "2023-06-01")
	resp, err := http.DefaultClient.Do(rq)
	if err != nil {
		return "", 0, 0, fmt.Errorf("文案通道不通：%s", materialNetWhy(err))
	}
	defer resp.Body.Close()
	b, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	var out struct {
		Content []struct {
			Type string `json:"type"`
			Text string `json:"text"`
		} `json:"content"`
		Usage struct {
			In  int64 `json:"input_tokens"`
			Out int64 `json:"output_tokens"`
		} `json:"usage"`
		Error json.RawMessage `json:"error"`
	}
	_ = json.Unmarshal(b, &out)
	if resp.StatusCode != http.StatusOK {
		return "", 0, 0, fmt.Errorf("文案通道 %d：%s", resp.StatusCode, materialUpstreamWhy(out.Error))
	}
	var text strings.Builder
	for _, c := range out.Content {
		if c.Type == "text" {
			text.WriteString(c.Text)
		}
	}
	return text.String(), out.Usage.In, out.Usage.Out, nil
}

// materialsCodexCall asks the Responses API through the proxy's Codex road,
// which streams: the text deltas, and the usage on response.completed.
func materialsCodexCall(ctx context.Context, proxy, pass, model, system, user string) (string, int64, int64, error) {
	body, _ := json.Marshal(map[string]any{"model": model, "instructions": system, "stream": true, "store": false,
		"input": []map[string]any{{"type": "message", "role": "user",
			"content": []map[string]string{{"type": "input_text", "text": user}}}}})
	rq, err := http.NewRequestWithContext(ctx, http.MethodPost, proxy+"/v1/proxy/codex/responses", bytes.NewReader(body))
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
			return "", in, out, errors.New("文案通道：模型没有完成这一稿")
		}
	}
	if err := sc.Err(); err != nil {
		return "", in, out, fmt.Errorf("文案通道中断：%s", materialNetWhy(err))
	}
	return text.String(), in, out, nil
}

// MeUsageMaterials is 物料台 on 我的用量: what the person generated in the
// range, by model, with its cost, and today's image count against the limit.
type MeUsageMaterials struct {
	TodayImages int                     `json:"today_images"`
	LimitImages int                     `json:"limit_images"`
	Count       int                     `json:"count"`
	CostUSD     float64                 `json:"cost_usd"`
	ByModel     []MeUsageMaterialsModel `json:"by_model"`
}

// MeUsageMaterialsModel is one model's generations in the range.
type MeUsageMaterialsModel struct {
	Driver  string  `json:"driver"`
	Model   string  `json:"model"`
	Kind    string  `json:"kind"`
	Count   int     `json:"count"`
	Failed  int     `json:"failed"`
	CostUSD float64 `json:"cost_usd"`
	Sub     bool    `json:"sub"` // on the subscription pool: cost 0, its tokens in the pool usage
	// Unpriced: a paid driver whose pieces carry no cost (Seedream with
	// fleet.materials.seedream_usd 0) — the page says 未计价, not $0.000
	Unpriced bool `json:"unpriced,omitempty"`
}

// meUsageMaterials is the section; nil when the person made nothing in the
// range — the page draws no card for it.
func (s *Server) meUsageMaterials(principal string, since, now time.Time) (*MeUsageMaterials, error) {
	if principal == "" {
		return nil, nil
	}
	from := since
	if day := materialsDayStart(now); day.Before(from) {
		from = day
	}
	rows, err := s.Store.MaterialsSince(principal, from)
	if err != nil || len(rows) == 0 {
		return nil, err
	}
	out := &MeUsageMaterials{ByModel: []MeUsageMaterialsModel{}}
	out.LimitImages, _ = strconv.Atoi(s.setting(MaterialsDailyImagesKey))
	day := materialsDayStart(now)
	idx := map[string]int{}
	for _, m := range rows {
		if m.Kind == store.MaterialImage && !m.Created.Before(day) && m.State != store.MaterialFailed {
			out.TodayImages += m.Images
		}
		if m.Created.Before(since) {
			continue
		}
		driver, model := m.Driver, m.Model
		if m.Mode != "" && m.Images == 0 {
			// a version no image model drew: the design alone, on the text
			// model (its tokens are in the pool usage) — cost 0
			driver, model = "html", m.TextModel
		}
		k := driver + "\x00" + model + "\x00" + m.Kind
		i, ok := idx[k]
		if !ok {
			i = len(out.ByModel)
			idx[k] = i
			d, _ := materialDriverOf(driver)
			out.ByModel = append(out.ByModel, MeUsageMaterialsModel{Driver: driver, Model: model, Kind: m.Kind, Sub: d.Sub || driver == "html"})
		}
		if m.State == store.MaterialFailed {
			out.ByModel[i].Failed++
			continue
		}
		out.ByModel[i].Count++
		out.ByModel[i].CostUSD += m.CostUSD
		out.Count++
		out.CostUSD += m.CostUSD
	}
	for i, b := range out.ByModel {
		out.ByModel[i].Unpriced = !b.Sub && b.Count > 0 && b.CostUSD == 0
	}
	if out.Count == 0 && out.TodayImages == 0 && len(out.ByModel) == 0 {
		return nil, nil
	}
	return out, nil
}
