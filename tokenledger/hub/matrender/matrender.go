// Package matrender is 物料台's renderer (docs/dev/MATERIALS.md «渲染服务»): one
// self-contained HTML document in, the PNG of exactly its canvas and where
// every text run and every marked element landed out.
//
// It drives a headless Chromium over CDP and holds it to three rules:
//
//   - no script: the page's JavaScript is switched off before the document is
//     loaded (Emulation.setScriptExecutionDisabled), so a model's HTML can
//     only lay out, never run;
//   - no network: the document is served from the renderer's own loopback
//     listener and every other request the page makes is failed
//     (Fetch.failRequest) — images come inline as data: URLs, fonts are the
//     ones installed in the image. The Deployment has no egress either;
//   - measured, not judged: the layout is read with DOMSnapshot (no page
//     script), every inline text box with its font size, its nearest marked
//     element (data-role) and the clip of its nearest overflow ancestor. What
//     counts as a problem is the hub's call (api/materials_check.go).
//
// `ccquota materials-render` serves it: POST /render, JSON in and out.
package matrender

import (
	"context"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/chromedp/cdproto/cdp"
	"github.com/chromedp/cdproto/domsnapshot"
	"github.com/chromedp/cdproto/emulation"
	"github.com/chromedp/cdproto/fetch"
	"github.com/chromedp/cdproto/network"
	"github.com/chromedp/cdproto/page"
	"github.com/chromedp/chromedp"
)

// Limits on one request.
const (
	MaxHTML   = 24 << 20 // the document with its inline images
	MaxEdge   = 4096     // a canvas edge, in pixels
	RenderMax = 45 * time.Second
)

// Request is one render: the whole document, the canvas size in CSS pixels
// (= output pixels: the device scale factor is 1).
type Request struct {
	HTML   string `json:"html"`
	Width  int    `json:"width"`
	Height int    `json:"height"`
}

// Rect is a box in canvas pixels.
type Rect struct {
	X float64 `json:"x"`
	Y float64 `json:"y"`
	W float64 `json:"w"`
	H float64 `json:"h"`
}

// Right and Bottom are the box's far edges.
func (r Rect) Right() float64  { return r.X + r.W }
func (r Rect) Bottom() float64 { return r.Y + r.H }

// Element is one element the document marked with data-role.
type Element struct {
	Role   string `json:"role"`
	Tag    string `json:"tag"`
	Rect   Rect   `json:"rect"`
	Hidden bool   `json:"hidden,omitempty"`
}

// Text is one inline text box (one line of one text node).
type Text struct {
	Text     string  `json:"text"`
	Rect     Rect    `json:"rect"`
	Role     string  `json:"role"` // the nearest data-role around it; "" = none
	FontSize float64 `json:"font_size"`
	// Clip: the box of the nearest ancestor whose overflow is not visible —
	// what the text is cut to; nil = nothing but the canvas
	Clip   *Rect `json:"clip,omitempty"`
	Hidden bool  `json:"hidden,omitempty"` // visibility:hidden or an ancestor at opacity 0
}

// Layout is where everything landed.
type Layout struct {
	Width    int       `json:"width"`
	Height   int       `json:"height"`
	Elements []Element `json:"elements"`
	Texts    []Text    `json:"texts"`
}

// Result is a render's answer.
type Result struct {
	PNG    []byte `json:"png"` // base64 in JSON
	Layout Layout `json:"layout"`
	Millis int64  `json:"ms"`
}

// Renderer owns one Chromium; renders share it, a few at a time.
type Renderer struct {
	ExecPath string // the browser; "" = chromedp's search
	Slots    int    // renders at once (default 2)

	mu      sync.Mutex
	alloc   context.Context
	stop    context.CancelFunc
	browser context.Context
	sem     chan struct{}
	docs    sync.Map // token → document
	addr    string   // the loopback listener the documents are served from
}

