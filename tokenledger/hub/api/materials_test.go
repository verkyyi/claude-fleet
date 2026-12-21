package api

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"testing/fstest"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/authz"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

const materialsTestOrg = "desk-org"

// a 1×1 PNG: enough for DetectContentType to call it an image
const materialsTestPNG = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="

// materialsHarness is a hub with the desk's organization, Alice in it, Bob
// on the list outside it — and the gate still closed.
func materialsHarness(t *testing.T) *harness {
	t.Helper()
	h := newFleetHarness(t)
	enablePeople(t, h, pAlice, pBob)
	h.srv.ConsoleFS = fstest.MapFS{"app/index.html": {Data: []byte("APP-ENTRY")}}
	now := time.Now()
	if err := h.srv.Store.PutOrg(store.Org{ID: materialsTestOrg, Name: "物料台测试", Kind: store.OrgKindCustomer, Status: store.OrgActive}, now); err != nil {
		t.Fatal(err)
	}
	if err := h.srv.Store.SetPersonOrg(pAlice, materialsTestOrg, store.OrgRoleMember); err != nil {
		t.Fatal(err)
	}
	return h
}

// materialsFactsExample is the repo's placeholder fact book — real facts
// never enter the repo.
const materialsFactsExample = "testdata/materials_facts.example.json"

func materialsOpen(t *testing.T, h *harness) {
	t.Helper()
	raw, err := os.ReadFile(materialsFactsExample)
	if err != nil {
		t.Fatal(err)
	}
	if err := h.srv.Store.SetFleetSetting(MaterialsFactsKey, string(raw), time.Now()); err != nil {
		t.Fatal(err)
	}
	if err := h.srv.Store.SetFleetSetting(MaterialsOrgKey, materialsTestOrg, time.Now()); err != nil {
		t.Fatal(err)
	}
}

var materialsPost = map[string]string{"Content-Type": "application/json", "X-Fleet-Webchat": "1"}

func materialsMe(t *testing.T, h *harness, c *http.Cookie, hdr map[string]string) bool {
	t.Helper()
	r := chatDo(t, h, "GET", "/v1/me", c, hdr, "")
	var me Me
	if err := json.NewDecoder(r.Body).Decode(&me); err != nil {
		t.Fatal(err)
	}
	return me.Materials
}

