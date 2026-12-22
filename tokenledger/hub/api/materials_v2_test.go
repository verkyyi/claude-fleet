package api

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"io"
	"net/http"
	"regexp"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/matrender"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// ---- the check, on its own ----

func checkPack(t *testing.T, key string) materialPack {
	t.Helper()
	p, ok := materialPackOf(key)
	if !ok {
		t.Fatalf("no pack %s", key)
	}
	return p
}

func codes(is []materialIssue) string {
	var c []string
	for _, i := range is {
		c = append(c, i.Code+":"+i.Role)
	}
	return strings.Join(c, " ")
}

// The check is arithmetic on the measured layout: each rule fires on its own
// case and stays quiet on a clean one.
func TestMaterialCheck(t *testing.T) {
	p := checkPack(t, "tietu") // 1080×1440, title ≥ 64, text ≥ 30, margin 60, QR ≥ 240
	rc := func(x, y, w, h float64) matrender.Rect { return matrender.Rect{X: x, Y: y, W: w, H: h} }
	qr := matrender.Element{Role: "qr", Tag: "img", Rect: rc(780, 1140, 240, 240)}
	brand := matrender.Element{Role: "brand", Tag: "div", Rect: rc(80, 1320, 200, 40)}
	title := matrender.Text{Text: "大标题", Role: "title", FontSize: 96, Rect: rc(80, 100, 600, 110)}
	clean := matrender.Layout{Width: 1080, Height: 1440, Elements: []matrender.Element{qr, brand},
		Texts: []matrender.Text{title, {Text: "署名", Role: "brand", FontSize: 32, Rect: rc(80, 1320, 120, 40)}}}
	in := materialCheckIn{Pack: p, WantQR: true, NeedsTitle: true}
	if got := materialCheck(in, clean); len(got) != 0 {
		t.Fatalf("clean layout: %s", codes(got))
	}
	cases := []struct {
		name string
		edit func(l *matrender.Layout, in *materialCheckIn)
		want string
	}{
		{"title too small", func(l *matrender.Layout, _ *materialCheckIn) { l.Texts[0].FontSize = 48 }, "font_small:title"},
		{"body text too small", func(l *matrender.Layout, _ *materialCheckIn) {
			l.Texts = append(l.Texts, matrender.Text{Text: "小字", Role: "text", FontSize: 22, Rect: rc(80, 400, 100, 30)})
		}, "font_small:text"},
		{"cut by its box", func(l *matrender.Layout, _ *materialCheckIn) {
			c := rc(80, 100, 400, 110)
			l.Texts[0].Clip = &c
		}, "clipped:title"},
		{"off the canvas", func(l *matrender.Layout, _ *materialCheckIn) { l.Texts[0].Rect = rc(600, 100, 600, 110) }, "overflow:title"},
		{"in the margin", func(l *matrender.Layout, _ *materialCheckIn) { l.Texts[0].Rect = rc(20, 100, 600, 110) }, "safe_margin:title"},
		{"over the QR code", func(l *matrender.Layout, _ *materialCheckIn) {
			l.Texts = append(l.Texts, matrender.Text{Text: "扫码", Role: "cta", FontSize: 32, Rect: rc(700, 1200, 200, 40)})
		}, "overlap_qr:cta"},
		{"over the brand mark", func(l *matrender.Layout, _ *materialCheckIn) {
			l.Texts = append(l.Texts, matrender.Text{Text: "要点", Role: "text", FontSize: 32, Rect: rc(150, 1300, 300, 40)})
		}, "overlap_mark:text"},
		{"QR too small", func(l *matrender.Layout, _ *materialCheckIn) { l.Elements[0].Rect = rc(860, 1220, 160, 160) }, "qr_small:qr"},
		{"no QR", func(l *matrender.Layout, _ *materialCheckIn) { l.Elements = l.Elements[1:] }, "missing_qr:qr"},
		{"no title", func(l *matrender.Layout, _ *materialCheckIn) { l.Texts[0].Role = "text" }, "missing_title:title"},
		{"a number from nowhere", func(_ *matrender.Layout, in *materialCheckIn) { in.Strays = []string{"99"} }, "stray_number:"},
		{"a placeholder nobody knows", func(_ *matrender.Layout, in *materialCheckIn) { in.Unknown = []string{"fact:prices.9"} }, "unknown_placeholder:"},
	}
	for _, c := range cases {
		l := clean
		l.Texts = append([]matrender.Text(nil), clean.Texts...)
		l.Elements = append([]matrender.Element(nil), clean.Elements...)
		in2 := in
		c.edit(&l, &in2)
		got := codes(materialCheck(in2, l))
		if !strings.Contains(got, c.want) {
			t.Errorf("%s: got %q, want %s", c.name, got, c.want)
		}
	}
	// hidden text is not checked
	l := clean
	l.Texts = append(append([]matrender.Text(nil), clean.Texts...), matrender.Text{Text: "x", Role: "text", FontSize: 5, Hidden: true, Rect: rc(0, 0, 10, 10)})
	if got := materialCheck(in, l); len(got) != 0 {
		t.Fatalf("hidden text checked: %s", codes(got))
	}
}

