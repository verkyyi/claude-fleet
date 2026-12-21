package api

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"image"
	"image/color"
	"image/jpeg"
	"image/png"
	"math/rand"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

var (
	bigPNGOnce sync.Once
	bigPNG     []byte
)

// materialsBigPNG is what a vendor answered in production: a 2048² PNG of
// about 6 MB (noise on top, a gradient below, a transparent corner).
func materialsBigPNG(t *testing.T) []byte {
	t.Helper()
	bigPNGOnce.Do(func() {
		const n = 2048
		im := image.NewNRGBA(image.Rect(0, 0, n, n))
		rnd := rand.New(rand.NewSource(1))
		for y := 0; y < n; y++ {
			for x := 0; x < n; x++ {
				var c color.NRGBA
				switch {
				case x < 64 && y < 64:
					c = color.NRGBA{0, 0, 0, 0} // transparent: laid on white
				case y < n/2:
					c = color.NRGBA{uint8(rnd.Intn(256)), uint8(rnd.Intn(256)), uint8(rnd.Intn(256)), 255}
				default:
					c = color.NRGBA{uint8(x / 8), uint8(y / 8), 128, 255}
				}
				im.SetNRGBA(x, y, c)
			}
		}
		var buf bytes.Buffer
		if err := png.Encode(&buf, im); err != nil {
			panic(err)
		}
		bigPNG = buf.Bytes()
	})
	if len(bigPNG) < materialsPGBytesMax {
		t.Fatalf("fixture PNG is %d bytes; it must be over the database's %d to mean anything", len(bigPNG), materialsPGBytesMax)
	}
	return bigPNG
}

func TestMaterialsImageBounds(t *testing.T) {
	for _, c := range []struct{ iw, ih, cw, ch, w, h int }{
		{2048, 2048, 1080, 1440, 2048, 2048}, // 2×1440 = 2880 > 2048: the 2048 cap
		{2048, 2048, 900, 383, 1800, 1800},   // 2×900 = 1800
		{1536, 2048, 1080, 1920, 1536, 2048},
		{4096, 2048, 1080, 1080, 2048, 1024},
		{1024, 1024, 900, 383, 1024, 1024}, // never scaled up
		{3000, 1000, 0, 0, 2048, 683},      // no canvas: the 2048 cap
	} {
		if w, h := materialImageBounds(c.iw, c.ih, c.cw, c.ch); w != c.w || h != c.h {
			t.Errorf("%d×%d for %d×%d = %d×%d, want %d×%d", c.iw, c.ih, c.cw, c.ch, w, h, c.w, c.h)
		}
	}
}

// The 6 MB PNG comes out a JPEG the database keeps, sized for each pack.
func TestMaterialsImageNormalize(t *testing.T) {
	raw := materialsBigPNG(t)
	for _, p := range materialPacks {
		out, err := materialNormalize(materialImage{Data: raw, Mime: "image/png", Model: "m", CostUSD: 0.1}, p.Width, p.Height)
		if err != nil {
			t.Fatalf("%s: %v", p.Key, err)
		}
		if out.Mime != "image/jpeg" || out.Model != "m" || out.CostUSD != 0.1 {
			t.Fatalf("%s: %+v", p.Key, out)
		}
		if len(out.Data) > materialImageKeepMax || len(out.Data) >= materialsPGBytesMax {
			t.Fatalf("%s: %d bytes", p.Key, len(out.Data))
		}
		im, err := jpeg.Decode(bytes.NewReader(out.Data))
		if err != nil {
			t.Fatalf("%s: not a JPEG: %v", p.Key, err)
		}
		w, h := materialImageBounds(2048, 2048, p.Width, p.Height)
		if b := im.Bounds(); b.Dx() != w || b.Dy() != h || max(w, h) > 2048 || max(w, h) > 2*max(p.Width, p.Height) {
			t.Fatalf("%s: %v, want %d×%d", p.Key, b, w, h)
		}
		if r, g, b, _ := im.At(2, 2).RGBA(); r>>8 < 240 || g>>8 < 240 || b>>8 < 240 {
			t.Fatalf("%s: transparent corner = %d,%d,%d, want white", p.Key, r>>8, g>>8, b>>8)
		}
	}
	if _, err := materialNormalize(materialImage{Data: []byte("not an image"), Mime: "image/webp"}, 1080, 1080); err == nil {
		t.Fatal("an undecodable image was kept")
	}
}

// Every driver's answer goes through the same step: generate re-encodes it.
func TestMaterialsEveryDriverNormalizes(t *testing.T) {
	raw := materialsBigPNG(t)
	s := &Server{}
	for _, d := range materialDrivers {
		d.readyFn = func(*Server, string) (bool, string) { return true, "" }
		d.run = func(context.Context, *Server, materialDriver, materialImageReq) (materialImage, error) {
			return materialImage{Data: raw, Mime: "image/png", Model: d.Name}, nil
		}
		img, err := d.generate(context.Background(), s, materialImageReq{Width: 900, Height: 383})
		if err != nil {
			t.Fatalf("%s: %v", d.Name, err)
		}
		cfg, err := jpeg.DecodeConfig(bytes.NewReader(img.Data))
		if err != nil || img.Mime != "image/jpeg" || cfg.Width != 1800 || cfg.Height != 1800 || len(img.Data) >= materialsPGBytesMax {
			t.Fatalf("%s: %s %+v (%d bytes) %v", d.Name, img.Mime, cfg, len(img.Data), err)
		}
	}
}

// Production's failure, end to end: Gemini answers 6 MB, the hub has no
// bucket — the piece is kept, and its download is the JPEG.
func TestMaterialsBigImageKeptWithoutBucket(t *testing.T) {
	h := materialsHarness(t)
	materialsOpen(t, h)
	newMaterialsVendors(t, h)
	big := base64.StdEncoding.EncodeToString(materialsBigPNG(t))
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_ = json.NewEncoder(w).Encode(map[string]any{"data": []map[string]any{{"b64_json": big}}})
	}))
	t.Cleanup(ts.Close)
	if err := h.srv.Store.SetFleetSetting(MaterialsOpenRouterURLKey, ts.URL, time.Now()); err != nil {
		t.Fatal(err)
	}
	materialsCopyStub(h, materialsGoodCopy)
	alice := personCookie(pAlice, "alice")
	st, it, raw := materialsStart(t, h, alice, `{"pack":"moments","product":"sample-a","topic":"新年活动","driver":"gemini-image"}`)
	if st != http.StatusAccepted {
		t.Fatalf("generate = %d %s", st, raw)
	}
	done := materialsWait(t, h, alice, it.ID)
	if done.State != store.MaterialDone {
		t.Fatalf("finished = %+v", done)
	}
	a := chatDo(t, h, "GET", done.Asset+"?download=1", alice, nil, "")
	var body bytes.Buffer
	_, _ = body.ReadFrom(a.Body)
	cfg, err := jpeg.DecodeConfig(bytes.NewReader(body.Bytes()))
	if a.StatusCode != 200 || a.Header.Get("Content-Type") != "image/jpeg" || err != nil || cfg.Width != 2048 ||
		!strings.HasSuffix(strings.TrimSuffix(a.Header.Get("Content-Disposition"), `"`), ".jpg") {
		t.Fatalf("download = %d %s %+v %v (%s)", a.StatusCode, a.Header.Get("Content-Type"), cfg, err, a.Header.Get("Content-Disposition"))
	}
}