// The gate: a member of fleet.materials.org sees the entry, opens the page
// and calls the API; nobody else does — another member of the list, a trial,
// a read-only ticket, the operator's door — and an empty setting closes it.
func TestMaterialsGate(t *testing.T) {
	h := materialsHarness(t)
	alice, bob := personCookie(pAlice, "alice"), personCookie(pBob, "bob")
	trial := trialSession(t, h, "p:00000000-0000-4000-8000-00000000a001")
	readOnly := &http.Cookie{Name: authz.CookieName, Value: authz.SignReadOnly(store.IdentityGitHub, pAlice, "alice", roleUser,
		(&GitHubAuth{ClientSecret: testGitHubSecret}).sessionKey(), time.Now(), time.Hour)}
	operator := map[string]string{"Authorization": "Bearer " + viewerToken}
	status := func(c *http.Cookie, hdr map[string]string, method, path string) int {
		t.Helper()
		all := map[string]string{}
		for k, v := range materialsPost {
			all[k] = v
		}
		for k, v := range hdr {
			all[k] = v
		}
		body := ""
		if method == "POST" {
			body = `{"pack":"moments","product":"sample-a","topic":"t","driver":"gpt-image"}`
		}
		r := chatDo(t, h, method, path, c, all, body)
		return r.StatusCode
	}

	// default: closed for everyone, Alice included
	if materialsMe(t, h, alice, nil) {
		t.Fatalf("/v1/me says materials with the setting empty")
	}
	if got := status(alice, nil, "GET", "/app/materials"); got != 404 {
		t.Fatalf("page with the gate closed = %d, want 404", got)
	}
	for _, p := range []string{"/v1/materials/config", "/v1/materials/history"} {
		if got := status(alice, nil, "GET", p); got != 404 {
			t.Fatalf("%s with the gate closed = %d, want 404", p, got)
		}
	}

	materialsOpen(t, h)
	if !materialsMe(t, h, alice, nil) {
		t.Fatalf("a member of the organization is not shown the entry")
	}
	if got := status(alice, nil, "GET", "/app/materials"); got != 200 {
		t.Fatalf("member's page = %d, want 200", got)
	}
	if got := status(alice, nil, "GET", "/v1/materials/config"); got != 200 {
		t.Fatalf("member's config = %d, want 200", got)
	}

	outsiders := []struct {
		name   string
		cookie *http.Cookie
		hdr    map[string]string
	}{{"another person on the list", bob, nil}, {"a trial", trial, nil}, {"a read-only ticket", readOnly, nil}, {"the operator's door", nil, operator}}
	for _, o := range outsiders {
		if materialsMe(t, h, o.cookie, o.hdr) {
			t.Errorf("%s is shown the entry", o.name)
		}
		for _, rq := range [][2]string{{"GET", "/v1/materials/config"}, {"GET", "/v1/materials/history"}, {"POST", "/v1/materials/generate"}} {
			if got := status(o.cookie, o.hdr, rq[0], rq[1]); got != 404 && got != 403 {
				t.Errorf("%s: %s %s = %d, want a refusal", o.name, rq[0], rq[1], got)
			}
		}
		if o.cookie != nil {
			if got := status(o.cookie, o.hdr, "GET", "/app/materials"); got == 200 {
				t.Errorf("%s opened the page", o.name)
			}
		}
	}

	// the platform and trial organizations are never the desk's
	for _, v := range []string{store.OrgPlatform, store.OrgTrial, "no-such-org"} {
		if _, why := hubSettings[MaterialsOrgKey].check(h.srv, v); why == "" {
			t.Errorf("setting %s = %q was accepted", MaterialsOrgKey, v)
		}
	}

	if err := h.srv.Store.SetFleetSetting(MaterialsOrgKey, "", time.Now()); err != nil {
		t.Fatal(err)
	}
	if materialsMe(t, h, alice, nil) || status(alice, nil, "GET", "/v1/materials/config") != 404 || status(alice, nil, "GET", "/app/materials") != 404 {
		t.Fatalf("clearing the setting did not close the desk")
	}
}

// A driver name nobody knows is an error, never another driver; each known
// one asks its vendor for a size it takes.
func TestMaterialsDriverSelection(t *testing.T) {
	for _, n := range []string{"gpt-image", "gemini-image", "seedream"} {
		if d, err := materialDriverOf(n); err != nil || d.Name != n {
			t.Fatalf("driver %s = %+v, %v", n, d, err)
		}
	}
	for _, n := range []string{"", "ark", "openrouter", "GPT-IMAGE", "dall-e"} {
		if _, err := materialDriverOf(n); !errors.Is(err, errMaterialDriverUnknown) {
			t.Fatalf("driver %q = %v, want unknown", n, err)
		}
	}
	for _, p := range materialPacks {
		g := gptImageSize(p.Width, p.Height)
		var w, hh int
		if _, err := fmtSscan(g, &w, &hh); err != nil || w%16 != 0 || hh%16 != 0 || max(w, hh) != 1536 || float64(max(w, hh))/float64(min(w, hh)) > 3 {
			t.Errorf("%s: gpt size %s", p.Key, g)
		}
		sd := seedreamSize(p.Width, p.Height)
		if _, err := fmtSscan(sd, &w, &hh); err != nil || w*hh < 1280*720 || w*hh > 2880*2880 {
			t.Errorf("%s: seedream size %s", p.Key, sd)
		}
	}
	if a := nearestAspect(1080, 1920, geminiAspects); a != "9:16" {
		t.Errorf("1080×1920 → %s, want 9:16", a)
	}
	if a := nearestAspect(900, 383, geminiAspects); a != "21:9" {
		t.Errorf("900×383 → %s, want 21:9", a)
	}

	// a generate naming an unknown driver is refused before anything runs
	h := materialsHarness(t)
	materialsOpen(t, h)
	r := chatDo(t, h, "POST", "/v1/materials/generate", personCookie(pAlice, "alice"), materialsPost,
		`{"pack":"moments","product":"sample-a","topic":"新年","driver":"midjourney"}`)
	if r.StatusCode != 400 || chatCode(t, r) != "unknown_driver" {
		t.Fatalf("unknown driver = %d", r.StatusCode)
	}
	// a known driver with no key on the hub says so
	r = chatDo(t, h, "POST", "/v1/materials/generate", personCookie(pAlice, "alice"), materialsPost,
		`{"pack":"moments","product":"sample-a","topic":"新年","driver":"seedream"}`)
	if r.StatusCode != 503 || chatCode(t, r) != "driver_off" {
		t.Fatalf("driver without a key = %d", r.StatusCode)
	}
}

