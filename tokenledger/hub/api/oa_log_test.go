package api

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"
)

// The service account's message book: every send through 「二四 活页」 is
// reported to workbench's POST /internal/oa/log — off when unset, never in a
// send's way.

type fakeOABook struct {
	mu      sync.Mutex
	srv     *httptest.Server
	items   []map[string]any
	tokens  []string
	status  int
	posts   int
	hold    chan struct{} // non-nil: every POST waits on it
	rawBody []string
}

func newFakeOABook(t *testing.T) *fakeOABook {
	b := &fakeOABook{status: http.StatusOK}
	b.srv = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if b.hold != nil {
			<-b.hold
		}
		raw, _ := io.ReadAll(r.Body)
		var got struct {
			Items []map[string]any `json:"items"`
		}
		_ = json.Unmarshal(raw, &got)
		b.mu.Lock()
		defer b.mu.Unlock()
		b.posts++
		b.tokens = append(b.tokens, r.Header.Get("x-internal-token"))
		b.items = append(b.items, got.Items...)
		b.rawBody = append(b.rawBody, string(raw))
		w.WriteHeader(b.status)
	}))
	t.Cleanup(b.srv.Close)
	return b
}

// fakeOAWeChat is workbench's token + WeChat's send calls: errcode 0, or
// 43004 (they no longer follow) for openid "o-gone"; down = workbench 502.
type fakeOAWeChat struct {
	srv  *httptest.Server
	down bool
}

func oaGateway(t *testing.T, book *fakeOABook) (*WxGateway, *fakeOAWeChat) {
	f := &fakeOAWeChat{}
	mux := http.NewServeMux()
	mux.HandleFunc("/internal/wx/token", func(w http.ResponseWriter, r *http.Request) {
		if f.down || r.Header.Get("x-internal-token") != "gate-secret" {
			w.WriteHeader(http.StatusBadGateway)
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"access_token": "wxtok-1", "expires_at": time.Now().Add(2 * time.Hour).Unix()})
	})
	mux.HandleFunc("/cgi-bin/message/", func(w http.ResponseWriter, r *http.Request) {
		var body map[string]any
		_ = json.NewDecoder(r.Body).Decode(&body)
		if body["touser"] == "o-gone" {
			writeJSON(w, http.StatusOK, map[string]any{"errcode": 43004})
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"errcode": 0})
	})
	f.srv = httptest.NewServer(mux)
	t.Cleanup(f.srv.Close)
	g := &WxGateway{URL: f.srv.URL + "/internal/wx", Token: "gate-secret", APIBase: f.srv.URL}
	if book != nil {
		g.OALogURL = book.srv.URL + "/internal/oa/log"
	}
	return g, f
}

func TestOALogEverySend(t *testing.T) {
	book := newFakeOABook(t)
	g, _ := oaGateway(t, book)
	ctx := context.Background()
	if err := g.templateSend(withOAScene(ctx, "notice.review"), "o-tpl", "TPL1", "https://x/y", map[string]string{"thing1": "你好"}); err != nil {
		t.Fatal(err)
	}
	if err := g.customSend(ctx, "o-txt", "在吗"); err != nil {
		t.Fatal(err)
	}
	if err := g.customNews(withOAScene(ctx, "trial.turn"), "o-news", wxArticle{Title: "轮到你了", URL: "https://x", PicURL: "https://x/p.png"}); err != nil {
		t.Fatal(err)
	}
	if err := g.subscribeSend(ctx, "o-sub", "SUB1", "https://x/r", map[string]string{"phrase5": "已通过"}); err != nil {
		t.Fatal(err)
	}
	if err := g.customSend(ctx, "o-gone", "还在吗"); wxCode(err) != 43004 {
		t.Fatalf("refused send: %v", err)
	}
	if !g.oaLogWait(5, 3*time.Second) {
		t.Fatal("reports never posted")
	}
	book.mu.Lock()
	defer book.mu.Unlock()
	if len(book.items) != 5 {
		t.Fatalf("items = %d: %v", len(book.items), book.rawBody)
	}
	want := []struct{ openid, api, msgtype, scene string }{
		{"o-tpl", "template", "template", "notice.review"},
		{"o-txt", "custom", "text", "custom.text"},
		{"o-news", "custom", "news", "trial.turn"},
		{"o-sub", "bizsend", "subscribe", "subscribe"},
	}
	for i, w := range want {
		it := book.items[i]
		if it["openid"] != w.openid || it["api"] != w.api || it["msgtype"] != w.msgtype || it["scene"] != w.scene ||
			it["oa"] != "ersi" || it["dir"] != "out" || it["product"] != "tokenman" || it["ok"] != true {
			t.Fatalf("item %d = %v", i, it)
		}
		if _, err := time.Parse(time.RFC3339, it["at"].(string)); err != nil {
			t.Fatalf("item %d at = %v", i, it["at"])
		}
		pl, _ := it["payload"].(map[string]any)
		if pl["touser"] != w.openid {
			t.Fatalf("item %d payload = %v", i, pl)
		}
	}
	if it := book.items[4]; it["ok"] != false || it["errcode"] != float64(43004) {
		t.Fatalf("refused send reported as %v", it)
	}
	if pl := book.items[0]["payload"].(map[string]any); pl["template_id"] != "TPL1" || pl["url"] != "https://x/y" {
		t.Fatalf("template payload = %v", pl)
	}
	for _, tok := range book.tokens {
		if tok != "gate-secret" {
			t.Fatalf("gate header = %q", tok)
		}
	}
	for _, raw := range book.rawBody {
		if strings.Contains(raw, "wxtok-") || strings.Contains(raw, "access_token") {
			t.Fatalf("the access token reached the book: %s", raw)
		}
	}
}

func TestOALogOffSendsNothing(t *testing.T) {
	book := newFakeOABook(t)
	g, _ := oaGateway(t, nil)
	if err := g.customSend(context.Background(), "o-1", "hi"); err != nil {
		t.Fatal(err)
	}
	time.Sleep(50 * time.Millisecond)
	book.mu.Lock()
	defer book.mu.Unlock()
	if book.posts != 0 || g.oaQ != nil {
		t.Fatalf("off, yet %d posts", book.posts)
	}
}

func TestOALogNeverBlocksOrFailsASend(t *testing.T) {
	book := newFakeOABook(t)
	book.status = http.StatusInternalServerError
	book.hold = make(chan struct{})
	g, _ := oaGateway(t, book)
	start := time.Now()
	for i := 0; i < oaLogQueue+50; i++ { // past the queue: the rest are dropped
		if err := g.customSend(context.Background(), "o-1", "hi"); err != nil {
			t.Fatalf("send %d failed: %v", i, err)
		}
	}
	if d := time.Since(start); d > 10*time.Second {
		t.Fatalf("sends waited on the book: %v", d)
	}
	close(book.hold)
	if !g.oaLogWait(1, 3*time.Second) {
		t.Fatal("no report tried")
	}
}

func TestOALogUnansweredNotReported(t *testing.T) {
	book := newFakeOABook(t)
	g, wb := oaGateway(t, book)
	wb.down = true // no token ⇒ WeChat never asked
	if err := g.customSend(context.Background(), "o-1", "hi"); err == nil {
		t.Fatal("send through a down workbench succeeded")
	}
	time.Sleep(50 * time.Millisecond)
	book.mu.Lock()
	defer book.mu.Unlock()
	if book.posts != 0 {
		t.Fatalf("an unsent message was reported: %v", book.rawBody)
	}
}
