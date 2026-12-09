package api

import (
	"context"
	"crypto/ed25519"
	"encoding/base64"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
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
	h.http.Close()
	h.srv.CredRemote = rem // with the old server gone: no handler reads it now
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
	if msg, _ := out["message"].(string); strings.Contains(msg, key) || strings.Contains(msg, "policy") || strings.Contains(msg, "stamps") {
		t.Fatalf("the caller is told the documents' details: %q", msg) // they go to the hub's log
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

// TestCredTxnRemote (§7 ③c «跨边界的事务»): the ledger reaches the hub by
// id, once; a retired endpoint's passes are revoked on the core, retried
// until the core takes it; a re-key moves the core's rows first and a core
// that does not answer leaves both sides where they were.
func TestCredTxnRemote(t *testing.T) {
	h, _, _ := policyRig(t)
	core, srv := remoteCore(t, h)
	ctx := context.Background()
	now := time.Now().UTC().Truncate(time.Second)

	// the ledger
	for i := 0; i < 3; i++ {
		if err := core.AddPoolUsage(store.PoolUsage{Principal: pBob, Provider: "claude", In: 10, Out: 5, Requests: 1, At: now}); err != nil {
			t.Fatal(err)
		}
	}
	h.srv.CredgateLedgerTick(ctx)
	h.srv.CredgateLedgerTick(ctx)
	want, _ := core.PoolUsageAfter(0, 0)
	got, err := h.srv.Store.PoolUsageAfter(0, 0)
	if err != nil || len(got) != len(want) || len(got) != 3 {
		t.Fatalf("the hub's ledger: %d rows, the core's %d (%v)", len(got), len(want), err)
	}
	for i := range got {
		if got[i].ID != want[i].ID || got[i].Principal != want[i].Principal || got[i].In != want[i].In {
			t.Fatalf("row %d: %+v ≠ %+v", i, got[i], want[i])
		}
	}

	// the retire: a pass of the endpoint on the core
	ep := enrollAsID(t, h, "carol-mac-d", "mac-d", "carol")
	pass := store.SessionCred{ID: "sc_retire", PrincipalID: pBob, WorkerID: "w", Machine: "mac-d", EndpointID: ep,
		Providers: []string{"claude"}, IssuedAt: now, ExpiresAt: now.Add(time.Hour)}
	if err := core.AddSessionCred(pass); err != nil {
		t.Fatal(err)
	}
	live := func() int {
		n, err := core.LiveEndpointSessionCreds(ep, now.Add(time.Minute), now)
		if err != nil {
			t.Fatal(err)
		}
		return n
	}
	if _, err := h.srv.Store.RetireEndpointAs(ep, "operator", "", now); err != nil {
		t.Fatal(err)
	}
	if live() != 1 {
		t.Fatal("the pass is not live before the sweep")
	}
	h.srv.CredgateRetireTick(ctx)
	if live() != 0 {
		t.Fatal("the sweep did not revoke the retired endpoint's pass")
	}
	cur, _ := h.srv.Store.FleetSettings()
	if cur[credgateRetireCursor] == "" {
		t.Fatal("the sweep did not move its cursor")
	}

	// the re-key
	to := "p:rekeyed"
	if _, err := h.srv.rekeyPrincipal(pBob, to, "", "test", now); err != nil {
		t.Fatal(err)
	}
	rows, _ := core.PoolUsageAfter(0, 0)
	for _, r := range rows {
		if r.Principal != to {
			t.Fatalf("the core kept a row of the old id: %+v", r)
		}
	}
	// the core goes away: a re-key fails and nothing moves on the hub
	srv.Close()
	if _, err := h.srv.rekeyPrincipal(to, "p:again", "", "test", now); err == nil {
		t.Fatal("a re-key the core did not take went through")
	}
	if _, err := h.srv.Store.PrincipalByLogin("bob"); err != nil {
		t.Fatalf("the hub lost the principal: %v", err)
	}
	if p, _ := h.srv.Store.PrincipalByLogin("bob"); p.ID != to {
		t.Fatalf("the hub moved without the core: %s", p.ID)
	}
	// a retire while the core is away is swept later: the cursor stays
	ep2 := enrollAsID(t, h, "dan-mac-e", "mac-e", "dan")
	if _, err := h.srv.Store.RetireEndpointAs(ep2, "operator", "", now.Add(time.Second)); err != nil {
		t.Fatal(err)
	}
	before, _ := h.srv.Store.FleetSettings()
	h.srv.CredgateRetireTick(ctx)
	after, _ := h.srv.Store.FleetSettings()
	if before[credgateRetireCursor] != after[credgateRetireCursor] {
		t.Fatal("the cursor moved past a revoke the core never took")
	}
}
