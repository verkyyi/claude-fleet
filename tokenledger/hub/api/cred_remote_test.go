package api

import (
	"context"
	"crypto/ed25519"
	"encoding/base64"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate/corestore"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate/server"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// remoteCore is a credential gateway core on its own store, the hub its
// caller with every scope; the hub's handler is rebuilt so the remote-mode
// gates are in its chain.
func remoteCore(t *testing.T, h *harness) (*store.Store, *httptest.Server) {
	t.Helper()
	st, err := store.Open(filepath.Join(t.TempDir(), "core.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { st.Close() })
	if err := st.EnsureNodes(); err != nil {
		t.Fatal(err)
	}
	pub, priv, _ := ed25519.GenerateKey(nil)
	now := time.Now()
	if err := st.PutCredgateCaller(corestore.Caller{ID: "hub", PublicKey: base64.StdEncoding.EncodeToString(pub),
		Scopes: credgate.AllScopes, Subjects: []string{"p:*", "svc:*", "m:*", "org:*"}, Enabled: true}, now); err != nil {
		t.Fatal(err)
	}
	key, _, err := credgate.MintCallerKey(st, "hub", nil, now)
	if err != nil {
		t.Fatal(err)
	}
	core := httptest.NewServer(server.New(server.Config{ID: "credgate-test", Store: st, SessionKey: make([]byte, 32), Logf: t.Logf}))
	t.Cleanup(core.Close)
	rem, err := credgate.NewRemote(credgate.RemoteConfig{URL: core.URL, Key: key, CallerID: "hub", SignKey: priv, Audience: "credgate-test",
		Retries: -1, Timeout: 2 * time.Second, Logf: t.Logf})
	if err != nil {
		t.Fatal(err)
	}
	h.srv.CredRemote = rem
	h.http.Close()
	h.http = httptest.NewServer(h.srv.Handler())
	return st, core
}

// TestCredPushGate (§7 ③c ActivateCredPolicy): an admin's policy write
// reaches the core in the same request; a core that does not take it undoes
// the write and fails it.
func TestCredPushGate(t *testing.T) {
	h, _, _ := policyRig(t)
	core, srv := remoteCore(t, h)
	key := TrialCredAllowKey
	if code, out := h.post(t, "/v1/fleet/settings", map[string]any{"key": key, "value": `"*"`}); code != http.StatusOK {
		t.Fatal(code, out)
	}
	if d, err := core.CredgatePolicy(key); err != nil || d == nil || d.Body != `"*"` {
		t.Fatalf("the core has %+v %v", d, err)
	}
	if d, _ := core.CredgatePolicy(credgate.PolicyModeKey); d == nil {
		t.Fatal("no mode document pushed")
	}
	// an unchanged reconcile pushes nothing
	before, _ := core.CredgatePolicy(key)
	if err := h.srv.PushCredDocs(context.Background()); err != nil {
		t.Fatal(err)
	}
	if after, _ := core.CredgatePolicy(key); after.Version != before.Version {
		t.Fatalf("an unchanged document was pushed again: %d → %d", before.Version, after.Version)
	}
	// the core goes away: the write fails and is undone
	srv.Close()
	code, out := h.post(t, "/v1/fleet/settings", map[string]any{"key": key, "value": `[]`})
	if code != http.StatusServiceUnavailable || out["error"] != CredgatePushFailed {
		t.Fatalf("a write the core did not take: %d %v", code, out)
	}
	settings, _ := h.srv.Store.FleetSettings()
	if settings[key] != `"*"` {
		t.Fatalf("the failed write stayed: %q", settings[key])
	}
}

// TestCredRemoteRoutesOff: with a remote core the service door's pass and
// lease answer 503; embedded they do not reach that gate at all.
func TestCredRemoteRoutesOff(t *testing.T) {
	h, _, _ := policyRig(t)
	for _, p := range []string{SvcPassPath, SvcCredentialsPath} {
		req, _ := http.NewRequest(http.MethodPost, h.http.URL+p, nil)
		res, err := h.http.Client().Do(req)
		if err != nil {
			t.Fatal(err)
		}
		res.Body.Close()
		if res.StatusCode == http.StatusServiceUnavailable {
			t.Fatalf("embedded %s: 503", p)
		}
	}
	remoteCore(t, h)
	for _, p := range []string{SvcPassPath, SvcPassRenewPath, SvcCredentialsPath} {
		req, _ := http.NewRequest(http.MethodPost, h.http.URL+p, nil)
		res, err := h.http.Client().Do(req)
		if err != nil {
			t.Fatal(err)
		}
		res.Body.Close()
		if res.StatusCode != http.StatusServiceUnavailable {
			t.Fatalf("remote %s: %d", p, res.StatusCode)
		}
	}
}
