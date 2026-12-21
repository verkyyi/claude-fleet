package api

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"regexp"
	"sort"
	"strings"
)

// 物料台's two tables: the scene packs (what a person picks — one pack is one
// finished piece: a hero image, its copy and the platform's size) and the
// business facts (the hub's fact book, every value with its source — given\n// by setting or file, never kept in this repo). The
// page draws both from GET /v1/materials/config — never a copy of its own.
//
// A pack's sections each name the facts they need; a section whose facts
// are missing is not asked for, and the answer says what was missing. The
// product's one-line positioning is the floor: without it nothing is made.
// Numbers in the copy may only come from the facts used or the person's own
// topic (materialsStrayNumbers): anything else is sent back once, then refused.

// materialSection is one part of a pack's copy.
type materialSection struct {
	Key   string   `json:"key"`
	Label string   `json:"label"`
	Ask   string   `json:"-"`     // what the model is asked to write
	Needs []string `json:"needs"` // fact kinds: positioning · selling_points · prices · cases · url
}

// materialPack is one scene pack.
type materialPack struct {
	Key      string            `json:"key"`
	Label    string            `json:"label"`
	Hint     string            `json:"hint"`
	Platform string            `json:"platform"`
	Width    int               `json:"width"`  // the finished image, in pixels
	Height   int               `json:"height"` //
	Layout   string            `json:"layout"` // how the page sets the title: poster · square · card · cover
	QR       bool              `json:"qr"`     // the page adds the product's link as a QR code
	Tone     string            `json:"-"`
	Sections []materialSection `json:"sections"`
}

// materialPacks is the registry, in the page's order.
var materialPacks = []materialPack{
	{Key: "group", Label: "社群", Hint: "一张活动长图 + 一串按顺序发的群消息", Platform: "微信社群",
		Width: 1080, Height: 1920, Layout: "poster", QR: true,
		Tone: "像群主在群里说话：短句、口语、每条一个意思，可以用少量表情符号。",
		Sections: []materialSection{
			{Key: "messages", Label: "群消息", Ask: "3–5 条按发送顺序排列的群消息（预热 → 介绍 → 行动），每条不超过 60 字", Needs: []string{"positioning"}},
			{Key: "points", Label: "卖点", Ask: "把卖点写成一条群消息，逐条列出", Needs: []string{"selling_points"}},
			{Key: "price", Label: "价格", Ask: "一条讲价格的群消息，价格只照抄事实表", Needs: []string{"prices"}},
			{Key: "cta", Label: "行动", Ask: "一条引导扫码或点链接的收尾消息", Needs: []string{"url"}},
		}},
	{Key: "moments", Label: "朋友圈", Hint: "一张方图 + 一条朋友圈文案", Platform: "微信朋友圈",
		Width: 1080, Height: 1080, Layout: "square", QR: false,
		Tone: "像本人发朋友圈：真诚、具体、不像广告，不超过 120 字。",
		Sections: []materialSection{
			{Key: "post", Label: "朋友圈文案", Ask: "一条朋友圈文案，不超过 120 字", Needs: []string{"positioning"}},
			{Key: "case", Label: "案例", Ask: "一句提到客户案例的话，案例只照抄事实表", Needs: []string{"cases"}},
		}},
	{Key: "xhs", Label: "小红书", Hint: "一张 3:4 封面 + 标题、正文与话题", Platform: "小红书",
		Width: 1080, Height: 1440, Layout: "card", QR: false,
		Tone: "小红书笔记口吻：标题抓人（不超过 20 字），正文分段、每段开头可用表情符号，结尾 3–6 个话题标签。",
		Sections: []materialSection{
			{Key: "note", Label: "笔记正文", Ask: "笔记正文 200–400 字，分 3–5 段", Needs: []string{"positioning"}},
			{Key: "points", Label: "卖点清单", Ask: "一段逐条列出的卖点", Needs: []string{"selling_points"}},
			{Key: "price", Label: "价格", Ask: "一句讲价格，价格只照抄事实表", Needs: []string{"prices"}},
		}},
	{Key: "mp", Label: "公众号", Hint: "一张推文封面 + 标题、摘要与正文骨架", Platform: "微信公众号",
		Width: 900, Height: 383, Layout: "cover", QR: false,
		Tone: "公众号推文口吻：标题不超过 26 字，摘要不超过 54 字，正文骨架用小标题分节。",
		Sections: []materialSection{
			{Key: "digest", Label: "摘要", Ask: "推文摘要，不超过 54 字", Needs: []string{"positioning"}},
			{Key: "outline", Label: "正文骨架", Ask: "正文骨架：4–6 个小标题，每个下面一两句要点", Needs: []string{"positioning"}},
			{Key: "case", Label: "案例段", Ask: "一段客户案例，案例只照抄事实表", Needs: []string{"cases"}},
			{Key: "cta", Label: "文末引导", Ask: "文末一句引导读者访问官网", Needs: []string{"url"}},
		}},
	{Key: "tietu", Label: "贴图号", Hint: "一张 3:4 贴图 + 一句配文与话题", Platform: "微信贴图",
		Width: 1080, Height: 1440, Layout: "card", QR: true,
		Tone: "贴图配文：一句话说清，不超过 40 字，再配 2–4 个话题标签。",
		Sections: []materialSection{
			{Key: "caption", Label: "配文", Ask: "一句配文，不超过 40 字", Needs: []string{"positioning"}},
			{Key: "points", Label: "要点", Ask: "图下 2–3 条短要点", Needs: []string{"selling_points"}},
		}},
}

