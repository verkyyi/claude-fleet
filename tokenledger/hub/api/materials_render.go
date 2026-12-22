package api

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"

	"golang.org/x/net/html"
	"golang.org/x/net/html/atom"
	"rsc.io/qr"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/matrender"
)

// 物料台 phase 2's rendering (docs/dev/MATERIALS.md «二期»): a piece is a
// design — HTML/CSS (inline SVG allowed) a model wrote — set over an optional
// textless picture and rendered on the hub's own renderer (matrender, the
// materials-render Deployment) to the PNG the page shows and the person
// downloads: one picture, the same in both places.
//
// The design never carries a business number or a picture of its own: it
// names them — {{fact:prices.1}}, {{asset:bg}}, {{asset:qr}}, {{brand}} — and
// the hub fills them in from the fact book, the piece's picture, a QR code of
// the product's link, just before rendering (materialDocument). What lands
// where is measured, not judged: the renderer reports every text run and
// every marked element, and materialCheck holds them to the pack's rules
// (sizes, the safe margin, nothing over the QR code or the brand mark, no cut
// text, no number from outside the fact book).

const (
	MaterialsRenderURLKey    = "fleet.materials.render_url"
	MaterialsRenderSecretEnv = "CCQUOTA_MATERIALS_RENDER_SECRET"

	materialsRenderWait = 90 * time.Second
	materialsHTMLMax    = 64 << 10 // a design, without its pictures
)

func init() {
	hubSettings[MaterialsRenderURLKey] = hubSetting{def: "http://materials-render:8790",
		help: "物料台: the renderer (ccquota materials-render, deploy/k8s/base/materials-render.yaml) phase 2's ways render on; off = no renderer: a piece is made the phase-1 way (an image composed on the page) and cannot be revised",
		check: func(_ *Server, v string) (string, string) {
			v = strings.TrimRight(strings.TrimSpace(v), "/")
			if v != "" && v != "off" && !strings.HasPrefix(v, "http://") && !strings.HasPrefix(v, "https://") {
				return "", MaterialsRenderURLKey + " is an http(s) URL, or off"
			}
			return v, ""
		}}
}

// materialsRenderReady: can this hub render a design.
func (s *Server) materialsRenderReady() bool {
	if s.MaterialsRender != nil {
		return true
	}
	v := strings.TrimSpace(s.setting(MaterialsRenderURLKey))
	return v != "" && v != "off"
}

// materialsRenderCall renders one whole document on the renderer.
func (s *Server) materialsRenderCall(ctx context.Context, doc string, w, h int) (matrender.Result, error) {
	if s.MaterialsRender != nil {
		return s.MaterialsRender(ctx, matrender.Request{HTML: doc, Width: w, Height: h})
	}
	base := strings.TrimRight(strings.TrimSpace(s.setting(MaterialsRenderURLKey)), "/")
	if base == "" || base == "off" {
		return matrender.Result{}, fmt.Errorf("渲染服务没有配置（%s）", MaterialsRenderURLKey)
	}
	body, _ := json.Marshal(matrender.Request{HTML: doc, Width: w, Height: h})
	ctx, cancel := context.WithTimeout(ctx, materialsRenderWait)
	defer cancel()
	rq, err := http.NewRequestWithContext(ctx, http.MethodPost, base+"/render", bytes.NewReader(body))
	if err != nil {
		return matrender.Result{}, err
	}
	rq.Header.Set("Content-Type", "application/json")
	if tok := matrender.Token(s.materialsSecret(MaterialsRenderSecretEnv)); tok != "" {
		rq.Header.Set("Authorization", "Bearer "+tok)
	}
	resp, err := (&http.Client{Timeout: materialsRenderWait}).Do(rq)
	if err != nil {
		return matrender.Result{}, fmt.Errorf("渲染服务不通：%s", materialNetWhy(err))
	}
	defer resp.Body.Close()
	b, err := io.ReadAll(io.LimitReader(resp.Body, 64<<20))
	if err != nil {
		return matrender.Result{}, fmt.Errorf("渲染服务的回答读不全")
	}
	if resp.StatusCode != http.StatusOK {
		var e struct {
			Error string `json:"error"`
		}
		_ = json.Unmarshal(b, &e)
		if e.Error == "" {
			e.Error = clip(strings.TrimSpace(string(b)), 200)
		}
		return matrender.Result{}, fmt.Errorf("渲染服务 %d：%s", resp.StatusCode, e.Error)
	}
	var res matrender.Result
	if err := json.Unmarshal(b, &res); err != nil || len(res.PNG) == 0 {
		return matrender.Result{}, fmt.Errorf("渲染服务没有回图")
	}
	return res, nil
}