// A model's answer becomes a fragment with nothing that runs or loads.
func TestMaterialSanitize(t *testing.T) {
	ans := "好的，这是设计：\n```html\n<!doctype html><html><head><style>.t{color:red}</style><script>alert(1)</script>" +
		`<link rel="stylesheet" href="https://x.test/a.css"></head><body>` +
		`<div data-role="canvas" onclick="steal()"><img src="https://evil.test/a.png"><img data-role="bg" src="{{asset:bg}}">` +
		`<img src="data:image/png;base64,AAAA"><svg><use href="#a"></use><a xlink:href="javascript:x()">x</a></svg>` +
		`<iframe src="https://x.test"></iframe><p data-role="price">{{fact:prices.1}}</p></div></body></html>` + "\n```\n说明文字"
	got, err := materialSanitize(ans)
	if err != nil {
		t.Fatal(err)
	}
	for _, bad := range []string{"<script", "alert", "<link", "onclick", "evil.test", "<iframe", "javascript:", "说明文字"} {
		if strings.Contains(got, bad) {
			t.Errorf("kept %q: %s", bad, got)
		}
	}
	for _, good := range []string{".t{color:red}", `src="{{asset:bg}}"`, "data:image/png;base64,AAAA", `href="#a"`, "{{fact:prices.1}}", `data-role="canvas"`} {
		if !strings.Contains(got, good) {
			t.Errorf("lost %q: %s", good, got)
		}
	}
	if _, err := materialSanitize("我做不了"); err == nil {
		t.Fatal("prose accepted as a design")
	}
	// the document: the facts filled and escaped, a policy that loads nothing
	doc := materialDocument(got, 1080, 1440, map[string]string{"fact:prices.1": "&lt;¥49&gt;", "asset:bg": "data:image/jpeg;base64,BB"})
	if !strings.Contains(doc, "default-src 'none'") || !strings.Contains(doc, "&lt;¥49&gt;") || !strings.Contains(doc, `src="data:image/jpeg;base64,BB"`) {
		t.Fatalf("document: %s", doc)
	}
	if u := materialUnknownPlaceholders(`{{fact:prices.1}} {{fact:cases.3}} {{brand}}`, map[string]string{"fact:prices.1": "x", "brand": "b"}); len(u) != 1 || u[0] != "fact:cases.3" {
		t.Fatalf("unknown = %v", u)
	}
	// the words a design shows: no style, no placeholder
	words := materialDesignText(`<style>.a{width:300px}</style><p>限时 {{fact:prices.1}} 立减 30</p>`)
	if strings.Contains(words, "300") || strings.Contains(words, "prices") || !strings.Contains(words, "30") {
		t.Fatalf("words = %q", words)
	}
	if s := materialStrayInDesign(`<p>立减 30 元，{{fact:prices.1}}</p>`, "基础版 ¥49 / 月\n新年"); len(s) != 1 || s[0] != "30" {
		t.Fatalf("strays = %v", s)
	}
}

func TestParseMaterialRevise(t *testing.T) {
	h, d, err := parseMaterialRevise("{\"change\":\"size\",\"reply\":\"改成方图\",\"pack\":\"moments\"}\n<div data-role=\"canvas\">x</div>")
	if err != nil || h.Change != "size" || h.Pack != "moments" || !strings.Contains(d, "canvas") {
		t.Fatalf("%+v %q %v", h, d, err)
	}
	if _, _, err := parseMaterialRevise(`<div>no head</div>`); err == nil {
		t.Fatal("no head accepted")
	}
	if _, _, err := parseMaterialRevise("{\"change\":\"magic\"}\n<div></div>"); err == nil {
		t.Fatal("unknown change accepted")
	}
}