func fmtSscan(s string, w, h *int) (int, error) {
	parts := strings.Split(s, "x")
	if len(parts) != 2 {
		return 0, errors.New("not WxH")
	}
	var err error
	if *w, err = strconv.Atoi(parts[0]); err != nil {
		return 0, err
	}
	*h, err = strconv.Atoi(parts[1])
	return 2, err
}

// materialsVendors is a fake OpenRouter + 方舟: it records each body it was
// sent and answers one image.
type materialsVendors struct {
	mu     sync.Mutex
	bodies map[string][]map[string]any
	auth   map[string]string
	fail   atomic.Bool
}

func newMaterialsVendors(t *testing.T, h *harness) *materialsVendors {
	t.Helper()
	v := &materialsVendors{bodies: map[string][]map[string]any{}, auth: map[string]string{}}
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var b map[string]any
		_ = json.NewDecoder(r.Body).Decode(&b)
		v.mu.Lock()
		v.bodies[r.URL.Path] = append(v.bodies[r.URL.Path], b)
		v.auth[r.URL.Path] = r.Header.Get("Authorization")
		v.mu.Unlock()
		if v.fail.Load() {
			w.WriteHeader(502)
			_, _ = io.WriteString(w, `{"error":{"message":"upstream overloaded"}}`)
			return
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"data": []map[string]any{{"b64_json": materialsTestPNG}},
			"usage": map[string]any{"cost": 0.04}})
	}))
	t.Cleanup(ts.Close)
	now := time.Now()
	for k, val := range map[string]string{MaterialsOpenRouterURLKey: ts.URL + "/or", MaterialsArkURLKey: ts.URL + "/ark",
		MaterialsSeedreamUSDKey: "0.03"} {
		if err := h.srv.Store.SetFleetSetting(k, val, now); err != nil {
			t.Fatal(err)
		}
	}
	h.srv.MaterialsEnv = func(k string) string {
		return map[string]string{MaterialsOpenRouterKeyEnv: "or-test-key", MaterialsArkKeyEnv: "ark-test-key"}[k]
	}
	return v
}

// materialsCopyStub answers the copy step from a list, one per call.
func materialsCopyStub(h *harness, answers ...string) *atomic.Int32 {
	var n atomic.Int32
	h.srv.MaterialsText = func(_ context.Context, _, _, _, _, _ string) (string, int64, int64, error) {
		i := int(n.Add(1)) - 1
		if i >= len(answers) {
			i = len(answers) - 1
		}
		return answers[i], 100, 50, nil
	}
	return &n
}

const materialsGoodCopy = `{"title":"新年用活页","subtitle":"一个链接送到","sections":{"post":"AI 做的东西，一个链接就送到。"},"hashtags":["活页"],"image_prompt":"a calm desk with a phone, warm light"}`

func materialsWait(t *testing.T, h *harness, c *http.Cookie, id string) materialItem {
	t.Helper()
	deadline := time.Now().Add(10 * time.Second)
	for {
		r := chatDo(t, h, "GET", "/v1/materials/item/"+id, c, nil, "")
		var it materialItem
		if err := json.NewDecoder(r.Body).Decode(&it); err != nil {
			t.Fatal(err)
		}
		if it.State != store.MaterialRunning {
			return it
		}
		if time.Now().After(deadline) {
			t.Fatalf("generation %s still running", id)
		}
		time.Sleep(20 * time.Millisecond)
	}
}