// Flags are the browser's: headless, no GPU, no sandbox (the container is
// the sandbox: non-root, no capability, read-only, no egress), no network
// beyond loopback, sRGB, no scrollbars.
func (r *Renderer) flags() []chromedp.ExecAllocatorOption {
	opts := []chromedp.ExecAllocatorOption{
		chromedp.NoFirstRun, chromedp.NoDefaultBrowserCheck, chromedp.Headless,
		chromedp.DisableGPU, chromedp.NoSandbox,
		chromedp.Flag("disable-dev-shm-usage", true),
		chromedp.Flag("disable-background-networking", true),
		chromedp.Flag("disable-component-update", true),
		chromedp.Flag("disable-default-apps", true),
		chromedp.Flag("disable-extensions", true),
		chromedp.Flag("disable-sync", true),
		chromedp.Flag("metrics-recording-only", true),
		chromedp.Flag("mute-audio", true),
		chromedp.Flag("hide-scrollbars", true),
		chromedp.Flag("force-color-profile", "srgb"),
		chromedp.Flag("font-render-hinting", "none"),
		// every name resolves to nothing: the document comes from 127.0.0.1
		chromedp.Flag("host-resolver-rules", "MAP * ~NOTFOUND , EXCLUDE 127.0.0.1"),
		chromedp.Flag("lang", "zh-CN"),
	}
	if r.ExecPath != "" {
		opts = append(opts, chromedp.ExecPath(r.ExecPath))
	}
	return opts
}

// Start launches the browser and the loopback document server.
func (r *Renderer) Start() error {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.Slots <= 0 {
		r.Slots = 2
	}
	if r.sem == nil {
		r.sem = make(chan struct{}, r.Slots)
	}
	if r.addr == "" {
		ln, err := net.Listen("tcp", "127.0.0.1:0")
		if err != nil {
			return err
		}
		r.addr = ln.Addr().String()
		go func() { _ = http.Serve(ln, http.HandlerFunc(r.serveDoc)) }()
	}
	return r.launchLocked()
}

func (r *Renderer) launchLocked() error {
	if r.stop != nil {
		r.stop()
	}
	alloc, stopAlloc := chromedp.NewExecAllocator(context.Background(), r.flags()...)
	browser, stopBrowser := chromedp.NewContext(alloc)
	if err := chromedp.Do(browser); err != nil {
		stopBrowser()
		stopAlloc()
		r.stop = nil
		return fmt.Errorf("start the browser: %w", err)
	}
	r.alloc, r.browser = alloc, browser
	r.stop = func() { stopBrowser(); stopAlloc() }
	return nil
}

// Close stops the browser.
func (r *Renderer) Close() {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.stop != nil {
		r.stop()
		r.stop = nil
	}
}

// serveDoc hands the browser the one document a token names, once.
func (r *Renderer) serveDoc(w http.ResponseWriter, q *http.Request) {
	tok := strings.TrimPrefix(q.URL.Path, "/doc/")
	v, ok := r.docs.Load(tok)
	if !ok {
		http.NotFound(w, q)
		return
	}
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	w.Header().Set("Cache-Control", "no-store")
	_, _ = io.WriteString(w, v.(string))
}

// Render renders one document.
func (r *Renderer) Render(ctx context.Context, req Request) (Result, error) {
	if req.Width <= 0 || req.Height <= 0 || req.Width > MaxEdge || req.Height > MaxEdge {
		return Result{}, fmt.Errorf("canvas %dx%d: each edge 1–%d px", req.Width, req.Height, MaxEdge)
	}
	if req.HTML == "" || len(req.HTML) > MaxHTML {
		return Result{}, fmt.Errorf("the document is empty or over %d MB", MaxHTML>>20)
	}
	select {
	case r.sem <- struct{}{}:
	case <-ctx.Done():
		return Result{}, ctx.Err()
	}
	defer func() { <-r.sem }()
	res, err := r.render(ctx, req)
	if err != nil && r.browserGone() {
		// the browser died under us: one fresh start, one more try
		r.mu.Lock()
		lerr := r.launchLocked()
		r.mu.Unlock()
		if lerr != nil {
			return Result{}, lerr
		}
		res, err = r.render(ctx, req)
	}
	return res, err
}