// The image way's template fits the title by its length and keeps the QR
// code clear of it (the real layout is the renderer's; here the numbers).
func TestMaterialImageTemplate(t *testing.T) {
	p := checkPack(t, "mp")
	long := materialCopy{Title: "新年用活页一个链接把成果送到每一位客户手里不用再发文件", Subtitle: "谁看了都知道"}
	d := materialImageTemplate(p, long, "示例", false)
	for _, w := range []string{`data-role="title"`, `{{asset:bg}}`, `{{brand}}`, "font-size:40px"} {
		if !strings.Contains(d, w) {
			t.Errorf("mp template lacks %q: %s", w, d)
		}
	}
	if s := materialFitSize("短标题", 900, 120, 40, 2); s != 120 {
		t.Fatalf("a short title shrank to %d", s)
	}
	tq := materialImageTemplate(checkPack(t, "tietu"), materialCopy{Title: "标题"}, "", true)
	if !strings.Contains(tq, `data-role="qr"`) || !strings.Contains(tq, `{{asset:qr}}`) {
		t.Fatalf("tietu template has no QR code: %s", tq)
	}
}

// ---- the flow, with a model, a renderer and a vendor that are fakes ----

// materialsFakeModel answers each kind of call the v2 flow makes.
type materialsFakeModel struct {
	mu      sync.Mutex
	mode    string        // what the copy step chooses under 自动
	design  string        // the design step's answer
	revise  string        // the revision's answer
	fixed   string        // the fix round's answer
	gate    chan struct{} // non-nil: a revision waits on it
	systems []string
	users   []string
}

func (f *materialsFakeModel) install(h *harness) {
	h.srv.MaterialsText = func(_ context.Context, _, _, _, _, system, user string) (string, int64, int64, error) {
		f.mu.Lock()
		defer f.mu.Unlock()
		f.systems, f.users = append(f.systems, system), append(f.users, user)
		switch {
		case strings.Contains(system, "营销文案"):
			return `{"title":"新年用活页","subtitle":"一个链接送到","sections":{"caption":"一个链接送到。","points":"- 快"},"hashtags":["活页"],"image_prompt":"a calm desk, warm light","mode":"` + f.mode + `"}`, 100, 50, nil
		case strings.Contains(system, "在修一张"):
			return f.fixed, 300, 900, nil
		case strings.Contains(system, "按用户的话修改"):
			if g := f.gate; g != nil {
				f.mu.Unlock()
				<-g
				f.mu.Lock()
			}
			return f.revise, 300, 900, nil
		default:
			return f.design, 300, 900, nil
		}
	}
}

func (f *materialsFakeModel) count(word string) int {
	f.mu.Lock()
	defer f.mu.Unlock()
	n := 0
	for _, s := range f.systems {
		if strings.Contains(s, word) {
			n++
		}
	}
	return n
}

// materialsFakeRender lays a document out by a few marks: TOOSMALL sets the
// title at 20px, a qr image lands where a QR code should; it keeps every
// document it was given.
type materialsFakeRender struct {
	mu   sync.Mutex
	docs []string
	n    atomic.Int32
}

var fakeRenderRE = regexp.MustCompile(`data-role="qr"`)

func (f *materialsFakeRender) install(h *harness) {
	h.srv.MaterialsRender = func(_ context.Context, req matrender.Request) (matrender.Result, error) {
		f.n.Add(1)
		f.mu.Lock()
		f.docs = append(f.docs, req.HTML)
		f.mu.Unlock()
		lay := matrender.Layout{Width: req.Width, Height: req.Height}
		font := 96.0
		if strings.Contains(req.HTML, "TOOSMALL") {
			font = 20
		}
		lay.Texts = append(lay.Texts, matrender.Text{Text: "新年用活页", Role: "title", FontSize: font,
			Rect: matrender.Rect{X: 80, Y: 100, W: 500, H: 110}})
		if fakeRenderRE.MatchString(req.HTML) {
			lay.Elements = append(lay.Elements, matrender.Element{Role: "qr", Tag: "img",
				Rect: matrender.Rect{X: float64(req.Width) - 300, Y: float64(req.Height) - 300, W: 240, H: 240}})
		}
		png, _ := base64.StdEncoding.DecodeString(materialsTestPNG)
		return matrender.Result{PNG: png, Layout: lay}, nil
	}
}

