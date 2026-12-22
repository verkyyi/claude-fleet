package api

import (
	"encoding/json"
	"fmt"
	"html"
	"strings"
	"unicode/utf8"
)

// 物料台 phase 2's three ways (docs/dev/MATERIALS.md «二期»), chosen per piece:
//
//	code   the design alone: HTML/CSS + inline SVG — text cards, price cards,
//	       covers, where every word must be right
//	mix    a textless picture from an image model (subject or background) under
//	       a design that sets every word, the brand, the QR code and the facts
//	image  the picture with the title set over it by a fixed template — the
//	       phase-1 look, rendered on the hub
//
// auto (the page's default) lets the copy step choose, leaning to the pack's
// way (materialPack.Lean). Every way ends the same: rendered, measured,
// checked; one fix round when the check finds something, then the piece is
// kept either way, with what was still wrong shown beside it.

const (
	materialModeAuto  = "auto"
	materialModeCode  = "code"
	materialModeMix   = "mix"
	materialModeImage = "image"
)

// materialModeOf reads the page's word; "" is auto.
func materialModeOf(v string) (string, bool) {
	switch v = strings.TrimSpace(v); v {
	case "", materialModeAuto:
		return materialModeAuto, true
	case materialModeCode, materialModeMix, materialModeImage:
		return v, true
	}
	return "", false
}

// materialModeWords are the ways in the person's words.
var materialModeWords = map[string]string{materialModeCode: "纯代码", materialModeMix: "代码 + 图", materialModeImage: "纯图"}

// materialModeNeedsImage: the way calls an image model.
func materialModeNeedsImage(mode string) bool {
	return mode == materialModeMix || mode == materialModeImage
}

// materialDesignRules are the hard rules every design call is held to.
func materialDesignRules(p materialPack, wantQR bool) string {
	var b strings.Builder
	fmt.Fprintf(&b, `硬性规则（渲染后会逐条机器检查，不合格会退回重做）：
1. 只输出一段 HTML：可选一个 <style>，然后一个根元素 <div data-role="canvas" style="position:relative;width:%[1]dpx;height:%[2]dpx;overflow:hidden">…</div>。不要 <html>/<head>/<body>，不要 JavaScript、外链、网络字体、@import、iframe、表单。无头浏览器按 %[1]d×%[2]d 像素原样截图。
2. 字体只能用：'Alibaba PuHuiTi 3.0'（字重 400/500/700/900，现代无衬线，标题首选）、'Noto Sans CJK SC'（思源黑体，400/700）、'Noto Serif CJK SC'（思源宋体，400/700，适合文艺/高端）。不要用 emoji（没有彩色表情字体），图标用内联 SVG 画。
3. 每个有字的元素都标 data-role：title（主标题，只有一个）、subtitle、text（正文、要点、标签）、price、cta（行动引导）、brand（署名）。
4. 字号下限：title ≥ %[3]dpx；其它任何文字 ≥ %[4]dpx。
5. 安全边距：所有文字%[5]s离画布四边都至少 %[6]dpx。
6. 文字不能溢出它的容器、不能被裁掉、不能压到二维码或署名。宁可少写字、短句断行（用 <br>），也不要塞满。估宽：一个汉字约 1 个字号宽，英文数字约 0.55 个。
7. 数字：价格、数据、时间一律不要自己写，只用下面事实表的占位符（例如 {{fact:prices.1}}）；事实表和主题里都没有的数字一个也不能出现。
8. 署名写 {{brand}}（放进 data-role="brand" 的元素），不要写别的公司名。
`, p.Width, p.Height, p.MinTitle, p.MinText, map[bool]string{true: "和二维码", false: ""}[wantQR], p.Safe)
	if wantQR {
		fmt.Fprintf(&b, "9. 二维码：必须放一个 <img data-role=\"qr\" src=\"{{asset:qr}}\">，至少 %[1]d×%[1]dpx，白底、四周留白，旁边配一句 cta。\n", materialQRMin(p))
	} else {
		b.WriteString("9. 这个场景不放二维码。\n")
	}
	return b.String()
}

// materialDesignTaste is what makes a design look made by a designer.
const materialDesignTaste = `设计要求：像资深平面设计师做的平台物料，不要 PPT 和廉价模板感。
- 一个明确的视觉焦点；主标题字重大、字号大，和正文拉开 2 倍以上的对比；
- 主色 1–2 个 + 中性色，配色有品质（不用纯红纯蓝大色块）；留白充足，对齐网格；
- 可以用内联 SVG 画几何装饰、图标、线条、渐变、纹理；可以用 CSS 渐变、圆角、阴影、mix-blend-mode；
- 信息有层级：标题 → 副标题/要点 → 价格/行动；要点不超过 3 条。`