func materialPackOf(key string) (materialPack, bool) {
	for _, p := range materialPacks {
		if p.Key == key {
			return p, true
		}
	}
	return materialPack{}, false
}

// materialFact is one fact and where it comes from.
type materialFact struct {
	Value  string `json:"value"`
	Source string `json:"source"`
}

// materialProduct is one product's facts.
type materialProduct struct {
	ID            string         `json:"id"`
	Name          string         `json:"name"`
	Positioning   *materialFact  `json:"positioning"`
	SellingPoints []materialFact `json:"selling_points"`
	Prices        []materialFact `json:"prices"`
	Cases         []materialFact `json:"cases"`
	URL           *materialFact  `json:"url"`
}

type materialFactBook struct {
	Version  string            `json:"version"`
	Brand    string            `json:"brand"`
	Products []materialProduct `json:"products"`
}

// materialsFactsMax bounds the fact book (setting or file).
const materialsFactsMax = 48 << 10

// parseMaterialFacts reads a fact book; a book with no product, or a product
// with no id or name, is refused — the desk never guesses one.
func parseMaterialFacts(b []byte) (materialFactBook, error) {
	var book materialFactBook
	if len(b) > materialsFactsMax {
		return book, fmt.Errorf("the fact book is over %d bytes", materialsFactsMax)
	}
	if err := json.Unmarshal(b, &book); err != nil {
		return book, fmt.Errorf("the fact book is not JSON: %w", err)
	}
	if len(book.Products) == 0 {
		return book, errors.New("the fact book has no product")
	}
	seen := map[string]bool{}
	for _, p := range book.Products {
		if strings.TrimSpace(p.ID) == "" || strings.TrimSpace(p.Name) == "" || seen[p.ID] {
			return book, fmt.Errorf("product %q: every product needs a unique id and a name", p.ID)
		}
		seen[p.ID] = true
	}
	book.Brand = strings.TrimSpace(book.Brand)
	return book, nil
}

// materialFacts is the fact book this hub was given: the setting
// fleet.materials.facts (JSON), else the file CCQUOTA_MATERIALS_FACTS_FILE
// names. Neither, or one that does not parse, is no book (ok false) — the
// page says 事实库未配置 and nothing is generated. The repo carries only a
// placeholder (testdata/materials_facts.example.json): real business facts
// never enter it.
func (s *Server) materialFacts() (materialFactBook, bool) {
	raw := []byte(strings.TrimSpace(s.setting(MaterialsFactsKey)))
	if len(raw) == 0 {
		getenv := os.Getenv
		if s.MaterialsEnv != nil {
			getenv = s.MaterialsEnv
		}
		p := strings.TrimSpace(getenv("CCQUOTA_MATERIALS_FACTS_FILE"))
		if p == "" {
			return materialFactBook{}, false
		}
		b, err := os.ReadFile(p)
		if err != nil {
			return materialFactBook{}, false
		}
		raw = b
	}
	book, err := parseMaterialFacts(raw)
	if err != nil {
		return materialFactBook{}, false
	}
	return book, true
}