func (f *materialsFakeRender) last() string {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.docs[len(f.docs)-1]
}

const fakeDesign = `<div data-role="canvas" style="position:relative;width:1080px;height:1440px"><h1 data-role="title">新年用活页</h1>` +
	`<p data-role="price">{{fact:prices.1}}</p><img data-role="qr" src="{{asset:qr}}"><span data-role="brand">{{brand}}</span></div>`

func materialsV2(t *testing.T) (*harness, *materialsVendors, *materialsFakeModel, *materialsFakeRender, *http.Cookie) {
	t.Helper()
	h := materialsHarness(t)
	materialsOpen(t, h)
	v := newMaterialsVendors(t, h)
	m := &materialsFakeModel{mode: "code", design: fakeDesign, fixed: fakeDesign}
	m.install(h)
	r := &materialsFakeRender{}
	r.install(h)
	return h, v, m, r, personCookie(pAlice, "alice")
}

func (v *materialsVendors) images() int {
	v.mu.Lock()
	defer v.mu.Unlock()
	return len(v.bodies["/or/images"])
}

func materialsPostJSON(t *testing.T, h *harness, c *http.Cookie, path, body string) (int, materialItem, string) {
	t.Helper()
	r := chatDo(t, h, "POST", path, c, materialsPost, body)
	raw, _ := io.ReadAll(r.Body)
	var it materialItem
	_ = json.Unmarshal(raw, &it)
	return r.StatusCode, it, string(raw)
}

// 纯代码: no image model, nothing off the image limit, the facts filled in
// by the hub, the QR code its own, the PNG the renderer made is the asset.
func TestMaterialsV2Code(t *testing.T) {
	h, v, m, r, alice := materialsV2(t)
	if err := h.srv.Store.SetFleetSetting(MaterialsDailyImagesKey, "0", time.Now()); err != nil {
		t.Fatal(err)
	}
	st, it, raw := materialsStart(t, h, alice, `{"pack":"tietu","product":"sample-a","topic":"新年活动","driver":"gpt-image","mode":"code"}`)
	if st != http.StatusAccepted || it.Mode != "code" || it.Thread != it.ID || it.Version != 1 {
		t.Fatalf("generate = %d %s", st, raw)
	}
	done := materialsWait(t, h, alice, it.ID)
	if done.State != store.MaterialDone || !done.Rendered || done.Images != 0 || len(done.Checks) != 0 || done.Bg != "" {
		t.Fatalf("finished = %+v", done)
	}
	if v.images() != 0 {
		t.Fatalf("纯代码 called the image model %d times", v.images())
	}
	doc := r.last()
	if !strings.Contains(doc, "基础版 ¥49 / 月") || strings.Contains(doc, "{{") || !strings.Contains(doc, "data:image/png;base64,") ||
		!strings.Contains(doc, "示例品牌") || !strings.Contains(doc, "default-src 'none'") {
		t.Fatalf("the rendered document: %s", doc)
	}
	if m.count("资深中文平面设计师，用 HTML") != 1 || m.count("在修一张") != 0 {
		t.Fatalf("calls: %v", m.systems)
	}
	// the design step was told the pack's rules and the facts as placeholders
	if u := m.users[1]; !strings.Contains(u, "{{fact:prices.1}} = 基础版 ¥49 / 月") {
		t.Fatalf("design prompt: %s", u)
	}
	if s := m.systems[1]; !strings.Contains(s, "title ≥ 64px") || !strings.Contains(s, "至少 240×240px") {
		t.Fatalf("design rules: %s", s)
	}
	a := chatDo(t, h, "GET", done.Asset, alice, nil, "")
	if a.StatusCode != 200 || a.Header.Get("Content-Type") != "image/png" {
		t.Fatalf("asset = %d %s", a.StatusCode, a.Header.Get("Content-Type"))
	}
	lim, _ := h.srv.materialsLimitOf(pAlice, store.MaterialImage, time.Now())
	if lim.Used != 0 {
		t.Fatalf("纯代码 counted %d images", lim.Used)
	}
	// 代码+图 with no image left today is refused up front
	st, _, raw = materialsStart(t, h, alice, `{"pack":"tietu","product":"sample-a","topic":"新年活动","driver":"gpt-image","mode":"mix"}`)
	if st != http.StatusTooManyRequests {
		t.Fatalf("mix over the limit = %d %s", st, raw)
	}
	// 自动 on such a day makes the design alone
	m.mode = "mix"
	st, it, raw = materialsStart(t, h, alice, `{"pack":"tietu","product":"sample-a","topic":"新年活动","driver":"gpt-image"}`)
	if st != http.StatusAccepted {
		t.Fatalf("auto over the limit = %d %s", st, raw)
	}
	done = materialsWait(t, h, alice, it.ID)
	if done.State != store.MaterialDone || done.Mode != "code" || v.images() != 0 || !strings.Contains(done.Reply, "额度") {
		t.Fatalf("auto, no image left = %+v", done)
	}
}

