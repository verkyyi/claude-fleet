package api

import (
	"bytes"
	"log"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
)

// WeChat drops a kept connection without a word; a POST written onto it gets
// no answer. The gateway sends it once more on a new connection, and what it
// logs never carries the token (the wechat health check's 8%).
func TestWxGatewayResendsOnDeadConnection(t *testing.T) {
	var creates, drops atomic.Int32
	mux := http.NewServeMux()
	mux.HandleFunc("/internal/wx/token", func(w http.ResponseWriter, r *http.Request) {
		_, _ = w.Write([]byte(`{"access_token":"tok-SECRET","expires_at":0}`))
	})
	mux.HandleFunc("/cgi-bin/qrcode/create", func(w http.ResponseWriter, r *http.Request) {
		if creates.Add(1) == 1 {
			drops.Add(1)
			c, _, err := w.(http.Hijacker).Hijack()
			if err == nil {
				_ = c.Close()
			}
			return
		}
		_, _ = w.Write([]byte(`{"ticket":"t","url":"http://weixin.qq.com/q/x"}`))
	})
	srv := httptest.NewServer(mux)
	defer srv.Close()
	var buf bytes.Buffer
	prev := log.Writer()
	log.SetOutput(&buf)
	defer log.SetOutput(prev)
	g := &WxGateway{URL: srv.URL + "/internal/wx", Token: "gate", APIBase: srv.URL}
	u, err := g.qrCreate(t.Context(), wxHealthScene, wxSceneTTL)
	if err != nil || u == "" {
		t.Fatalf("qrCreate after a dropped connection: %q, %v", u, err)
	}
	if drops.Load() != 1 || creates.Load() != 2 {
		t.Fatalf("drops %d creates %d", drops.Load(), creates.Load())
	}
	if !strings.Contains(buf.String(), "answered on a new connection") || strings.Contains(buf.String(), "tok-SECRET") {
		t.Fatalf("log = %q", buf.String())
	}
	// Both tries dead: errWxDown, logged once, no token.
	mux2 := http.NewServeMux()
	mux2.HandleFunc("/internal/wx/token", func(w http.ResponseWriter, r *http.Request) {
		_, _ = w.Write([]byte(`{"access_token":"tok-SECRET","expires_at":0}`))
	})
	mux2.HandleFunc("/cgi-bin/qrcode/create", func(w http.ResponseWriter, r *http.Request) {
		c, _, _ := w.(http.Hijacker).Hijack()
		_ = c.Close()
	})
	srv2 := httptest.NewServer(mux2)
	defer srv2.Close()
	buf.Reset()
	g2 := &WxGateway{URL: srv2.URL + "/internal/wx", Token: "gate", APIBase: srv2.URL}
	if _, err := g2.qrCreate(t.Context(), wxHealthScene, wxSceneTTL); err == nil {
		t.Fatal("no error when WeChat never answers")
	}
	if !strings.Contains(buf.String(), "no answer") || strings.Contains(buf.String(), "tok-SECRET") {
		t.Fatalf("log = %q", buf.String())
	}
}