// materialFonts are the families the renderer's image carries (tokenledger/
// Dockerfile): 阿里巴巴普惠体 3.0, 思源黑体 (Noto Sans CJK SC), 思源宋体 (Noto
// Serif CJK SC). The design prompt names them; the document falls back on them.
const materialFonts = `"Alibaba PuHuiTi 3.0", "Noto Sans CJK SC", "Noto Serif CJK SC", "PingFang SC", sans-serif`

// materialDocument is the whole document the renderer gets: the design,
// cleaned (materialSanitize), its placeholders filled, a page exactly the
// canvas, and a policy that lets nothing load but inline pictures.
func materialDocument(design string, w, h int, fill map[string]string) string {
	body := materialFill(design, fill)
	return `<!doctype html><html lang="zh-CN"><head><meta charset="utf-8">` +
		`<meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src data:; style-src 'unsafe-inline'; font-src data:">` +
		`<style>html,body{margin:0;padding:0;width:` + strconv.Itoa(w) + `px;height:` + strconv.Itoa(h) + `px;overflow:hidden;background:#fff}` +
		`*{box-sizing:border-box}body{font-family:` + materialFonts + `;-webkit-font-smoothing:antialiased;text-rendering:geometricPrecision}` +
		`img[data-role=qr]{image-rendering:pixelated}</style></head><body>` + body + `</body></html>`
}

var materialPlaceholderRE = regexp.MustCompile(`\{\{\s*([a-z_]+(?::[a-z_]+(?:\.[0-9]+)?)?)\s*\}\}`)

// materialFill puts each placeholder's value in; one the hub does not know is
// left as written (the check names it).
func materialFill(design string, fill map[string]string) string {
	return materialPlaceholderRE.ReplaceAllStringFunc(design, func(m string) string {
		k := materialPlaceholderRE.FindStringSubmatch(m)[1]
		if v, ok := fill[k]; ok {
			return v
		}
		return m
	})
}

// materialUnknownPlaceholders lists the placeholders the design uses that
// the fill does not hold.
func materialUnknownPlaceholders(design string, fill map[string]string) []string {
	var out []string
	seen := map[string]bool{}
	for _, m := range materialPlaceholderRE.FindAllStringSubmatch(design, -1) {
		if _, ok := fill[m[1]]; !ok && !seen[m[1]] {
			seen[m[1]] = true
			out = append(out, m[1])
		}
	}
	return out
}

// materialFactFill is every fact a design may name, HTML-escaped:
// positioning · url · selling_points.N · prices.N · cases.N (from 1), and brand.
func materialFactFill(brand string, prod materialProduct) map[string]string {
	f := map[string]string{"brand": html.EscapeString(brand), "product": html.EscapeString(prod.Name)}
	if prod.Positioning != nil {
		f["fact:positioning"] = html.EscapeString(prod.Positioning.Value)
	}
	if prod.URL != nil {
		f["fact:url"] = html.EscapeString(prod.URL.Value)
	}
	for kind, list := range map[string][]materialFact{"selling_points": prod.SellingPoints, "prices": prod.Prices, "cases": prod.Cases} {
		for i, v := range list {
			f["fact:"+kind+"."+strconv.Itoa(i+1)] = html.EscapeString(v.Value)
		}
	}
	return f
}

// materialFactKeys is the fact list the design prompt gives: each
// placeholder and its value, in a stable order.
func materialFactKeys(prod materialProduct) string {
	f := materialFactFill("", prod)
	keys := make([]string, 0, len(f))
	for k := range f {
		if strings.HasPrefix(k, "fact:") {
			keys = append(keys, k)
		}
	}
	sort.Strings(keys)
	var b strings.Builder
	for _, k := range keys {
		fmt.Fprintf(&b, "- {{%s}} = %s\n", k, html.UnescapeString(f[k]))
	}
	return b.String()
}