// The check finds something: the design goes back ONCE with the problems, the
// fixed design is rendered; still wrong after that, it is kept and the problems
// are shown — never a second fix round.
func TestMaterialsV2FixRound(t *testing.T) {
	h, _, m, r, alice := materialsV2(t)
	m.design = strings.Replace(fakeDesign, "<h1", "<h1 class=TOOSMALL", 1)
	_, it, _ := materialsStart(t, h, alice, `{"pack":"tietu","product":"sample-a","topic":"新年活动","driver":"gpt-image","mode":"code"}`)
	done := materialsWait(t, h, alice, it.ID)
	if done.State != store.MaterialDone || len(done.Checks) != 0 || m.count("在修一张") != 1 || r.n.Load() != 2 {
		t.Fatalf("fixed = %+v (fix calls %d, renders %d)", done, m.count("在修一张"), r.n.Load())
	}
	if u := m.users[len(m.users)-1]; !strings.Contains(u, "字号 20px，低于本场景下限 64px") {
		t.Fatalf("the fix round was not told the problem: %s", u)
	}
	// a fix that fixes nothing: kept, the problems shown
	m.fixed = m.design
	_, it, _ = materialsStart(t, h, alice, `{"pack":"tietu","product":"sample-a","topic":"新年活动","driver":"gpt-image","mode":"code"}`)
	done = materialsWait(t, h, alice, it.ID)
	if done.State != store.MaterialDone || len(done.Checks) != 1 || done.Checks[0].Code != "font_small" || m.count("在修一张") != 2 {
		t.Fatalf("unfixed = %+v", done)
	}
	// a number from outside the fact book is a problem too
	m.design, m.fixed = strings.Replace(fakeDesign, "{{fact:prices.1}}", "立减 300 元", 1), fakeDesign
	_, it, _ = materialsStart(t, h, alice, `{"pack":"tietu","product":"sample-a","topic":"新年活动","driver":"gpt-image","mode":"code"}`)
	done = materialsWait(t, h, alice, it.ID)
	if done.State != store.MaterialDone || len(done.Checks) != 0 || !strings.Contains(m.users[len(m.users)-1], "300") {
		t.Fatalf("stray number = %+v", done)
	}
}