func (book materialFactBook) product(id string) (materialProduct, bool) {
	for _, p := range book.Products {
		if p.ID == id {
			return p, true
		}
	}
	return materialProduct{}, false
}

// has says whether the product holds facts of kind.
func (p materialProduct) has(kind string) bool {
	switch kind {
	case "positioning":
		return p.Positioning != nil && strings.TrimSpace(p.Positioning.Value) != ""
	case "selling_points":
		return len(p.SellingPoints) > 0
	case "prices":
		return len(p.Prices) > 0
	case "cases":
		return len(p.Cases) > 0
	case "url":
		return p.URL != nil && strings.TrimSpace(p.URL.Value) != ""
	}
	return false
}

// materialMissing is a section left out, and the facts it lacked.
type materialMissing struct {
	Section string   `json:"section"`
	Label   string   `json:"label"`
	Needs   []string `json:"needs"`
}

// materialFactWords are the fact kinds in the person's words.
var materialFactWords = map[string]string{"positioning": "一句话定位", "selling_points": "卖点",
	"prices": "价格", "cases": "案例", "url": "官网链接"}

// materialPlan is what a pack can be asked for with a product's facts: the
// sections it can write, those it cannot and why. ok false = not even the
// floor (positioning): nothing is generated.
func materialPlan(pack materialPack, prod materialProduct) (sections []materialSection, missing []materialMissing, ok bool) {
	if !prod.has("positioning") {
		return nil, []materialMissing{{Section: "*", Label: "整件物料", Needs: []string{"positioning"}}}, false
	}
	for _, s := range pack.Sections {
		var lack []string
		for _, n := range s.Needs {
			if !prod.has(n) {
				lack = append(lack, n)
			}
		}
		if len(lack) > 0 {
			missing = append(missing, materialMissing{Section: s.Key, Label: s.Label, Needs: lack})
			continue
		}
		sections = append(sections, s)
	}
	return sections, missing, true
}

// materialFactLines is the fact sheet the copy step reads: only the kinds
// the chosen sections need (plus the positioning), each a numbered line.
func materialFactLines(prod materialProduct, sections []materialSection) string {
	need := map[string]bool{"positioning": true}
	for _, s := range sections {
		for _, n := range s.Needs {
			need[n] = true
		}
	}
	var b strings.Builder
	fmt.Fprintf(&b, "产品：%s\n", prod.Name)
	add := func(kind string, fs []materialFact) {
		if !need[kind] {
			return
		}
		for _, f := range fs {
			if v := strings.TrimSpace(f.Value); v != "" {
				fmt.Fprintf(&b, "- %s：%s\n", materialFactWords[kind], v)
			}
		}
	}
	if prod.Positioning != nil {
		add("positioning", []materialFact{*prod.Positioning})
	}
	add("selling_points", prod.SellingPoints)
	add("prices", prod.Prices)
	add("cases", prod.Cases)
	if prod.URL != nil {
		add("url", []materialFact{*prod.URL})
	}
	return b.String()
}

// materialCopy is the copy step's answer.
type materialCopy struct {
	Title       string            `json:"title"`
	Subtitle    string            `json:"subtitle"`
	Sections    map[string]string `json:"sections"`
	Hashtags    []string          `json:"hashtags"`
	ImagePrompt string            `json:"image_prompt"`
}

// materialPrompts is the copy step's system and user text.
func materialPrompts(brand string, pack materialPack, prod materialProduct, sections []materialSection, topic string) (system, user string) {
	who := "你是营销文案。不写任何个人或公司名。"
	if brand != "" {
		who = "你是「" + brand + "」团队的营销文案。对外署名一律写「" + brand + "」，不写任何个人或其它公司名。"
	}
	system = strings.Join([]string{
		who,
		"硬规则：任何数字、价格、客户名、数据都只能照抄下面的事实表或用户给的主题；事实表里没有的，一个字也不要写，不要估算、不要举例编造。",
		"配图由另一个模型生成，它不能写字：image_prompt 用英文描述画面（主体、场景、构图、光线、风格），画面里不得出现任何文字、字母、数字、logo、二维码或水印。画面主体自然铺满整幅、延伸到边缘，不要切出纯色或空白的一大块；标题之后会叠在画面" + materialTitleRoom(pack) + "，那一带保持低对比度、简洁、少细节即可。",
		"只输出一个 JSON 对象，不要代码块，不要解释。",
	}, "\n")
	var b strings.Builder
	fmt.Fprintf(&b, "平台：%s（%s）\n语气：%s\n主题：%s\n\n事实表：\n%s\n", pack.Platform, pack.Label, pack.Tone, topic, materialFactLines(prod, sections))
	b.WriteString("\n要写的部分（sections 的键必须正好是这些）：\n")
	for _, s := range sections {
		fmt.Fprintf(&b, "- %s：%s\n", s.Key, s.Ask)
	}
	b.WriteString(`
输出 JSON：{"title": "画面主标题，不超过 14 个字", "subtitle": "画面副标题，不超过 22 个字，可为空", "sections": {<上面每个键>: "文案"}, "hashtags": ["不带#的话题"], "image_prompt": "English, no text in the image"}`)
	return system, b.String()
}