// materialQR is the product link as a QR code, a data: URL (PNG, its quiet
// zone included).
func materialQR(link string) (string, error) {
	c, err := qr.Encode(link, qr.M)
	if err != nil {
		return "", err
	}
	c.Scale = 8
	return "data:image/png;base64," + base64.StdEncoding.EncodeToString(c.PNG()), nil
}

// materialDropTags are elements a design may not carry: script, anything
// that embeds, loads or submits.
var materialDropTags = map[atom.Atom]bool{atom.Script: true, atom.Noscript: true, atom.Iframe: true, atom.Frame: true,
	atom.Frameset: true, atom.Object: true, atom.Embed: true, atom.Link: true, atom.Meta: true, atom.Base: true,
	atom.Form: true, atom.Input: true, atom.Button: true, atom.Textarea: true, atom.Select: true, atom.Video: true,
	atom.Audio: true, atom.Source: true, atom.Track: true, atom.Template: true, atom.Title: true}

// materialSanitize turns what a model answered into a design fragment: the
// HTML out of any fence or prose, a whole document cut down to its styles
// and body, no script or loading element, no event attribute, no link but a
// data: picture or a placeholder.
func materialSanitize(answer string) (string, error) {
	t := strings.TrimSpace(answer)
	if i := strings.Index(t, "```"); i >= 0 {
		rest := t[i+3:]
		if nl := strings.IndexByte(rest, '\n'); nl >= 0 {
			rest = rest[nl+1:]
		}
		if j := strings.Index(rest, "```"); j >= 0 {
			rest = rest[:j]
		}
		t = rest
	}
	i, j := strings.Index(t, "<"), strings.LastIndex(t, ">")
	if i < 0 || j <= i {
		return "", fmt.Errorf("the design is not HTML")
	}
	t = t[i : j+1]
	if len(t) > materialsHTMLMax {
		return "", fmt.Errorf("the design is over %d KB", materialsHTMLMax>>10)
	}
	doc, err := html.Parse(strings.NewReader(t))
	if err != nil {
		return "", fmt.Errorf("the design does not parse: %v", err)
	}
	var head, body *html.Node
	var find func(n *html.Node)
	find = func(n *html.Node) {
		if n.Type == html.ElementNode && n.DataAtom == atom.Head && head == nil {
			head = n
		}
		if n.Type == html.ElementNode && n.DataAtom == atom.Body && body == nil {
			body = n
		}
		for c := n.FirstChild; c != nil; c = c.NextSibling {
			find(c)
		}
	}
	find(doc)
	if body == nil {
		return "", fmt.Errorf("the design has no body")
	}
	var clean func(n *html.Node)
	clean = func(n *html.Node) {
		for c := n.FirstChild; c != nil; {
			next := c.NextSibling
			switch {
			case c.Type == html.CommentNode:
				n.RemoveChild(c)
			case c.Type == html.ElementNode && (materialDropTags[c.DataAtom] || strings.EqualFold(c.Data, "foreignobject")):
				n.RemoveChild(c)
			case c.Type == html.ElementNode:
				keep := c.Attr[:0]
				for _, a := range c.Attr {
					k := strings.ToLower(a.Key)
					v := strings.TrimSpace(a.Val)
					if strings.HasPrefix(k, "on") || k == "srcset" || k == "formaction" || k == "action" || k == "ping" {
						continue
					}
					if k == "src" || k == "href" || k == "xlink:href" || k == "poster" || k == "data" || a.Namespace == "xlink" {
						lv := strings.ToLower(v)
						if !strings.HasPrefix(lv, "data:image/") && !materialPlaceholderRE.MatchString(v) && !strings.HasPrefix(v, "#") {
							continue
						}
					}
					keep = append(keep, a)
				}
				c.Attr = keep
				clean(c)
			}
			c = next
		}
	}
	var b strings.Builder
	if head != nil {
		clean(head)
		for c := head.FirstChild; c != nil; c = c.NextSibling {
			if c.Type == html.ElementNode && c.DataAtom == atom.Style {
				_ = html.Render(&b, c)
			}
		}
	}
	clean(body)
	for c := body.FirstChild; c != nil; c = c.NextSibling {
		_ = html.Render(&b, c)
	}
	out := strings.TrimSpace(b.String())
	if out == "" {
		return "", fmt.Errorf("the design is empty")
	}
	return out, nil
}