// 代码+图, then a conversation: text changes re-render without the image
// model; a picture change calls it once; a size change moves the pack and keeps
// the picture; a step back reuses an earlier version; the thread lists them all.
func TestMaterialsV2Conversation(t *testing.T) {
	h, v, m, r, alice := materialsV2(t)
	m.design = strings.Replace(fakeDesign, "<h1", `<img data-role="bg" src="{{asset:bg}}"><h1`, 1)
	st, it, raw := materialsStart(t, h, alice, `{"pack":"tietu","product":"sample-a","topic":"新年活动","driver":"gpt-image","mode":"mix"}`)
	if st != http.StatusAccepted {
		t.Fatalf("generate = %d %s", st, raw)
	}
	v1 := materialsWait(t, h, alice, it.ID)
	if v1.State != store.MaterialDone || v1.Mode != "mix" || v1.Images != 1 || v1.Bg == "" || v.images() != 1 {
		t.Fatalf("v1 = %+v (images %d)", v1, v.images())
	}
	if !strings.Contains(r.last(), `src="data:image/jpeg;base64,`) {
		t.Fatalf("the picture was not inlined")
	}
	if a := chatDo(t, h, "GET", v1.Bg, alice, nil, ""); a.StatusCode != 200 || a.Header.Get("Content-Type") != "image/jpeg" {
		t.Fatalf("bg = %d %s", a.StatusCode, a.Header.Get("Content-Type"))
	}

	// a text change: no image model, the same picture
	m.revise = "{\"change\":\"text\",\"reply\":\"标题改短了\"}\n" + strings.Replace(m.design, "新年用活页", "新年快乐", 1)
	m.gate = make(chan struct{})
	st, it, raw = materialsPostJSON(t, h, alice, "/v1/materials/revise", `{"id":"`+v1.ID+`","message":"标题改成新年快乐"}`)
	if st != http.StatusAccepted || it.Version != 2 || it.Parent != v1.ID || it.Thread != v1.Thread {
		t.Fatalf("revise = %d %s", st, raw)
	}
	// one round at a time
	if st, _, _ := materialsPostJSON(t, h, alice, "/v1/materials/revise", `{"id":"`+v1.ID+`","message":"再改"}`); st != http.StatusConflict {
		t.Fatalf("a second round while one runs = %d", st)
	}
	close(m.gate)
	v2 := materialsWait(t, h, alice, it.ID)
	if v2.State != store.MaterialDone || v2.Change != "text" || v2.Reply != "标题改短了" || v2.Images != 0 || v.images() != 1 || v2.Bg == "" {
		t.Fatalf("v2 = %+v", v2)
	}
	if !strings.Contains(r.last(), "新年快乐") || !strings.Contains(m.users[len(m.users)-1], "标题改成新年快乐") {
		t.Fatalf("the revision did not carry the words")
	}

	// a picture change: the image model once, one more image today
	m.revise = "{\"change\":\"image\",\"reply\":\"换了张雪景\",\"image_prompt\":\"snowy city at dusk\"}\n" + m.design
	_, it, _ = materialsPostJSON(t, h, alice, "/v1/materials/revise", `{"id":"`+v2.ID+`","message":"换成雪景"}`)
	v3 := materialsWait(t, h, alice, it.ID)
	if v3.State != store.MaterialDone || v3.Change != "image" || v3.Images != 1 || v.images() != 2 {
		t.Fatalf("v3 = %+v", v3)
	}
	v.mu.Lock()
	prompt, _ := v.bodies["/or/images"][1]["prompt"].(string)
	v.mu.Unlock()
	if !strings.Contains(prompt, "snowy city at dusk") || !strings.Contains(prompt, "no text") {
		t.Fatalf("the new picture's prompt = %q", prompt)
	}

	// a size change: the pack moves, the picture stays — and the QR code stays
	// too, though 朋友圈 sets none of its own (production: 贴图号 v4 «改成朋友圈尺寸»
	// lost it, the reply said «二维码仍在右下角» and the check passed). The model
	// drops it here; the check must catch it and the one fix round put it back.
	square := strings.Replace(m.design, "1440px", "1080px", 1)
	m.revise = "{\"change\":\"size\",\"reply\":\"改成朋友圈方图，二维码仍在右下角\",\"pack\":\"moments\"}\n" +
		strings.Replace(square, `<img data-role="qr" src="{{asset:qr}}">`, "", 1)
	m.fixed = square
	_, it, _ = materialsPostJSON(t, h, alice, "/v1/materials/revise", `{"id":"`+v3.ID+`","message":"同一套改成朋友圈尺寸"}`)
	v4 := materialsWait(t, h, alice, it.ID)
	if v4.State != store.MaterialDone || v4.Change != "size" || v4.Pack != "moments" || v4.Width != 1080 || v4.Height != 1080 || v4.Images != 0 || v.images() != 2 {
		t.Fatalf("v4 = %+v", v4)
	}
	if m.count("可选场景：group=社群") != 3 {
		t.Fatalf("the revision was not told the packs")
	}
	if !strings.Contains(m.systems[len(m.systems)-2], "二维码：必须放") {
		t.Fatalf("the size change was not told to keep the QR code: %s", m.systems[len(m.systems)-2])
	}
	if n := m.count("在修一张"); n != 1 || !strings.Contains(m.users[len(m.users)-1], "缺二维码") {
		t.Fatalf("fix rounds = %d, last ask %.300s", n, m.users[len(m.users)-1])
	}
	if !strings.Contains(r.last(), `data-role="qr"`) || len(v4.Checks) != 0 {
		t.Fatalf("v4 kept without its QR code: checks %+v", v4.Checks)
	}
	if !strings.Contains(v4.Reply, "体检后自动修正：补回二维码") {
		t.Fatalf("v4 reply = %q", v4.Reply)
	}

	// the next round on the square keeps it as well (its base carries one)
	calls := len(m.systems)
	m.revise = "{\"change\":\"text\",\"reply\":\"副标题改短了\"}\n" + strings.Replace(square, `<img data-role="qr" src="{{asset:qr}}">`, "", 1)
	_, it, _ = materialsPostJSON(t, h, alice, "/v1/materials/revise", `{"id":"`+v4.ID+`","message":"副标题短一点"}`)
	v4b := materialsWait(t, h, alice, it.ID)
	if v4b.State != store.MaterialDone || m.count("在修一张") != 2 || len(m.systems) != calls+2 || !strings.Contains(r.last(), `data-role="qr"`) {
		t.Fatalf("v4b = %+v (fix rounds %d)", v4b, m.count("在修一张"))
	}
	m.fixed = ""

	// step back to v2: nothing called, v2's bytes
	calls, renders := len(m.systems), r.n.Load()
	st, v5, raw := materialsPostJSON(t, h, alice, "/v1/materials/revert", `{"id":"`+v2.ID+`"}`)
	if st != http.StatusOK || v5.Version != 6 || v5.Change != "revert" || v5.Pack != "tietu" || v5.State != store.MaterialDone || len(m.systems) != calls || r.n.Load() != renders {
		t.Fatalf("revert = %d %s", st, raw)
	}
	if a := chatDo(t, h, "GET", v5.Asset, alice, nil, ""); a.StatusCode != 200 {
		t.Fatalf("revert asset = %d", a.StatusCode)
	}

	// 换模型重出 on a v2 piece: a new version, the same design
	st, it, raw = materialsStart(t, h, alice, `{"from":"`+v5.ID+`","driver":"seedream"}`)
	if st != http.StatusAccepted || it.Version != 7 || it.Change != "redraw" {
		t.Fatalf("redraw = %d %s", st, raw)
	}
	v6 := materialsWait(t, h, alice, it.ID)
	if v6.State != store.MaterialDone || v6.Driver != "seedream" || v6.Images != 1 {
		t.Fatalf("v6 = %+v", v6)
	}

	// the thread: every version, oldest first
	tr := chatDo(t, h, "GET", "/v1/materials/thread/"+v1.Thread, alice, nil, "")
	var th struct {
		Items []materialItem `json:"items"`
	}
	_ = json.NewDecoder(tr.Body).Decode(&th)
	if len(th.Items) != 7 || th.Items[0].ID != v1.ID || th.Items[6].ID != v6.ID {
		t.Fatalf("thread = %+v", th.Items)
	}
	// only the image calls count: v1, v3, v6
	lim, _ := h.srv.materialsLimitOf(pAlice, store.MaterialImage, time.Now())
	if lim.Used != 3 {
		t.Fatalf("images counted = %d, want 3", lim.Used)
	}
	// the usage card: the design-only versions apart, on the text model
	use, err := h.srv.meUsageMaterials(pAlice, time.Now().Add(-time.Hour), time.Now())
	if err != nil || use == nil || use.TodayImages != 3 {
		t.Fatalf("usage = %+v %v", use, err)
	}
	html := false
	for _, b := range use.ByModel {
		html = html || (b.Driver == "html" && b.Sub)
	}
	if !html {
		t.Fatalf("usage by model = %+v", use.ByModel)
	}
	// someone else's thread is not there
	materialsOpenTo(t, h, pBob)
	if st, _, _ := materialsPostJSON(t, h, personCookie(pBob, "bob"), "/v1/materials/revise", `{"id":"`+v1.ID+`","message":"x"}`); st != http.StatusNotFound {
		t.Fatalf("bob revising alice's piece = %d", st)
	}
}