func materialsStart(t *testing.T, h *harness, c *http.Cookie, body string) (int, materialItem, string) {
	t.Helper()
	r := chatDo(t, h, "POST", "/v1/materials/generate", c, materialsPost, body)
	raw, _ := io.ReadAll(r.Body)
	var it materialItem
	_ = json.Unmarshal(raw, &it)
	return r.StatusCode, it, string(raw)
}

// One piece end to end: copy, image, kept, downloadable, in the history, on
// the usage page — and re-drawn by another model on the same copy.
func TestMaterialsGenerateFlow(t *testing.T) {
	h := materialsHarness(t)
	materialsOpen(t, h)
	v := newMaterialsVendors(t, h)
	calls := materialsCopyStub(h, materialsGoodCopy)
	alice := personCookie(pAlice, "alice")

	st, it, raw := materialsStart(t, h, alice, `{"pack":"moments","product":"sample-a","topic":"新年活动","driver":"gpt-image"}`)
	if st != http.StatusAccepted || it.ID == "" {
		t.Fatalf("generate = %d %s", st, raw)
	}
	done := materialsWait(t, h, alice, it.ID)
	if done.State != store.MaterialDone || done.Copy == nil || done.Copy.Title != "新年用活页" || done.Asset == "" || done.CostUSD != 0.04 {
		t.Fatalf("finished = %+v", done)
	}
	// sample-a has no named case: the case section was not asked for, and says why
	if len(done.Missing) != 1 || done.Missing[0].Section != "case" || done.Missing[0].Needs[0] != "cases" {
		t.Fatalf("missing = %+v", done.Missing)
	}
	v.mu.Lock()
	gpt := v.bodies["/or/images"][0]
	auth := v.auth["/or/images"]
	v.mu.Unlock()
	if gpt["model"] != "openai/gpt-image-2" || gpt["size"] != "1536x1536" || auth != "Bearer or-test-key" {
		t.Fatalf("gpt-image request = %v (auth %q)", gpt, auth)
	}
	if p, _ := gpt["prompt"].(string); !strings.Contains(p, "no text") || strings.Contains(p, "新年用活页") {
		t.Fatalf("the image prompt carries text or no ban on it: %q", p)
	}

	a := chatDo(t, h, "GET", done.Asset+"?download=1", alice, nil, "")
	body, _ := io.ReadAll(a.Body)
	if a.StatusCode != 200 || a.Header.Get("Content-Type") != "image/png" || len(body) == 0 ||
		!strings.Contains(a.Header.Get("Content-Disposition"), "attachment") {
		t.Fatalf("asset = %d %s %d bytes", a.StatusCode, a.Header.Get("Content-Type"), len(body))
	}
	materialsOpenTo(t, h, pBob)
	if r := chatDo(t, h, "GET", done.Asset, personCookie(pBob, "bob"), nil, ""); r.StatusCode != 404 {
		t.Fatalf("another member read Alice's image: %d", r.StatusCode)
	}

	// same copy, another model: no second copy step
	st, again, raw := materialsStart(t, h, alice, `{"from":"`+it.ID+`","driver":"seedream"}`)
	if st != http.StatusAccepted {
		t.Fatalf("re-draw = %d %s", st, raw)
	}
	re := materialsWait(t, h, alice, again.ID)
	if re.State != store.MaterialDone || re.Driver != "seedream" || re.Copy == nil || re.Copy.Title != "新年用活页" || calls.Load() != 1 {
		t.Fatalf("re-draw = %+v (copy calls %d)", re, calls.Load())
	}
	v.mu.Lock()
	ark := v.bodies["/ark/images/generations"][0]
	v.mu.Unlock()
	if ark["watermark"] != false || ark["model"] != "doubao-seedream-5-5-261028" || re.CostUSD != 0.03 {
		t.Fatalf("方舟 request = %v, cost %v", ark, re.CostUSD)
	}

	r := chatDo(t, h, "GET", "/v1/materials/history", alice, nil, "")
	var hist struct{ Items []materialItem }
	_ = json.NewDecoder(r.Body).Decode(&hist)
	if len(hist.Items) != 2 || hist.Items[0].ID != again.ID {
		t.Fatalf("history = %+v", hist.Items)
	}

	// filed by person and organization
	rows, _ := h.srv.Store.MaterialsSince(pAlice, time.Now().Add(-time.Hour))
	for _, m := range rows {
		if m.OrgID != materialsTestOrg || m.Principal != pAlice || m.Kind != store.MaterialImage {
			t.Fatalf("ledger row = %+v", m)
		}
	}
	// and on 我的用量
	u, err := h.srv.meUsage(context.Background(), pAlice, "today", time.Now())
	if err != nil || u.Materials == nil || u.Materials.Count != 2 || u.Materials.TodayImages != 2 || len(u.Materials.ByModel) != 2 {
		t.Fatalf("usage = %+v, %v", u.Materials, err)
	}

	// a vendor's failure ends the row failed, said, and holds no place
	v.fail.Store(true)
	_, bad, _ := materialsStart(t, h, alice, `{"pack":"moments","product":"sample-b","topic":"上新","driver":"gemini-image"}`)
	if f := materialsWait(t, h, alice, bad.ID); f.State != store.MaterialFailed || !strings.Contains(f.Error, "upstream overloaded") {
		t.Fatalf("failed generation = %+v", f)
	}
	if n, _ := h.srv.Store.MaterialsCounted(pAlice, store.MaterialImage, materialsDayStart(time.Now())); n != 2 {
		t.Fatalf("counted = %d, want 2 (a failed one holds no place)", n)
	}
}

