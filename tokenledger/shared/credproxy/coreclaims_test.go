package credproxy

import (
	"context"
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

// TestCoreSignerOffByDefault (⑤a): pointed at the hub — no signer — a callback
// carries exactly the bearer and the content type it always did; nothing set
// in the environment is no signer.
func TestCoreSignerOffByDefault(t *testing.T) {
	var got http.Header
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		got = r.Header.Clone()
		_, _ = w.Write([]byte(`{"valid":false}`))
	}))
	defer srv.Close()
	h := &HubResolver{URL: srv.URL, Token: "tok"}
	if _, err := h.Resolve(context.Background(), "fcp-h1.x", "claude"); err != nil {
		t.Fatal(err)
	}
	if got.Get(CoreClaimsHeader) != "" || got.Get("Authorization") != "Bearer tok" || got.Get("Content-Type") != "application/json" {
		t.Fatalf("headers to the hub: %v", got)
	}
	if s, err := coreSignerFromEnv(func(string) string { return "" }); s != nil || err != nil {
		t.Fatalf("an empty environment made a signer: %v %v", s, err)
	}
}

// TestCoreSignerSigns: pointed at the core, each of the four callbacks carries
// claims over its own method, path and body, issued by the proxy's caller id
// for the core's id, act proxy, ≤ 120 s, a fresh nonce each time.
func TestCoreSignerSigns(t *testing.T) {
	pub, priv, _ := ed25519.GenerateKey(nil)
	now := time.Unix(1_800_000_000, 0)
	type seen struct {
		path string
		body []byte
		tok  string
	}
	var all []seen
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		b := make([]byte, r.ContentLength)
		_, _ = r.Body.Read(b)
		all = append(all, seen{r.URL.Path, b, r.Header.Get(CoreClaimsHeader)})
		switch r.URL.Path {
		case UsagePath:
			_, _ = w.Write([]byte(`{"over":false}`))
		case FallbackPath:
			_, _ = w.Write([]byte(`{"ok":false}`))
		default:
			_, _ = w.Write([]byte(`{"valid":false}`))
		}
	}))
	defer srv.Close()
	h := &HubResolver{URL: srv.URL, Token: "fgk_x", Signer: &CoreSigner{Caller: "proxy", Audience: "core-1", Key: priv, Now: func() time.Time { return now }}}
	ctx := context.Background()
	_, _ = h.Resolve(ctx, "fcp-h1.x", "claude")
	_, _ = h.Rebind(ctx, "fcp-h1.x", "claude", "o", "a", 0)
	_, _ = h.Fallback(ctx, "fcp-h1.x", "claude", "m")
	_, _ = h.ReportUsage(ctx, Usage{Cred: "fcp-h1.x", Provider: "claude"})
	if len(all) != 4 {
		t.Fatalf("%d callbacks", len(all))
	}
	jtis := map[string]bool{}
	for _, s := range all {
		msg, sig, ok := strings.Cut(s.tok[len(coreClaimsPrefix):], ".")
		if !ok || !strings.HasPrefix(s.tok, coreClaimsPrefix) {
			t.Fatalf("%s: claims %q", s.path, s.tok)
		}
		rawSig, _ := base64.RawURLEncoding.DecodeString(sig)
		if !ed25519.Verify(pub, []byte(coreClaimsPrefix+msg), rawSig) {
			t.Fatalf("%s: the signature does not verify", s.path)
		}
		body, _ := base64.RawURLEncoding.DecodeString(msg)
		var c coreClaims
		if err := json.Unmarshal(body, &c); err != nil {
			t.Fatal(err)
		}
		hsh := sha256.Sum256([]byte("POST\x00" + s.path + "\x00" + string(s.body)))
		if c.Iss != "proxy" || c.Aud != "core-1" || c.Act != CoreActProxy || c.Iat != now.Unix() || c.Exp-c.Iat > 120 ||
			c.BH != base64.RawURLEncoding.EncodeToString(hsh[:]) || c.JTI == "" || jtis[c.JTI] {
			t.Fatalf("%s: claims %+v", s.path, c)
		}
		jtis[c.JTI] = true
	}
}

// TestCoreSignerEnv: the key and the caller together or not at all.
func TestCoreSignerEnv(t *testing.T) {
	seed := base64.StdEncoding.EncodeToString(make([]byte, 32))
	env := func(kv map[string]string) func(string) string { return func(k string) string { return kv[k] } }
	if s, err := coreSignerFromEnv(env(map[string]string{"CCQUOTA_CREDPROXY_CLAIMS_KEY": seed, "CCQUOTA_CREDPROXY_CALLER": "proxy"})); err != nil ||
		s == nil || s.Audience != "credgate" || s.Caller != "proxy" {
		t.Fatalf("key + caller: %+v %v", s, err)
	}
	for name, kv := range map[string]map[string]string{
		"key alone":     {"CCQUOTA_CREDPROXY_CLAIMS_KEY": seed},
		"caller alone":  {"CCQUOTA_CREDPROXY_CALLER": "proxy"},
		"core id alone": {"CCQUOTA_CREDPROXY_CORE_ID": "c"},
		"bad key":       {"CCQUOTA_CREDPROXY_CLAIMS_KEY": "!!", "CCQUOTA_CREDPROXY_CALLER": "proxy"},
	} {
		if s, err := coreSignerFromEnv(env(kv)); err == nil || s != nil {
			t.Errorf("%s: %+v %v", name, s, err)
		}
	}
}