// A phase-1 piece cannot be revised; a revision that cannot draw today says so.
func TestMaterialsV2Refusals(t *testing.T) {
	h, _, m, _, alice := materialsV2(t)
	// a phase-1 row
	old := store.Material{ID: "mg_old", Principal: pAlice, OrgID: materialsTestOrg, Kind: store.MaterialImage, Pack: "moments",
		Product: "sample-a", Topic: "t", Driver: "gpt-image", State: store.MaterialRunning, Width: 1080, Height: 1080, Created: time.Now(), Images: 1}
	if err := h.srv.Store.AddMaterial(old); err != nil {
		t.Fatal(err)
	}
	old.State = store.MaterialDone
	_ = h.srv.Store.FinishMaterial(old, time.Now())
	if st, _, raw := materialsPostJSON(t, h, alice, "/v1/materials/revise", `{"id":"mg_old","message":"改"}`); st != http.StatusConflict || !strings.Contains(raw, "not_revisable") {
		t.Fatalf("revise a phase-1 piece = %d %s", st, raw)
	}
	if st, _, _ := materialsPostJSON(t, h, alice, "/v1/materials/revise", `{"id":"mg_old","message":""}`); st != http.StatusBadRequest {
		t.Fatalf("empty words = %d", st)
	}
	_, it, _ := materialsStart(t, h, alice, `{"pack":"tietu","product":"sample-a","topic":"新年活动","driver":"gpt-image","mode":"code"}`)
	v1 := materialsWait(t, h, alice, it.ID)
	if err := h.srv.Store.SetFleetSetting(MaterialsDailyImagesKey, "0", time.Now()); err != nil {
		t.Fatal(err)
	}
	m.revise = "{\"change\":\"image\",\"reply\":\"加了图\",\"image_prompt\":\"a desk\"}\n" + fakeDesign
	_, it, _ = materialsPostJSON(t, h, alice, "/v1/materials/revise", `{"id":"`+v1.ID+`","message":"加一张图"}`)
	got := materialsWait(t, h, alice, it.ID)
	if got.State != store.MaterialFailed || !strings.Contains(got.Error, "图片额度用完") || !strings.Contains(got.Error, "只能改字") {
		t.Fatalf("image change with no image left = %+v", got)
	}
	if st, _, _ := materialsStart(t, h, alice, `{"pack":"tietu","product":"sample-a","topic":"x","driver":"gpt-image","mode":"poster"}`); st != http.StatusBadRequest {
		t.Fatalf("unknown mode = %d", st)
	}
}