func materialsOpenTo(t *testing.T, h *harness, p string) {
	t.Helper()
	if err := h.srv.Store.SetPersonOrg(p, materialsTestOrg, store.OrgRoleMember); err != nil {
		t.Fatal(err)
	}
}

// The daily image limit: the next one past it is refused, said plainly,
// and never queued; video has its own setting.
func TestMaterialsDailyLimit(t *testing.T) {
	h := materialsHarness(t)
	materialsOpen(t, h)
	newMaterialsVendors(t, h)
	materialsCopyStub(h, materialsGoodCopy)
	alice := personCookie(pAlice, "alice")
	if err := h.srv.Store.SetFleetSetting(MaterialsDailyImagesKey, "1", time.Now()); err != nil {
		t.Fatal(err)
	}
	body := `{"pack":"moments","product":"sample-a","topic":"新年","driver":"gpt-image"}`
	st, it, raw := materialsStart(t, h, alice, body)
	if st != http.StatusAccepted {
		t.Fatalf("first = %d %s", st, raw)
	}
	materialsWait(t, h, alice, it.ID)
	st, _, raw = materialsStart(t, h, alice, body)
	if st != http.StatusTooManyRequests || !strings.Contains(raw, `"daily_limit"`) || !strings.Contains(raw, "1/1") {
		t.Fatalf("over the limit = %d %s", st, raw)
	}
	// the re-draw is an image too
	st, _, _ = materialsStart(t, h, alice, `{"from":"`+it.ID+`","driver":"seedream"}`)
	if st != http.StatusTooManyRequests {
		t.Fatalf("re-draw over the limit = %d", st)
	}
	// the two limits are apart
	vid, err := h.srv.materialsLimitOf(pAlice, store.MaterialVideo, time.Now())
	if err != nil || vid.Limit != 0 || vid.Used != 0 {
		t.Fatalf("video limit = %+v, %v", vid, err)
	}
	for _, bad := range []string{"-1", "x", "1.5"} {
		if _, why := hubSettings[MaterialsDailyVideosKey].check(h.srv, bad); why == "" {
			t.Errorf("%s = %q accepted", MaterialsDailyVideosKey, bad)
		}
	}
	// tomorrow (Beijing) is a new day
	tomorrow := materialsDayStart(time.Now()).AddDate(0, 0, 1).Add(time.Minute)
	if l, _ := h.srv.materialsLimitOf(pAlice, store.MaterialImage, tomorrow); l.Used != 0 {
		t.Fatalf("tomorrow's count = %d", l.Used)
	}
}