// materialDesignText is every word a design shows (style and the
// placeholders left out) — what the number check reads.
func materialDesignText(design string) string {
	nodes, err := html.ParseFragment(strings.NewReader(design), &html.Node{Type: html.ElementNode, Data: "body", DataAtom: atom.Body})
	if err != nil {
		return ""
	}
	var b strings.Builder
	var walk func(n *html.Node)
	walk = func(n *html.Node) {
		if n.Type == html.ElementNode && (n.DataAtom == atom.Style || n.DataAtom == atom.Script) {
			return
		}
		if n.Type == html.TextNode {
			b.WriteString(materialPlaceholderRE.ReplaceAllString(n.Data, " "))
			b.WriteString("\n")
		}
		for c := n.FirstChild; c != nil; c = c.NextSibling {
			walk(c)
		}
	}
	for _, n := range nodes {
		walk(n)
	}
	return b.String()
}

// materialIssue is one thing the check found.
type materialIssue struct {
	Code string          `json:"code"` // overflow · clipped · font_small · safe_margin · overlap_qr · overlap_mark · qr_small · missing_title · missing_qr · stray_number · unknown_placeholder
	Role string          `json:"role,omitempty"`
	Msg  string          `json:"msg"`
	Rect *matrender.Rect `json:"rect,omitempty"`
}

// materialRoleWords are the marked roles in the person's words.
var materialRoleWords = map[string]string{"title": "主标题", "subtitle": "副标题", "text": "正文", "price": "价格",
	"cta": "行动引导", "brand": "署名", "logo": "logo", "qr": "二维码", "": "文字"}

func materialRoleWord(r string) string {
	if w, ok := materialRoleWords[r]; ok {
		return w
	}
	return "「" + r + "」"
}

// materialCheckIn is what the check holds a render to.
type materialCheckIn struct {
	Pack       materialPack
	WantQR     bool     // the pack sets a QR code and the product has a link
	Strays     []string // numbers in the design's words from outside the facts and the topic
	Unknown    []string // placeholders the hub does not know
	NeedsTitle bool
}