// materialDesignPrompts is the design step's system and user text for a new piece.
func materialDesignPrompts(p materialPack, prod materialProduct, brand, topic, mode string, c materialCopy, wantQR bool) (system, user string) {
	system = "你是资深中文平面设计师，用 HTML/CSS（可内联 SVG）做可以直接发布的平台物料成品图。\n\n" +
		materialDesignRules(p, wantQR) + "\n" + materialDesignTaste + "\n\n只输出 HTML，不要解释，不要代码块标记。"
	var b strings.Builder
	fmt.Fprintf(&b, "平台：%s（%s），画布 %d×%d 像素。\n这类物料：%s\n主题：%s\n产品：%s\n", p.Platform, p.Label, p.Width, p.Height, p.Design, topic, prod.Name)
	if brand != "" {
		fmt.Fprintf(&b, "署名：{{brand}} = %s\n", brand)
	}
	fmt.Fprintf(&b, "\n文案（可以缩短、可以拆行，不要加新信息）：\n- 主标题：%s\n", c.Title)
	if c.Subtitle != "" {
		fmt.Fprintf(&b, "- 副标题：%s\n", c.Subtitle)
	}
	b.WriteString("\n事实表（占位符 = 它的值；数字只能这样引用）：\n")
	b.WriteString(materialFactKeys(prod))
	if mode == materialModeMix {
		fmt.Fprintf(&b, `
配图：另一个模型正在按下面的描述画一张不带字的图，你用 {{asset:bg}} 引用它（<img data-role="bg" src="{{asset:bg}}" style="object-fit:cover"> 或 CSS background）。
图的描述：%s
它可以铺满整幅做背景（这时文字下面加渐变或色块保证对比），也可以只占版面的一块（半幅、圆形、卡片里）。所有字都由你排，图里没有字。
`, c.ImagePrompt)
	} else {
		b.WriteString("\n这件是纯代码设计：没有配图，视觉全部用排版、色块、渐变和内联 SVG 完成。\n")
	}
	return system, b.String()
}

// materialFixPrompt sends a design back with what the check found.
func materialFixPrompt(p materialPack, wantQR bool, design string, issues []materialIssue) (system, user string) {
	system = "你是资深中文平面设计师，在修一张 HTML/CSS 物料图的排版问题。\n\n" + materialDesignRules(p, wantQR) +
		"\n只改有问题的地方，保持整体设计不变。只输出修好的完整 HTML，不要解释，不要代码块标记。"
	var b strings.Builder
	fmt.Fprintf(&b, "画布 %d×%d。渲染后机器检查发现这些问题（坐标单位 px）：\n", p.Width, p.Height)
	for _, is := range issues {
		fmt.Fprintf(&b, "- %s\n", is.Msg)
	}
	b.WriteString("\n当前 HTML：\n")
	b.WriteString(design)
	return system, b.String()
}

// materialReviseHead is the first line of a revision's answer.
type materialReviseHead struct {
	Change      string `json:"change"` // text · style · layout · image · size
	Reply       string `json:"reply"`
	Pack        string `json:"pack"`
	ImagePrompt string `json:"image_prompt"`
}