// A section whose facts are missing is not generated and is named; with no
// positioning nothing is; a number the facts and topic lack is sent back,
// then refused.
func TestMaterialsFactsMissing(t *testing.T) {
	group, _ := materialPackOf("group")
	full := materialProduct{ID: "x", Name: "X", Positioning: &materialFact{Value: "定位", Source: "s"},
		SellingPoints: []materialFact{{Value: "快", Source: "s"}}, Prices: []materialFact{{Value: "¥49/月", Source: "s"}},
		URL: &materialFact{Value: "https://x.example", Source: "s"}}
	secs, miss, ok := materialPlan(group, full)
	if !ok || len(secs) != 4 || len(miss) != 0 {
		t.Fatalf("full facts: %d sections, missing %+v, ok %v", len(secs), miss, ok)
	}
	noPrice := full
	noPrice.Prices, noPrice.URL = nil, nil
	secs, miss, ok = materialPlan(group, noPrice)
	if !ok || len(secs) != 2 || len(miss) != 2 || miss[0].Section != "price" || miss[1].Section != "cta" {
		t.Fatalf("no price: %d sections, missing %+v", len(secs), miss)
	}
	sys, user := materialPrompts("示例品牌", group, noPrice, secs, "年会")
	if strings.Contains(user, "price") || strings.Contains(user, "¥49") || !strings.Contains(sys, "「示例品牌」") {
		t.Fatalf("a missing fact's section reached the prompt:\n%s", user)
	}
	if sys, _ = materialPrompts("", group, noPrice, secs, "年会"); strings.Contains(sys, "「") {
		t.Fatalf("no brand, yet the prompt signs one: %s", sys)
	}
	noPos := full
	noPos.Positioning = nil
	if _, miss, ok = materialPlan(group, noPos); ok || miss[0].Needs[0] != "positioning" {
		t.Fatalf("no positioning: ok %v, %+v", ok, miss)
	}

	// numbers: from the facts used or the topic only
	secs, _, _ = materialPlan(group, full)
	allowed := materialFactLines(full, secs) + "\n2027 年会"
	c := materialCopy{Title: "年会", Sections: map[string]string{"messages": "1. 只要 ¥49/月\n2. 2027 年会见"}}
	if s := materialsStrayNumbers(c, allowed); len(s) != 0 {
		t.Fatalf("allowed numbers flagged: %v", s)
	}
	c.Sections["messages"] += "\n已有 300 家企业、满意度 99.5%"
	if s := materialsStrayNumbers(c, allowed); len(s) != 2 || s[0] != "300" || s[1] != "99.5" {
		t.Fatalf("made-up numbers = %v", s)
	}

	// end to end: a stray number once is rewritten, twice is refused
	h := materialsHarness(t)
	materialsOpen(t, h)
	newMaterialsVendors(t, h)
	alice := personCookie(pAlice, "alice")
	stray := `{"title":"活页","sections":{"post":"已有 3000 家企业在用"},"image_prompt":"desk"}`
	calls := materialsCopyStub(h, stray, materialsGoodCopy)
	_, it, _ := materialsStart(t, h, alice, `{"pack":"moments","product":"sample-a","topic":"新年","driver":"gpt-image"}`)
	if f := materialsWait(t, h, alice, it.ID); f.State != store.MaterialDone || calls.Load() != 2 {
		t.Fatalf("rewritten once = %+v (calls %d)", f, calls.Load())
	}
	calls = materialsCopyStub(h, stray)
	_, it, _ = materialsStart(t, h, alice, `{"pack":"moments","product":"sample-a","topic":"新年","driver":"gpt-image"}`)
	if f := materialsWait(t, h, alice, it.ID); f.State != store.MaterialFailed || !strings.Contains(f.Error, "3000") || calls.Load() != 2 {
		t.Fatalf("refused = %+v (calls %d)", f, calls.Load())
	}
}