// materialCheck is the deterministic layout check (no model's opinion): every
// visible text run at least its role's size, inside the safe margin, not cut
// by its box or the canvas, clear of the QR code and the brand mark; the QR
// code there and big enough; no number from outside the fact book.
func materialCheck(in materialCheckIn, lay matrender.Layout) []materialIssue {
	p := in.Pack
	W, H := float64(lay.Width), float64(lay.Height)
	safe := float64(p.Safe)
	const slack = 1.5 // sub-pixel rounding
	var out []materialIssue
	seen := map[string]bool{}
	add := func(code, role, msg string, r *matrender.Rect) {
		k := code + "\x00" + role
		if seen[k] {
			return
		}
		seen[k] = true
		var rc *matrender.Rect
		if r != nil {
			x := matrender.Rect{X: mround1(r.X), Y: mround1(r.Y), W: mround1(r.W), H: mround1(r.H)}
			rc = &x
		}
		out = append(out, materialIssue{Code: code, Role: role, Msg: msg, Rect: rc})
	}
	var qrs, marks []matrender.Element
	hasTitle := false
	for _, e := range lay.Elements {
		if e.Hidden || e.Rect.W <= 0 || e.Rect.H <= 0 {
			continue
		}
		switch e.Role {
		case "qr":
			qrs = append(qrs, e)
		case "logo", "brand":
			marks = append(marks, e)
		}
	}
	for _, t := range lay.Texts {
		if t.Hidden || t.Rect.W <= 0 || t.Rect.H <= 0 {
			continue
		}
		if t.Role == "title" {
			hasTitle = true
		}
		r := t.Rect
		who := materialRoleWord(t.Role)
		sample := clip(strings.TrimSpace(t.Text), 16)
		min := float64(p.MinText)
		if t.Role == "title" {
			min = float64(p.MinTitle)
		}
		if t.FontSize > 0 && t.FontSize+0.01 < min {
			add("font_small", t.Role, fmt.Sprintf("%s「%s」字号 %.0fpx，低于本场景下限 %.0fpx", who, sample, t.FontSize, min), &r)
		}
		switch {
		case r.X < -slack || r.Y < -slack || r.Right() > W+slack || r.Bottom() > H+slack:
			add("overflow", t.Role, fmt.Sprintf("%s「%s」超出画布（%s）", who, sample, rectWords(r)), &r)
		case t.Clip != nil && (r.X < t.Clip.X-slack || r.Y < t.Clip.Y-slack || r.Right() > t.Clip.Right()+slack || r.Bottom() > t.Clip.Bottom()+slack):
			add("clipped", t.Role, fmt.Sprintf("%s「%s」溢出了它的容器、被裁掉（文字 %s，容器 %s）", who, sample, rectWords(r), rectWords(*t.Clip)), &r)
		case r.X < safe-slack || r.Y < safe-slack || r.Right() > W-safe+slack || r.Bottom() > H-safe+slack:
			add("safe_margin", t.Role, fmt.Sprintf("%s「%s」超出安全边距 %dpx（%s）", who, sample, p.Safe, rectWords(r)), &r)
		}
		for _, q := range qrs {
			if overlaps(r, q.Rect) {
				add("overlap_qr", t.Role, fmt.Sprintf("%s「%s」压到二维码（文字 %s，二维码 %s）", who, sample, rectWords(r), rectWords(q.Rect)), &r)
			}
		}
		if t.Role != "brand" && t.Role != "logo" {
			for _, mk := range marks {
				if overlaps(r, mk.Rect) && !rectContains(mk.Rect, r) {
					add("overlap_mark", t.Role, fmt.Sprintf("%s「%s」压到署名/logo（%s）", who, sample, rectWords(mk.Rect)), &r)
				}
			}
		}
	}
	for _, q := range qrs {
		r := q.Rect
		side := minF(r.W, r.H)
		if qmin := materialQRMin(p); side+0.5 < float64(qmin) {
			add("qr_small", "qr", fmt.Sprintf("二维码 %.0fpx 见方，小于本场景下限 %dpx，扫不出来", side, qmin), &r)
		}
		if r.X < safe-slack || r.Y < safe-slack || r.Right() > W-safe+slack || r.Bottom() > H-safe+slack {
			add("safe_margin", "qr", fmt.Sprintf("二维码超出安全边距 %dpx（%s）", p.Safe, rectWords(r)), &r)
		}
		for _, mk := range marks {
			if overlaps(r, mk.Rect) {
				add("overlap_qr", mk.Role, fmt.Sprintf("署名/logo 压到二维码（%s）", rectWords(mk.Rect)), &r)
			}
		}
	}
	if in.WantQR && len(qrs) == 0 {
		add("missing_qr", "qr", "缺二维码：本场景要放 <img data-role=\"qr\" src=\"{{asset:qr}}\">", nil)
	}
	if in.NeedsTitle && !hasTitle {
		add("missing_title", "title", "缺主标题：要有一个 data-role=\"title\" 的元素", nil)
	}
	if len(in.Strays) > 0 {
		add("stray_number", "", "出现了事实库和主题里都没有的数字："+strings.Join(in.Strays, "、")+"。删掉，价格和数据只用 {{fact:…}} 占位符", nil)
	}
	if len(in.Unknown) > 0 {
		add("unknown_placeholder", "", "用了不存在的占位符："+strings.Join(in.Unknown, "、"), nil)
	}
	return out
}

func overlaps(a, b matrender.Rect) bool {
	const in = 1 // a shared edge is not an overlap
	return a.X+in < b.Right() && b.X+in < a.Right() && a.Y+in < b.Bottom() && b.Y+in < a.Bottom()
}

func rectContains(outer, inner matrender.Rect) bool {
	return inner.X >= outer.X-1 && inner.Y >= outer.Y-1 && inner.Right() <= outer.Right()+1 && inner.Bottom() <= outer.Bottom()+1
}

func rectWords(r matrender.Rect) string {
	return fmt.Sprintf("x=%.0f y=%.0f 宽%.0f 高%.0f", r.X, r.Y, r.W, r.H)
}

func mround1(f float64) float64 { return float64(int(f*10+0.5*sign(f))) / 10 }

func sign(f float64) float64 {
	if f < 0 {
		return -1
	}
	return 1
}

func minF(a, b float64) float64 {
	if a < b {
		return a
	}
	return b
}

// materialStrayInDesign lists the numbers a design's own words show that the
// facts, the topic, the brand and the product's name do not hold.
func materialStrayInDesign(design, allowed string) []string {
	return materialsStrayNumbers(materialCopy{Title: materialDesignText(design)}, allowed)
}
