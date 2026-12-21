package matrender

import (
	"bytes"
	"context"
	"encoding/json"
	"image/png"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

// browser is a Chromium to render with: MATRENDER_CHROME, else one on PATH.
// None ⇒ the browser tests skip (the measuring is still tested on its own).
func browser(t *testing.T) string {
	if p := os.Getenv("MATRENDER_CHROME"); p != "" {
		return p
	}
	for _, n := range []string{"chromium", "chromium-browser", "google-chrome", "google-chrome-stable", "chrome-headless-shell"} {
		if p, err := exec.LookPath(n); err == nil {
			return p
		}
	}
	t.Skip("no Chromium here (set MATRENDER_CHROME)")
	return ""
}

func start(t *testing.T) *Renderer {
	r := &Renderer{ExecPath: browser(t)}
	if err := r.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(r.Close)
	return r
}

// One document: a canvas-sized PNG, no script run, no request out, and every
// text run measured with what it sits in.
func TestRenderMeasures(t *testing.T) {
	var hits atomic.Int32
	out := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) { hits.Add(1) }))
	defer out.Close()
	r := start(t)
	doc := `<!doctype html><html><head><meta charset="utf-8"><style>
html,body{margin:0;padding:0}
#c{position:relative;width:600px;height:400px;overflow:hidden;background:#123}
.t{position:absolute;left:20px;top:20px;width:200px;height:40px;overflow:hidden;font-size:30px;color:#fff;white-space:nowrap}
.s{position:absolute;left:20px;top:300px;font-size:12px;color:#fff}
.q{position:absolute;right:20px;bottom:20px;width:100px;height:100px;background:#fff}
</style><link rel="stylesheet" href="` + out.URL + `/x.css"></head><body>
<div id="c" data-role="canvas">
<div class="t" data-role="title">一行放不下的很长很长的标题文字</div>
<div class="s" data-role="text">small 小字</div>
<div class="q" data-role="qr"></div>
<img src="` + out.URL + `/a.png" alt="">
<p id="js" data-role="text">before</p>
<script>document.getElementById('js').textContent='script ran'</script>
</div></body></html>`
	ctx, cancel := context.WithTimeout(context.Background(), 60*time.Second)
	defer cancel()
	res, err := r.Render(ctx, Request{HTML: doc, Width: 600, Height: 400})
	if err != nil {
		t.Fatal(err)
	}
	img, err := png.Decode(bytes.NewReader(res.PNG))
	if err != nil {
		t.Fatal(err)
	}
	if b := img.Bounds(); b.Dx() != 600 || b.Dy() != 400 {
		t.Fatalf("png %v, want 600x400", b)
	}
	if hits.Load() != 0 {
		t.Fatalf("the page reached the network %d times", hits.Load())
	}
	var title, small, js []Text
	for _, x := range res.Layout.Texts {
		switch {
		case x.Role == "title":
			title = append(title, x)
		case strings.Contains(x.Text, "small"):
			small = append(small, x)
		case strings.Contains(x.Text, "before") || strings.Contains(x.Text, "script"):
			js = append(js, x)
		}
	}
	if len(js) != 1 || js[0].Text != "before" {
		t.Fatalf("script ran: %+v", js)
	}
	if len(title) != 1 || title[0].FontSize != 30 || title[0].Clip == nil || title[0].Rect.Right() <= title[0].Clip.Right() {
		t.Fatalf("title: %+v", title)
	}
	if len(small) != 1 || small[0].FontSize != 12 {
		t.Fatalf("small: %+v", small)
	}
	var qr *Element
	for i, e := range res.Layout.Elements {
		if e.Role == "qr" {
			qr = &res.Layout.Elements[i]
		}
	}
	if qr == nil || qr.Rect != (Rect{X: 480, Y: 280, W: 100, H: 100}) {
		t.Fatalf("qr: %+v", qr)
	}
}

// The handler: a bearer when a secret is set, the JSON round trip.
func TestHandler(t *testing.T) {
	r := start(t)
	srv := httptest.NewServer(Handler(r, "s3cret"))
	defer srv.Close()
	body, _ := json.Marshal(Request{HTML: `<div data-role="title" style="font-size:40px">标题</div>`, Width: 300, Height: 200})
	post := func(tok string) *http.Response {
		rq, _ := http.NewRequest(http.MethodPost, srv.URL+"/render", bytes.NewReader(body))
		if tok != "" {
			rq.Header.Set("Authorization", "Bearer "+tok)
		}
		resp, err := http.DefaultClient.Do(rq)
		if err != nil {
			t.Fatal(err)
		}
		return resp
	}
	if resp := post("wrong"); resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("wrong bearer: %d", resp.StatusCode)
	}
	resp := post(Token("s3cret"))
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("status %d", resp.StatusCode)
	}
	var res Result
	if err := json.NewDecoder(resp.Body).Decode(&res); err != nil {
		t.Fatal(err)
	}
	if len(res.PNG) == 0 || len(res.Layout.Texts) != 1 || res.Layout.Texts[0].Text != "标题" || res.Layout.Texts[0].FontSize != 40 {
		t.Fatalf("%+v", res.Layout)
	}
}

func TestUTF16Slice(t *testing.T) {
	if got := utf16Slice("a😀bc", 1, 3); got != "😀b" {
		t.Fatalf("%q", got)
	}
}