// materialRevisePrompts asks for one round of a conversation: what kind of
// change the person asked for, and the new design.
func materialRevisePrompts(p materialPack, prod materialProduct, brand, topic string, c materialCopy, wantQR bool,
	design, imagePrompt, message string, hasImage bool, history []string) (system, user string) {
	var packs strings.Builder
	for _, q := range materialPacks {
		fmt.Fprintf(&packs, "%s=%s %d×%d；", q.Key, q.Label, q.Width, q.Height)
	}
	system = "你是资深中文平面设计师，按用户的话修改一张已经做好的 HTML/CSS 物料图。\n\n" + materialDesignRules(p, wantQR) + "\n" + materialDesignTaste + `

先判断这次改动是哪一类（只选一个）：
- text：改字（标题、文案、措辞）
- style：改配色、字体、装饰
- layout：改版式、位置、大小
- image：要换配图 / 换画面主体 / 加一张图（只有这一类会重新画图）
- size：换成另一个场景的尺寸（同一套设计适配新画布；配图沿用）。可选场景：` + packs.String() + `

输出格式（严格）：第一行是一个 JSON 对象，然后换行，接着是修改后的完整 HTML：
{"change":"text|style|layout|image|size","reply":"一句中文，准确复述你实际改了哪个元素、改成了什么","pack":"仅 size 时填目标场景键","image_prompt":"仅 image 时填：英文描述新配图，画面里不得有任何文字"}
<div data-role="canvas" …>…</div>

改动类型是 size 时，HTML 按目标场景的画布尺寸、字号下限和安全边距重排；原来有的元素（二维码、署名、价格）一个都不能丢。没让改的地方保持原样。
reply 要和 HTML 的实际改动一致：说清改的是哪个元素（主标题、副标题、正文、价格……），用户说「副标题」就只改副标题、回复里也写副标题；不要说没做的事，不要说保留了实际删掉的东西。`
	var b strings.Builder
	fmt.Fprintf(&b, "当前场景：%s（%s），画布 %d×%d。主题：%s\n产品：%s\n", p.Label, p.Platform, p.Width, p.Height, topic, prod.Name)
	if brand != "" {
		fmt.Fprintf(&b, "署名：{{brand}} = %s\n", brand)
	}
	fmt.Fprintf(&b, "原文案：主标题「%s」", c.Title)
	if c.Subtitle != "" {
		fmt.Fprintf(&b, "，副标题「%s」", c.Subtitle)
	}
	b.WriteString("\n\n事实表（占位符 = 它的值）：\n")
	b.WriteString(materialFactKeys(prod))
	if hasImage {
		fmt.Fprintf(&b, "\n现在的配图（{{asset:bg}}）：%s\n", imagePrompt)
	} else {
		b.WriteString("\n现在没有配图。要加图时 change 选 image，并用 {{asset:bg}} 引用。\n")
	}
	if len(history) > 0 {
		b.WriteString("\n之前几轮用户说过：\n")
		for _, h := range history {
			fmt.Fprintf(&b, "- %s\n", h)
		}
	}
	b.WriteString("\n当前 HTML：\n")
	b.WriteString(design)
	fmt.Fprintf(&b, "\n\n用户这次说：%s\n", message)
	return system, b.String()
}

// parseMaterialRevise splits a revision's answer into its head and its design.
func parseMaterialRevise(answer string) (materialReviseHead, string, error) {
	var h materialReviseHead
	t := strings.TrimSpace(answer)
	t = strings.TrimPrefix(t, "```json")
	t = strings.TrimSpace(strings.TrimPrefix(t, "```"))
	i := strings.Index(t, "{")
	if i < 0 || i > strings.Index(t+"<", "<") {
		return h, "", fmt.Errorf("the revision did not start with its JSON line")
	}
	dec := json.NewDecoder(strings.NewReader(t[i:]))
	if err := dec.Decode(&h); err != nil {
		return h, "", fmt.Errorf("the revision's JSON line does not parse")
	}
	rest := t[i+int(dec.InputOffset()):]
	switch h.Change {
	case "text", "style", "layout", "image", "size":
	default:
		return h, "", fmt.Errorf("the revision named no change kind (%q)", h.Change)
	}
	design, err := materialSanitize(rest)
	if err != nil {
		return h, "", err
	}
	h.Reply = clip(strings.TrimSpace(h.Reply), 300)
	return h, design, nil
}