func (r *Renderer) browserGone() bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.browser == nil || r.browser.Err() != nil
}

func (r *Renderer) render(ctx context.Context, req Request) (Result, error) {
	start := time.Now()
	r.mu.Lock()
	browser := r.browser
	r.mu.Unlock()
	if browser == nil {
		return Result{}, errors.New("the browser is not running")
	}
	tab, closeTab := chromedp.NewContext(browser)
	defer closeTab()
	tab, cancel := context.WithTimeout(tab, RenderMax)
	defer cancel()
	stopWatch := context.AfterFunc(ctx, cancel)
	defer stopWatch()

	var tb [16]byte
	_, _ = rand.Read(tb[:])
	tok := hex.EncodeToString(tb[:])
	r.docs.Store(tok, req.HTML)
	defer r.docs.Delete(tok)
	docURL := "http://" + r.addr + "/doc/" + tok

	// every request but the document itself fails: no network, no file
	paused := chromedp.Events(tab, fetch.RequestPaused)
	go func() {
		for e, err := range paused {
			if err != nil {
				return
			}
			_ = chromedp.Do(tab, chromedp.Func(func(c context.Context, t *chromedp.Target) error {
				if e.Request != nil && e.Request.URL == docURL {
					_, err := cdp.Call(c, t, fetch.ContinueRequest, fetch.ContinueRequestParams{RequestID: e.RequestID})
					return err
				}
				_, err := cdp.Call(c, t, fetch.FailRequest, fetch.FailRequestParams{RequestID: e.RequestID, ErrorReason: network.ErrorReasonBlockedByClient})
				return err
			}))
		}
	}()

	var png []byte
	var snap []*domsnapshot.DocumentSnapshot
	var strs []string
	yes := true
	err := chromedp.Do(tab,
		chromedp.Func(func(c context.Context, t *chromedp.Target) error {
			if _, err := cdp.Call(c, t, fetch.Enable, fetch.EnableParams{Patterns: []*fetch.RequestPattern{{URLPattern: "*"}}}); err != nil {
				return err
			}
			if _, err := cdp.Call(c, t, emulation.SetScriptExecutionDisabled, emulation.SetScriptExecutionDisabledParams{Value: true}); err != nil {
				return err
			}
			_, err := cdp.Call(c, t, emulation.SetDeviceMetricsOverride, emulation.SetDeviceMetricsOverrideParams{
				Width: int64(req.Width), Height: int64(req.Height), DeviceScaleFactor: 1})
			return err
		}),
		chromedp.Navigate(docURL),
		chromedp.Func(func(c context.Context, t *chromedp.Target) error {
			res, err := cdp.Call(c, t, domsnapshot.CaptureSnapshot, domsnapshot.CaptureSnapshotParams{
				ComputedStyles:  []string{"font-size", "overflow-x", "overflow-y", "visibility", "opacity", "display"},
				IncludeDOMRects: &yes})
			if err != nil {
				return err
			}
			snap, strs = res.Documents, res.Strings
			shot, err := cdp.Call(c, t, page.CaptureScreenshot, page.CaptureScreenshotParams{Format: page.CaptureScreenshotFormatPng,
				Clip: &page.Viewport{X: 0, Y: 0, Width: float64(req.Width), Height: float64(req.Height), Scale: 1}})
			if err != nil {
				return err
			}
			png = shot.Data
			return nil
		}),
	)
	if err != nil {
		return Result{}, fmt.Errorf("render: %w", err)
	}
	if len(snap) == 0 {
		return Result{}, errors.New("render: the snapshot has no document")
	}
	lay := Measure(snap[0], strs)
	lay.Width, lay.Height = req.Width, req.Height
	return Result{PNG: png, Layout: lay, Millis: time.Since(start).Milliseconds()}, nil
}

