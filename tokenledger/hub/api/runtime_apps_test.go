package api

import (
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"
)

func TestRuntimeRegisteredApps(t *testing.T) {
	h, _ := runtimeRig(t)
	s := h.srv
	const clientSecret = "unit-app-secret-only"
	const clientID = "fixture-registered-client"
	n := 0
	for _, p := range s.runtimePresetViews() {
		if !p.Registered {
			continue
		}
		n++
		t.Run(p.ID, func(t *testing.T) {
			provider, ok := runtimeProviderFor(p.ID)
			if !ok || !p.SetupRequired {
				t.Fatal("unexpected active application")
			}
			setup := map[string]any{"action": "runtime_connect", "id": p.ID, "preset": p.ID, "auth": "oauth"}
			runtimeBrowser(t, s, pAlice, runtimePath, setup, 400)
			s.RuntimeApps = map[string]RuntimeApp{provider.App: {ID: clientID, Secret: clientSecret}}
			defer func() { s.RuntimeApps = nil }()
			runtimeClean(t, s.runtimePresetViews(), clientSecret, clientID)
			var f runtimeFixture
			s.runtimeTransport = runtimeRT(func(r *http.Request) (*http.Response, error) {
				switch r.URL.String() {
				case provider.Token:
					defer r.Body.Close()
					if r.Method != "POST" || r.ParseForm() != nil || r.PostForm.Get("client_id") != clientID || r.PostForm.Get("client_secret") != clientSecret || r.PostForm.Get("code_verifier") == "" || r.PostForm.Get("code") != "test-code" {
						return nil, fmt.Errorf("unexpected token request")
					}
					rec := httptest.NewRecorder()
					_ = json.NewEncoder(rec).Encode(map[string]any{"access_token": runtimeFakeKey, "refresh_token": "fixture-refresh", "token_type": "Bearer", "expires_in": 3600, "scope": provider.Scope})
					return rec.Result(), nil
				case p.URL:
					copy := r.Clone(r.Context())
					copy.URL, _ = url.Parse("https://tools.example.org/mcp")
					return f.RoundTrip(copy)
				}
				return nil, fmt.Errorf("unexpected discovery or registration")
			})
			started := runtimeAction(t, h, pAlice, setup)
			ticket := started["ticket"]
			begin := runtimeAction(t, h, pAlice, map[string]any{"action": "runtime_test", "ticket": ticket, "authorize": true})
			runtimeClean(t, begin, clientSecret)
			authorize, err := url.Parse(asString(begin["authorize"]))
			if err != nil {
				t.Fatal(err)
			}
			q := authorize.Query()
			authorize.RawQuery = ""
			if authorize.String() != provider.Authorize || q.Get("client_id") != clientID || q.Get("scope") != provider.Scope || q.Get("code_challenge_method") != "S256" || q.Get("state") == "" || q.Get("redirect_uri") != s.FleetPublicURL+runtimeCallback {
				t.Fatal("unbound authorization")
			}
			if provider.App == "google" && (q.Get("access_type") != "offline" || !strings.HasSuffix(provider.Scope, ".readonly")) {
				t.Fatal("Google setup")
			}
			if runtimeScopeOK(p.ID, provider.Scope+" unrelated:write") {
				t.Fatal("extra scopes")
			}
			cb := runtimeCallback + "?state=" + q.Get("state") + "&code=test-code"
			runtimeBrowser(t, s, pAlice, cb, nil, 303)
			review := runtimeAction(t, h, pAlice, map[string]any{"action": "runtime_test", "ticket": ticket})
			runtimeClean(t, review, clientSecret)
			entry := review["catalog"].([]any)[0].(map[string]any)
			runtimeAction(t, h, pAlice, map[string]any{"action": "runtime_confirm", "ticket": ticket, "tools": map[string]any{"find": entry["digest"]}})
			d, e := s.runtimeLoad(pAlice)
			if e != nil || d.Connections[p.ID].OAuth.ClientSecret != "" {
				t.Fatal("app secret persisted")
			}
			runtimeAction(t, h, pAlice, map[string]any{"action": "runtime_test", "id": p.ID})
			s.RuntimeApps = nil
			runtimeBrowser(t, s, pAlice, runtimePath, map[string]any{"action": "runtime_test", "id": p.ID}, 400)
			runtimeAction(t, h, pAlice, map[string]any{"action": "runtime_disconnect", "id": p.ID})
		})
	}
	if n != 10 {
		t.Fatal("expected ten registered presets")
	}
}
