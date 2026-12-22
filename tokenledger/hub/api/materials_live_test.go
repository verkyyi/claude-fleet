//go:build materialslive

package api

// The live run of 物料台 phase 2 (docs/dev/MATERIALS.md «二期 · 实测»): the hub's
// own code end to end — the copy, the design, codex-image, the fix round, the
// conversation — against a REAL Codex subscription and a REAL Chromium, with
// only the transport swapped: a shim stands where the cluster credential proxy
// would, forwarding /v1/proxy/codex/responses to a login's own credential proxy
// with that login's session credential. Never in CI (build tag materialslive).
//
//	MATERIALS_LIVE_PROXY  the login's proxy, e.g. http://127.0.0.1:18923
//	MATERIALS_LIVE_CRED   a file whose third tab field is the session credential
//	                      (fleet-session-cred.sh mint --provider codex --sid …)
//	MATERIALS_LIVE_FACTS  a fact book (JSON) — never the real one in a PR
//	MATERIALS_LIVE_OUT    where every version's PNG and record go
//	MATRENDER_CHROME      the browser
//	MATERIALS_LIVE_TEXT_MODELS / MATERIALS_LIVE_TEXT_EFFORT
//	                      fleet.materials.text_models / text_effort for the run
//	                      (unset = the defaults)
//
//	go test -tags materialslive -run TestMaterialsLive -timeout 60m ./api