// The fact book: never in the repo — the setting, else the file; neither is
// 事实库未配置 (config says so, generate refuses). The placeholder parses, every
// product has a positioning and every fact a source.
func TestMaterialsFactsBook(t *testing.T) {
	raw, err := os.ReadFile(materialsFactsExample)
	if err != nil {
		t.Fatal(err)
	}
	b, err := parseMaterialFacts(raw)
	if err != nil || b.Version == "" || b.Brand == "" || len(b.Products) < 2 {
		t.Fatalf("placeholder = %+v, %v", b, err)
	}
	for _, p := range b.Products {
		facts := append(append(append([]materialFact{}, p.SellingPoints...), p.Prices...), p.Cases...)
		if p.Positioning != nil {
			facts = append(facts, *p.Positioning)
		}
		if p.URL != nil {
			facts = append(facts, *p.URL)
		}
		for _, f := range facts {
			if strings.TrimSpace(f.Value) == "" || strings.TrimSpace(f.Source) == "" {
				t.Errorf("%s: a fact without its value or source: %+v", p.ID, f)
			}
		}
	}
	for _, bad := range []string{"x", `{"products":[]}`, `{"products":[{"id":"a"}]}`, `{"products":[{"id":"a","name":"A"},{"id":"a","name":"B"}]}`,
		`{"products":[{"id":"a","name":"` + strings.Repeat("长", materialsFactsMax) + `"}]}`} {
		if _, why := hubSettings[MaterialsFactsKey].check(nil, bad); why == "" {
			t.Errorf("%s accepted %.40q", MaterialsFactsKey, bad)
		}
	}

	h := materialsHarness(t)
	materialsOpen(t, h)
	newMaterialsVendors(t, h)
	alice := personCookie(pAlice, "alice")
	config := func() map[string]any {
		r := chatDo(t, h, "GET", "/v1/materials/config", alice, nil, "")
		var c map[string]any
		_ = json.NewDecoder(r.Body).Decode(&c)
		return c
	}
	if c := config(); c["facts_configured"] != true || c["brand"] != "示例品牌" {
		t.Fatalf("with the setting: configured %v, brand %v", c["facts_configured"], c["brand"])
	}
	// no setting, no file: unconfigured, said, nothing made
	if err := h.srv.Store.SetFleetSetting(MaterialsFactsKey, "", time.Now()); err != nil {
		t.Fatal(err)
	}
	if c := config(); c["facts_configured"] != false || len(c["products"].([]any)) != 0 {
		t.Fatalf("unconfigured: %v / %v", c["facts_configured"], c["products"])
	}
	st, _, body := materialsStart(t, h, alice, `{"pack":"moments","product":"sample-a","topic":"t","driver":"gpt-image"}`)
	if st != http.StatusServiceUnavailable || !strings.Contains(body, `"facts_unset"`) || !strings.Contains(body, "事实库未配置") {
		t.Fatalf("generate with no book = %d %s", st, body)
	}
	// the mounted file
	env := h.srv.MaterialsEnv
	h.srv.MaterialsEnv = func(k string) string {
		if k == "CCQUOTA_MATERIALS_FACTS_FILE" {
			return materialsFactsExample
		}
		return env(k)
	}
	if c := config(); c["facts_configured"] != true || len(c["products"].([]any)) != len(b.Products) {
		t.Fatalf("from the file: %v", c["facts_configured"])
	}
	for _, p := range materialPacks {
		if p.Width <= 0 || p.Height <= 0 || len(p.Sections) == 0 {
			t.Errorf("pack %s", p.Key)
		}
		floor := false
		for _, s := range p.Sections {
			floor = floor || (len(s.Needs) == 1 && s.Needs[0] == "positioning")
		}
		if !floor {
			t.Errorf("pack %s has no section the positioning alone can write", p.Key)
		}
	}
}