// A pack without a QR code of its own still holds a carried-over one to a
// scannable size, and a thread keeps its QR code across packs.
func TestMaterialQRCarried(t *testing.T) {
	moments, _ := materialPackOf("moments")
	tietu, _ := materialPackOf("tietu")
	mp, _ := materialPackOf("mp")
	if materialQRMin(tietu) != tietu.QRMin || materialQRMin(moments) != 237 || materialQRMin(mp) != 160 {
		t.Fatalf("qr min: tietu %d moments %d mp %d", materialQRMin(tietu), materialQRMin(moments), materialQRMin(mp))
	}
	link := materialProduct{URL: &materialFact{Value: "https://example.com/x"}}
	withQR := &store.Material{HTML: `<img data-role="qr" src="{{asset:qr}}">`}
	if materialWantQR(moments, link, nil) || !materialWantQR(moments, link, withQR) || !materialWantQR(tietu, link, nil) ||
		materialWantQR(tietu, materialProduct{}, withQR) || materialWantQR(moments, link, &store.Material{HTML: "<div></div>"}) {
		t.Fatal("materialWantQR")
	}
	lay := matrender.Layout{Width: 1080, Height: 1080,
		Elements: []matrender.Element{{Role: "qr", Tag: "img", Rect: matrender.Rect{X: 860, Y: 860, W: 160, H: 160}}},
		Texts:    []matrender.Text{{Text: "标题", Role: "title", FontSize: 80, Rect: matrender.Rect{X: 80, Y: 80, W: 400, H: 100}}}}
	got := materialCheck(materialCheckIn{Pack: moments, WantQR: true, NeedsTitle: true}, lay)
	if len(got) != 1 || got[0].Code != "qr_small" || !strings.Contains(got[0].Msg, "237px") {
		t.Fatalf("check = %+v", got)
	}
	lay.Elements = nil
	if got := materialCheck(materialCheckIn{Pack: moments, WantQR: true, NeedsTitle: true}, lay); len(got) != 1 || got[0].Code != "missing_qr" {
		t.Fatalf("check without the QR = %+v", got)
	}
	if r := materialFixedNote("改成方图", []materialIssue{{Code: "missing_qr"}, {Code: "font_small"}}, []materialIssue{{Code: "font_small"}}); r != "改成方图（体检后自动修正：补回二维码）" {
		t.Fatalf("note = %q", r)
	}
}