import (
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/matrender"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

func TestMaterialsLive(t *testing.T) {
	proxy, credFile, factsFile, out, chrome := os.Getenv("MATERIALS_LIVE_PROXY"), os.Getenv("MATERIALS_LIVE_CRED"),
		os.Getenv("MATERIALS_LIVE_FACTS"), os.Getenv("MATERIALS_LIVE_OUT"), os.Getenv("MATRENDER_CHROME")
	if proxy == "" || credFile == "" || factsFile == "" || out == "" || chrome == "" {
		t.Skip("MATERIALS_LIVE_* / MATRENDER_CHROME not set")
	}
	raw, err := os.ReadFile(credFile)
	if err != nil {
		t.Fatal(err)
	}
	f := strings.Split(strings.TrimSpace(string(raw)), "\t")
	cred := f[len(f)-1]
	shim := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/v1/proxy/codex/responses" {
			http.NotFound(w, r)
			return
		}
		body, _ := io.ReadAll(r.Body)
		rq, _ := http.NewRequestWithContext(r.Context(), r.Method, strings.TrimRight(proxy, "/")+"/codex/responses", strings.NewReader(string(body)))
		rq.Header.Set("Content-Type", "application/json")
		rq.Header.Set("Accept", "text/event-stream")
		rq.Header.Set("Authorization", "Bearer "+cred)
		resp, err := http.DefaultClient.Do(rq)
		if err != nil {
			http.Error(w, err.Error(), 502)
			return
		}
		defer resp.Body.Close()
		if resp.StatusCode >= 400 {
			eb, _ := io.ReadAll(resp.Body)
			t.Logf("proxy %d: %.400s ← %.600s", resp.StatusCode, eb, body)
			w.WriteHeader(resp.StatusCode)
			_, _ = w.Write(eb)
			return
		}
		w.Header().Set("Content-Type", resp.Header.Get("Content-Type"))
		w.WriteHeader(resp.StatusCode)
		fl, _ := w.(http.Flusher)
		buf := make([]byte, 64<<10)
		for {
			n, err := resp.Body.Read(buf)
			if n > 0 {
				_, _ = w.Write(buf[:n])
				if fl != nil {
					fl.Flush()
				}
			}
			if err != nil {
				return
			}
		}
	}))
	defer shim.Close()

	ren := &matrender.Renderer{ExecPath: chrome, Slots: 3}
	if err := ren.Start(); err != nil {
		t.Fatal(err)
	}
	defer ren.Close()

	h := materialsHarness(t)
	materialsOpen(t, h)
	facts, err := os.ReadFile(factsFile)
	if err != nil {
		t.Fatal(err)
	}
	now := time.Now()
	set := map[string]string{MaterialsFactsKey: string(facts), MaterialsCredproxyURLKey: shim.URL, MaterialsDailyImagesKey: "50"}
	if v := os.Getenv("MATERIALS_LIVE_TEXT_MODELS"); v != "" {
		set[MaterialsTextModelsKey] = v
	}
	if v := os.Getenv("MATERIALS_LIVE_TEXT_EFFORT"); v != "" {
		set[MaterialsTextEffortKey] = v
	}
	for k, v := range set {
		if err := h.srv.Store.SetFleetSetting(k, v, now); err != nil {
			t.Fatal(err)
		}
	}
	h.srv.SessionCredKey = []byte("0123456789abcdef0123456789abcdef")
	h.srv.MaterialsSubCheck = func(string) (string, string) { return "ok", "" }
	h.srv.MaterialsRender = ren.Render
	h.srv.MaterialsHTTP = &http.Client{Timeout: 5 * time.Minute}
	alice := personCookie(pAlice, "alice")
	book, _ := h.srv.materialFacts()
	prod := book.Products[0].ID
	if err := os.MkdirAll(out, 0o755); err != nil {
		t.Fatal(err)
	}

	var mu sync.Mutex
	keep := func(name string, it materialItem) {
		mu.Lock()
		defer mu.Unlock()
		m, err := h.srv.Store.Material(pAlice, it.ID)
		if err != nil {
			t.Errorf("%s: %v", name, err)
			return
		}
		secs := 0.0
		if it.Finished != nil {
			secs = it.Finished.Sub(it.Created).Seconds()
		}
		rec := map[string]any{"item": it, "html": m.HTML, "seconds": secs, "text_in": m.TextIn, "text_out": m.TextOut}
		j, _ := json.MarshalIndent(rec, "", "  ")
		_ = os.WriteFile(filepath.Join(out, name+".json"), j, 0o644)
		if it.State == store.MaterialDone {
			if data, err := h.srv.materialsReadBytes(t.Context(), m.S3Key, m.Content, ""); err == nil {
				_ = os.WriteFile(filepath.Join(out, name+materialExt(m.Mime)), data, 0o644)
			}
			if m.BgFrom == m.ID {
				if data, err := h.srv.materialsReadBytes(t.Context(), m.BgKey, m.BgContent, ""); err == nil {
					_ = os.WriteFile(filepath.Join(out, name+"-bg"+materialExt(m.BgMime)), data, 0o644)
				}
			}
		}
		t.Logf("%s: %s mode=%s change=%s text=%s (%d in / %d out) %.0fs checks=%d reply=%q err=%q", name, it.State, it.Mode, it.Change,
			m.TextModel, m.TextIn, m.TextOut, secs, len(it.Checks), it.Reply, it.Error)
	}
	wait := func(id string) materialItem {
		deadline := time.Now().Add(14 * time.Minute)
		for {
			r := chatDo(t, h, "GET", "/v1/materials/item/"+id, alice, nil, "")
			var it materialItem
			_ = json.NewDecoder(r.Body).Decode(&it)
			r.Body.Close()
			if it.State != store.MaterialRunning || time.Now().After(deadline) {
				return it
			}
			time.Sleep(time.Second)
		}
	}
	post := func(path, body string) materialItem {
		r := chatDo(t, h, "POST", path, alice, materialsPost, body)
		b, _ := io.ReadAll(r.Body)
		var it materialItem
		_ = json.Unmarshal(b, &it)
		if r.StatusCode/100 != 2 {
			t.Fatalf("%s = %d %s", path, r.StatusCode, b)
		}
		return it
	}

	topic := os.Getenv("MATERIALS_LIVE_TOPIC")
	if topic == "" {
		topic = "新年团队版限时开通"
	}
	runs := []struct{ name, pack, mode string }{
		{"group-auto", "group", "auto"}, {"moments-mix", "moments", "mix"}, {"xhs-auto", "xhs", "auto"},
		{"mp-code", "mp", "code"}, {"tietu-auto", "tietu", "auto"}, {"moments-image", "moments", "image"},
	}
	// MATERIALS_LIVE_RUNS=name:pack:mode,… replaces the list
	if v := os.Getenv("MATERIALS_LIVE_RUNS"); v != "" {
		runs = runs[:0]
		for _, r := range strings.Split(v, ",") {
			if f := strings.Split(r, ":"); len(f) == 3 {
				runs = append(runs, struct{ name, pack, mode string }{f[0], f[1], f[2]})
			}
		}
	}
	if v := os.Getenv("MATERIALS_LIVE_TEXT_WAIT"); v != "" {
		if d, err := time.ParseDuration(v); err == nil {
			materialsTextWait = d
		}
	}
	if only := os.Getenv("MATERIALS_LIVE_ONLY"); only != "" {
		var keepRuns = runs[:0]
		for _, r := range runs {
			if strings.Contains(","+only+",", ","+r.name+",") {
				keepRuns = append(keepRuns, r)
			}
		}
		runs = keepRuns
	}
	done := map[string]materialItem{}
	var wg sync.WaitGroup
	for _, r := range runs {
		wg.Add(1)
		go func() {
			defer wg.Done()
			it := post("/v1/materials/generate", fmt.Sprintf(`{"pack":%q,"product":%q,"topic":%q,"driver":"codex-image","mode":%q}`, r.pack, prod, topic, r.mode))
			got := wait(it.ID)
			keep(r.name, got)
			mu.Lock()
			done[r.name] = got
			mu.Unlock()
		}()
	}
	wg.Wait()

	// a conversation on one piece: words and colours, then the size
	if os.Getenv("MATERIALS_LIVE_TALK") == "off" {
		return
	}
	start := os.Getenv("MATERIALS_LIVE_TALK")
	if start == "" {
		start = "xhs-auto"
	}
	v := done[start]
	if v.State != store.MaterialDone {
		t.Fatalf("%s did not finish: %s", start, v.Error)
	}
	for i, say := range []string{"标题再大一点、更醒目，整体换成深蓝配金色", "同一套改成朋友圈尺寸"} {
		it := post("/v1/materials/revise", fmt.Sprintf(`{"id":%q,"message":%q}`, v.ID, say))
		v = wait(it.ID)
		keep(fmt.Sprintf("%s-v%d", start, i+2), v)
		if v.State != store.MaterialDone {
			t.Fatalf("round %d failed: %s", i+2, v.Error)
		}
	}
}
