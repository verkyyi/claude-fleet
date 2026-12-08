package credgate

import (
	"context"
	"crypto/ed25519"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
)

// TestRemoteURL (③c security review, item 4): a remote core is reached over
// https, or plain http only on this computer — anything else refuses to start.
func TestRemoteURL(t *testing.T) {
	_, priv, _ := ed25519.GenerateKey(nil)
	for url, ok := range map[string]bool{
		"https://core.example":     true,
		"https://192.0.2.5:8790":   true,
		"http://127.0.0.1:8790":    true,
		"http://127.9.9.9:1":       true,
		"http://[::1]:8790":        true,
		"http://localhost:8790":    true,
		"http://core.example:8790": false,
		"http://192.0.2.5:8790":    false,
		"http://0.0.0.0:8790":      false,
		"http://localhost.evil:80": false,
		"ftp://127.0.0.1/":         false,
		"127.0.0.1:8790":           false,
	} {
		_, err := NewRemote(RemoteConfig{URL: url, Key: CallerKeyWord + "x", CallerID: "hub", SignKey: priv})
		if (err == nil) != ok {
			t.Errorf("%s: err %v, want ok=%v", url, err, ok)
		}
	}
}

// TestRemoteNoRedirect: a core answering with a redirect is not followed — the
// key and the claims never reach the host it names.
func TestRemoteNoRedirect(t *testing.T) {
	var reached atomic.Int32
	elsewhere := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "" || r.Header.Get(ClaimsHeader) != "" {
			reached.Add(1)
		}
	}))
	defer elsewhere.Close()
	core := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Redirect(w, r, elsewhere.URL+r.URL.Path, http.StatusTemporaryRedirect)
	}))
	defer core.Close()
	_, priv, _ := ed25519.GenerateKey(nil)
	var logged strings.Builder
	rem, err := NewRemote(RemoteConfig{URL: core.URL, Key: CallerKeyWord + "secret", CallerID: "hub", SignKey: priv,
		Retries: -1, Logf: func(f string, a ...any) { logged.WriteString(f) }})
	if err != nil {
		t.Fatal(err)
	}
	if err := rem.Call(context.Background(), "Revocations", nil, nil, []any{new([]CredRevocation)}); err == nil {
		t.Fatal("a redirect answered a call")
	}
	if reached.Load() != 0 {
		t.Fatal("the redirect carried the key or the claims to another host")
	}
}