// Measure reads a DOMSnapshot into a Layout: each element marked data-role,
// each inline text box with what it sits in.
func Measure(doc *domsnapshot.DocumentSnapshot, strs []string) Layout {
	str := func(i int64) string {
		if i < 0 || int(i) >= len(strs) {
			return ""
		}
		return strs[i]
	}
	n := doc.Nodes
	if n == nil || doc.Layout == nil {
		return Layout{}
	}
	nodes := len(n.ParentIndex)
	attr := func(i int, name string) (string, bool) {
		if i >= len(n.Attributes) {
			return "", false
		}
		a := n.Attributes[i]
		for k := 0; k+1 < len(a); k += 2 {
			if str(a[k]) == name {
				return str(a[k+1]), true
			}
		}
		return "", false
	}
	// node → its layout row; a layout row's style values in the asked order
	layoutOf := make(map[int]int, len(doc.Layout.NodeIndex))
	for li, ni := range doc.Layout.NodeIndex {
		layoutOf[int(ni)] = li
	}
	style := func(ni int, k int) (string, bool) {
		li, ok := layoutOf[ni]
		if !ok || li >= len(doc.Layout.Styles) {
			return "", false
		}
		st := doc.Layout.Styles[li]
		if k >= len(st) {
			return "", false
		}
		return str(st[k]), true
	}
	const (
		sFont = iota
		sOverX
		sOverY
		sVis
		sOpacity
		sDisplay
	)
	rect := func(li int) Rect {
		if li >= len(doc.Layout.Bounds) {
			return Rect{}
		}
		b := doc.Layout.Bounds[li]
		if len(b) < 4 {
			return Rect{}
		}
		return Rect{X: b[0], Y: b[1], W: b[2], H: b[3]}
	}
	parent := func(i int) int {
		if i < 0 || i >= nodes {
			return -1
		}
		return int(n.ParentIndex[i])
	}
	// what each node sits in, walked up once per node and kept
	type ctxInfo struct {
		role   string
		clip   *Rect
		hidden bool
		font   float64
	}
	memo := make(map[int]*ctxInfo, nodes)
	var info func(i int) *ctxInfo
	info = func(i int) *ctxInfo {
		if i < 0 {
			return &ctxInfo{}
		}
		if c, ok := memo[i]; ok {
			return c
		}
		up := info(parent(i))
		c := &ctxInfo{role: up.role, clip: up.clip, hidden: up.hidden, font: up.font}
		if n.NodeType[i] == 1 {
			if v, ok := attr(i, "data-role"); ok && strings.TrimSpace(v) != "" {
				c.role = strings.TrimSpace(v)
			}
			if v, ok := style(i, sFont); ok {
				if f, err := strconv.ParseFloat(strings.TrimSuffix(v, "px"), 64); err == nil {
					c.font = f
				}
			}
			if v, _ := style(i, sOpacity); v == "0" {
				c.hidden = true
			}
			if v, _ := style(i, sVis); v == "hidden" || v == "collapse" {
				c.hidden = true
			} else if v == "visible" && !up.hidden {
				c.hidden = false
			}
			if v, _ := style(i, sDisplay); v == "none" {
				c.hidden = true
			}
			ox, _ := style(i, sOverX)
			oy, _ := style(i, sOverY)
			if (ox != "" && ox != "visible") || (oy != "" && oy != "visible") {
				if li, ok := layoutOf[i]; ok {
					r := rect(li)
					if c.clip != nil {
						r = intersect(r, *c.clip)
					}
					c.clip = &r
				}
			}
		}
		memo[i] = c
		return c
	}
	var lay Layout
	for i := 0; i < nodes; i++ {
		if n.NodeType[i] != 1 {
			continue
		}
		role, ok := attr(i, "data-role")
		if !ok || strings.TrimSpace(role) == "" {
			continue
		}
		li, ok := layoutOf[i]
		if !ok {
			continue // not laid out (display:none)
		}
		lay.Elements = append(lay.Elements, Element{Role: strings.TrimSpace(role), Tag: strings.ToLower(str(int64(n.NodeName[i]))),
			Rect: rect(li), Hidden: info(i).hidden})
	}
	if tbx := doc.TextBoxes; tbx != nil {
		for k, li := range tbx.LayoutIndex {
			if int(li) >= len(doc.Layout.NodeIndex) || k >= len(tbx.Bounds) {
				continue
			}
			ni := int(doc.Layout.NodeIndex[li])
			full := ""
			if int(li) < len(doc.Layout.Text) {
				full = str(int64(doc.Layout.Text[li]))
			}
			text := full
			if k < len(tbx.Start) && k < len(tbx.Length) {
				text = utf16Slice(full, int(tbx.Start[k]), int(tbx.Length[k]))
			}
			if strings.TrimSpace(text) == "" {
				continue
			}
			b := tbx.Bounds[k]
			if len(b) < 4 {
				continue
			}
			c := info(ni)
			font := c.font
			if v, ok := style(ni, sFont); ok {
				if f, err := strconv.ParseFloat(strings.TrimSuffix(v, "px"), 64); err == nil {
					font = f
				}
			}
			lay.Texts = append(lay.Texts, Text{Text: text, Rect: Rect{X: b[0], Y: b[1], W: b[2], H: b[3]},
				Role: c.role, FontSize: font, Clip: c.clip, Hidden: c.hidden})
		}
	}
	return lay
}