// materialImageTemplate is the image way's design: the picture full-bleed, a
// soft band where the words go, the title and subtitle sized to fit, the
// brand mark and (for a pack that wants one) the QR code — phase 1's rules,
// now rendered and checked on the hub.
func materialImageTemplate(p materialPack, c materialCopy, brand string, wantQR bool) string {
	W, H := p.Width, p.Height
	unit := min(W, H)
	pad := max(p.Safe, unit*7/100)
	qr := 0
	if wantQR {
		qr = max(materialQRMin(p), unit*22/100)
	}
	// the band: top for the poster, left for the cover, the bottom otherwise
	var band, grad string
	var tx, ty, tw int // the text block's box
	textBottom := false
	switch p.Layout {
	case "poster":
		band, grad = fmt.Sprintf("left:0;top:0;width:%dpx;height:%dpx", W, H*40/100), "linear-gradient(180deg,rgba(0,0,0,.62),rgba(0,0,0,0))"
		tx, ty, tw = pad, pad+H*3/100, W-2*pad
	case "cover":
		band, grad = fmt.Sprintf("left:0;top:0;width:%dpx;height:%dpx", W*62/100, H), "linear-gradient(90deg,rgba(0,0,0,.66),rgba(0,0,0,0))"
		tx, ty, tw = pad, pad, W*55/100-pad
	default:
		band, grad = fmt.Sprintf("left:0;top:%dpx;width:%dpx;height:%dpx", H*55/100, W, H-H*55/100), "linear-gradient(180deg,rgba(0,0,0,0),rgba(0,0,0,.66))"
		tx, tw, textBottom = pad, W-2*pad, true
		if wantQR {
			tw = W - 2*pad - qr - pad/2
		}
	}
	tSize := materialFitSize(c.Title, tw, max(p.MinTitle, unit*9/100), p.MinTitle, 2)
	sSize := 0
	if c.Subtitle != "" {
		sSize = materialFitSize(c.Subtitle, tw, max(p.MinText, tSize/2), p.MinText, 2)
	}
	var b strings.Builder
	fmt.Fprintf(&b, `<div data-role="canvas" style="position:relative;width:%dpx;height:%dpx;overflow:hidden;background:#222">`, W, H)
	fmt.Fprintf(&b, `<img data-role="bg" src="{{asset:bg}}" alt="" style="position:absolute;left:0;top:0;width:100%%;height:100%%;object-fit:cover">`)
	fmt.Fprintf(&b, `<div style="position:absolute;%s;background:%s"></div>`, band, grad)
	pos := fmt.Sprintf("left:%dpx;top:%dpx", tx, ty)
	if textBottom {
		pos = fmt.Sprintf("left:%dpx;bottom:%dpx", tx, pad+unit*6/100)
	}
	if p.Layout == "cover" {
		pos = fmt.Sprintf("left:%dpx;top:50%%;transform:translateY(-50%%)", tx)
	}
	fmt.Fprintf(&b, `<div style="position:absolute;%s;width:%dpx;color:#fff;text-shadow:0 2px 12px rgba(0,0,0,.35)">`, pos, tw)
	fmt.Fprintf(&b, `<div data-role="title" style="font-family:'Alibaba PuHuiTi 3.0';font-weight:900;font-size:%dpx;line-height:1.22">%s</div>`, tSize, html.EscapeString(c.Title))
	if sSize > 0 {
		fmt.Fprintf(&b, `<div data-role="subtitle" style="margin-top:%dpx;font-family:'Alibaba PuHuiTi 3.0';font-weight:500;font-size:%dpx;line-height:1.35;opacity:.92">%s</div>`, sSize/2, sSize, html.EscapeString(c.Subtitle))
	}
	b.WriteString(`</div>`)
	if brand != "" {
		bs := p.MinText
		if p.Layout == "poster" {
			fmt.Fprintf(&b, `<div data-role="brand" style="position:absolute;right:%dpx;top:%dpx;color:#fff;font-weight:700;font-size:%dpx;text-shadow:0 1px 8px rgba(0,0,0,.4)">{{brand}}</div>`, pad, p.Safe, bs)
		} else {
			fmt.Fprintf(&b, `<div data-role="brand" style="position:absolute;right:%dpx;bottom:%dpx;color:#fff;font-weight:700;font-size:%dpx;text-shadow:0 1px 8px rgba(0,0,0,.4)">{{brand}}</div>`, pad, p.Safe, bs)
		}
	}
	if wantQR {
		bottom := p.Safe + p.MinText + p.MinText/2
		fmt.Fprintf(&b, `<img data-role="qr" src="{{asset:qr}}" alt="" style="position:absolute;right:%dpx;bottom:%dpx;width:%dpx;height:%dpx;background:#fff;padding:10px;border-radius:12px">`, pad, bottom, qr, qr)
	}
	b.WriteString(`</div>`)
	return b.String()
}

// materialFitSize is the largest size from pref down to least at which text
// fits width in at most lines lines (a Chinese character one size wide, other
// characters about half); least when nothing fits — the check then says so.
func materialFitSize(text string, width, pref, least, lines int) int {
	units := 0.0
	for _, r := range text {
		if r < 0x2E80 {
			units += 0.56
		} else {
			units += 1
		}
	}
	if units == 0 || utf8.RuneCountInString(text) == 0 {
		return pref
	}
	for size := pref; size > least; size -= 2 {
		per := float64(width) / float64(size)
		if per >= 1 && units <= per*float64(lines)*0.96 {
			return size
		}
	}
	return least
}