// materialTitleRoom is where a pack's layout sets the title.
func materialTitleRoom(p materialPack) string {
	switch p.Layout {
	case "poster":
		return "上方三分之一"
	case "cover":
		return "左侧"
	default:
		return "下方三分之一"
	}
}

// materialImagePrompt is what goes to the image model: the copy step's scene,
// held to no text whatever it said.
func materialImagePrompt(scene string) string {
	scene = strings.TrimSpace(scene)
	return scene + "\n\nStrictly no text of any kind in the image: no letters, no Chinese characters, no numbers, no logos, no QR codes, no watermarks, no signage with writing. Let the scene fill the whole frame naturally, out to the edges — never a blank or solid-colour block; keep the part where a headline will be overlaid calm, low-contrast and uncluttered."
}

var materialNumberRE = regexp.MustCompile(`[0-9０-９]+(?:[.,][0-9０-９]+)*`)

// materialsStrayNumbers lists every number in the copy that neither the
// facts used nor the topic contain — what the model made up.
func materialsStrayNumbers(c materialCopy, allowed string) []string {
	allowed = strings.ReplaceAll(materialASCII(allowed), ",", "")
	var texts []string
	texts = append(texts, c.Title, c.Subtitle)
	keys := make([]string, 0, len(c.Sections))
	for k := range c.Sections {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	for _, k := range keys {
		texts = append(texts, c.Sections[k])
	}
	texts = append(texts, c.Hashtags...)
	seen := map[string]bool{}
	var out []string
	for _, t := range texts {
		for _, n := range materialNumberRE.FindAllString(materialASCII(t), -1) {
			n = strings.ReplaceAll(n, ",", "")
			// a single digit is a list's 1. 2. 3., not a claim
			if len(n) == 1 || seen[n] || strings.Contains(allowed, n) {
				continue
			}
			seen[n] = true
			out = append(out, n)
		}
	}
	return out
}

// materialASCII folds full-width digits to ASCII.
func materialASCII(s string) string {
	return strings.Map(func(r rune) rune {
		if r >= '０' && r <= '９' {
			return '0' + (r - '０')
		}
		return r
	}, s)
}

// parseMaterialCopy reads the copy step's answer, tolerating a code fence
// around it; every asked section must be there.
func parseMaterialCopy(text string, sections []materialSection) (materialCopy, error) {
	var c materialCopy
	t := strings.TrimSpace(text)
	if i := strings.Index(t, "{"); i >= 0 {
		if j := strings.LastIndex(t, "}"); j > i {
			t = t[i : j+1]
		}
	}
	if err := json.Unmarshal([]byte(t), &c); err != nil {
		return c, fmt.Errorf("the copy step did not answer JSON")
	}
	if strings.TrimSpace(c.Title) == "" || strings.TrimSpace(c.ImagePrompt) == "" {
		return c, fmt.Errorf("the copy step left out the title or the image prompt")
	}
	for _, s := range sections {
		if strings.TrimSpace(c.Sections[s.Key]) == "" {
			return c, fmt.Errorf("the copy step left out %s", s.Key)
		}
	}
	// only the asked sections: anything else would be copy no fact allowed
	keep := map[string]string{}
	for _, s := range sections {
		keep[s.Key] = c.Sections[s.Key]
	}
	c.Sections = keep
	if len(c.Hashtags) > 8 {
		c.Hashtags = c.Hashtags[:8]
	}
	return c, nil
}