func intersect(a, b Rect) Rect {
	x0, y0 := maxf(a.X, b.X), maxf(a.Y, b.Y)
	x1, y1 := minf(a.Right(), b.Right()), minf(a.Bottom(), b.Bottom())
	if x1 < x0 {
		x1 = x0
	}
	if y1 < y0 {
		y1 = y0
	}
	return Rect{X: x0, Y: y0, W: x1 - x0, H: y1 - y0}
}

func maxf(a, b float64) float64 {
	if a > b {
		return a
	}
	return b
}

func minf(a, b float64) float64 {
	if a < b {
		return a
	}
	return b
}

// utf16Slice cuts s by UTF-16 code units, as a text box's start and length count.
func utf16Slice(s string, start, length int) string {
	var b strings.Builder
	u := 0
	for _, r := range s {
		w := 1
		if r >= 0x10000 {
			w = 2
		}
		if u >= start && u < start+length {
			b.WriteRune(r)
		}
		u += w
		if u >= start+length {
			break
		}
	}
	return b.String()
}

// Token is the bearer the hub sends: HMAC-SHA256 of a fixed label under the
// shared secret, so the secret itself never travels. "" secret = "".
func Token(secret string) string {
	if secret == "" {
		return ""
	}
	m := hmac.New(sha256.New, []byte(secret))
	m.Write([]byte("materials-render/v1"))
	return hex.EncodeToString(m.Sum(nil))
}

// Handler serves POST /render (and GET /healthz). secret "" = no bearer asked
// (the NetworkPolicy alone keeps it to the hub).
func Handler(r *Renderer, secret string) http.Handler {
	want := Token(secret)
	mux := http.NewServeMux()
	mux.HandleFunc("/healthz", func(w http.ResponseWriter, q *http.Request) {
		if r.browserGone() {
			http.Error(w, "browser down", http.StatusServiceUnavailable)
			return
		}
		_, _ = io.WriteString(w, "ok\n")
	})
	mux.HandleFunc("/render", func(w http.ResponseWriter, q *http.Request) {
		if q.Method != http.MethodPost {
			w.Header().Set("Allow", "POST")
			http.Error(w, "POST only", http.StatusMethodNotAllowed)
			return
		}
		if want != "" && !hmac.Equal([]byte(strings.TrimPrefix(q.Header.Get("Authorization"), "Bearer ")), []byte(want)) {
			http.Error(w, "unauthorized", http.StatusUnauthorized)
			return
		}
		var req Request
		if err := json.NewDecoder(io.LimitReader(q.Body, MaxHTML+4096)).Decode(&req); err != nil {
			http.Error(w, "body is {html, width, height}", http.StatusBadRequest)
			return
		}
		res, err := r.Render(q.Context(), req)
		if err != nil {
			log.Printf("materials-render: %v", err)
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(http.StatusUnprocessableEntity)
			_ = json.NewEncoder(w).Encode(map[string]string{"error": err.Error()})
			return
		}
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(res)
	})
	return mux
}
