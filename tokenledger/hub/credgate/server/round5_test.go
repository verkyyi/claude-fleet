package server

import (
	"context"
	"encoding/json"
	"errors"
	"net"
	"net/http"
	"net/http/httptest"
	"reflect"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credvault"
)

// CRED-GATEWAY.md §7 ⑤b 第 6 条: the smaller items.

// TestTLSForwarded: behind TLS on another host, a request is answered only
// from a trusted proxy whose header says https — once, exactly; /healthz is
// answered to anyone.
func TestTLSForwarded(t *testing.T) {
	r := newRig(t)
	trusted, _ := ParseCIDRs("192.0.2.0/24")
	srv := New(Config{ID: coreID, Store: r.st, Vault: r.vault, SessionKey: make([]byte, 32), Logf: r.log.logf, Now: r.clk.now,
		TLSForwarded: true, TrustedProxies: trusted, ProxyHeader: "X-Scheme"})
	send := func(path, src string, hdr ...string) (int, string) {
		req := httptest.NewRequest(http.MethodPost, path, nil)
		req.RemoteAddr = src + ":5000"
		for _, v := range hdr {
			req.Header.Add("X-Scheme", v)
		}
		rec := httptest.NewRecorder()
		srv.ServeHTTP(rec, req)
		var m map[string]any
		_ = json.Unmarshal(rec.Body.Bytes(), &m)
		code, _ := m["code"].(string)
		return rec.Code, code
	}
	path := "/v1/gw/revocations/list"
	for _, c := range []struct {
		name string
		src  string
		hdr  []string
	}{
		{"an untrusted source saying https", "198.51.100.1", []string{"https"}},
		{"a trusted source saying nothing", "192.0.2.5", nil},
		{"a trusted source saying http", "192.0.2.5", []string{"http"}},
		{"a trusted source saying it twice", "192.0.2.5", []string{"https", "https"}},
	} {
		if st, code := send(path, c.src, c.hdr...); st != http.StatusForbidden || code != TLSNotForwarded {
			t.Errorf("%s: %d %s; want 403 %s", c.name, st, code, TLSNotForwarded)
		}
	}
	// through: the next gate answers (no key)
	if st, code := send(path, "192.0.2.5", "HTTPS"); st != http.StatusUnauthorized || code != credgate.KeyMissing {
		t.Errorf("a trusted proxy saying https: %d %s; want 401 %s", st, code, credgate.KeyMissing)
	}
	if st, _ := send("/healthz", "198.51.100.1"); st != http.StatusOK {
		t.Errorf("/healthz from anyone: %d", st)
	}
	// off by default: the rig's server answers any source
	req := httptest.NewRequest(http.MethodPost, path, nil)
	req.RemoteAddr = "198.51.100.1:5000"
	rec := httptest.NewRecorder()
	r.srv.ServeHTTP(rec, req)
	if rec.Code != http.StatusUnauthorized {
		t.Errorf("TLSForwarded off: %d", rec.Code)
	}
}

// TestVersionNeedsKey: /version names the core's id (every claim's
// audience) only to a key the core knows.
func TestVersionNeedsKey(t *testing.T) {
	r := newRig(t)
	hub := r.caller(t, "hub", credgate.AllScopes, hubSubjects, nil)
	get := func(key string) map[string]any {
		req, _ := http.NewRequest(http.MethodGet, r.ts.URL+"/version", nil)
		if key != "" {
			req.Header.Set("Authorization", "Bearer "+key)
		}
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		defer resp.Body.Close()
		var m map[string]any
		_ = json.NewDecoder(resp.Body).Decode(&m)
		return m
	}
	for name, key := range map[string]string{"no key": "", "a made-up key": madeUpKey("5eed0001"), "malformed": "fgk_x"} {
		if m := get(key); m["id"] != nil || m["caps"] != nil {
			t.Errorf("%s: %v carries the id or the caps", name, m)
		}
	}
	if m := get(hub.key); m["id"] != coreID {
		t.Errorf("a known key: %v", m)
	} else if caps, _ := m["caps"].([]any); len(caps) != len(credgate.CoreCaps) || caps[0] != credgate.CapLeaseProviders {
		t.Errorf("a known key: caps %v, want %v", m["caps"], credgate.CoreCaps)
	}
}

// TestDialGuard: a remote source is dialled only at a public address,
// checked at the dial — a loopback core named by its address or by a name
// that resolves to it is refused; an operator's CIDR lets it through.
func TestDialGuard(t *testing.T) {
	for _, c := range []struct {
		ip string
		ok bool
	}{
		{"8.8.8.8", true}, {"2606:4700::1111", true},
		{"127.0.0.1", false}, {"::1", false}, {"10.1.2.3", false}, {"172.16.0.1", false}, {"192.168.1.1", false}, // oss-ok: the private ranges the dial guard must refuse
		{"169.254.169.254", false}, {"100.64.0.1", false}, {"0.0.0.0", false}, {"fe80::1", false}, {"fd00:ec2::254", false}, // oss-ok: the private ranges the dial guard must refuse
		{"::ffff:127.0.0.1", false}, {"::ffff:169.254.169.254", false}, {"224.0.0.1", false},
	} {
		if got := DialAllowed(net.ParseIP(c.ip), nil); got != c.ok {
			t.Errorf("%s: allowed %v, want %v", c.ip, got, c.ok)
		}
	}
	allow, err := ParseCIDRs("10.0.0.0/8, 127.0.0.1")
	if err != nil {
		t.Fatal(err)
	}
	if !DialAllowed(net.ParseIP("10.9.9.9"), allow) || !DialAllowed(net.ParseIP("127.0.0.1"), allow) || DialAllowed(net.ParseIP("127.0.0.2"), allow) { // oss-ok: the private ranges the dial guard must refuse
		t.Fatal("an allowed CIDR")
	}

	var hits atomic.Int64
	lender := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) { hits.Add(1); w.WriteHeader(204) }))
	t.Cleanup(lender.Close)
	_, port, _ := net.SplitHostPort(lender.Listener.Addr().String())
	for _, u := range []string{lender.URL, "http://localhost:" + port} {
		if _, err := GuardedClient(nil).Get(u); !errors.Is(err, ErrDialRefused) {
			t.Errorf("%s: %v; want ErrDialRefused", u, err)
		}
	}
	resp, err := GuardedClient(allow).Get(lender.URL)
	if err != nil {
		t.Fatalf("an allowed loopback: %v", err)
	}
	resp.Body.Close()

	// the whole road: a borrowing core's lease of a source on a loopback
	// lender never reaches it; allowed, it does
	src := credvault.RemoteSource{URL: lender.URL, Key: madeUpKey("1e4de401"),
		CallerID: "borrower", SignKey: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=", Audience: "lender", Account: "a"}
	hits.Store(0)
	if _, err := (&credgate.RemoteSources{Client: GuardedClient(nil)}).LeaseRemote(context.Background(), credgate.Codex, src); err == nil || hits.Load() != 0 {
		t.Fatalf("a lease from a loopback lender: %v, %d requests reached it; want refused, none", err, hits.Load())
	}
	_, _ = (&credgate.RemoteSources{Client: GuardedClient(allow)}).LeaseRemote(context.Background(), credgate.Codex, src)
	if hits.Load() == 0 {
		t.Fatal("an allowed lender was never reached")
	}
}

// TestPanicAnswered (⑤b 第 8 条): a route that panics — here CodexSelect on
// arguments it indexes without checking — is answered 500 internal with a
// reference, the panic and its stack on the core's log under it; never a
// dropped connection, never «the vault is off».
func TestPanicAnswered(t *testing.T) {
	r := newRig(t)
	hub := r.caller(t, "hub", credgate.AllScopes, hubSubjects, nil)
	rt, _ := credgate.RouteOf("CodexSelect")
	// its zero arguments, as the hub's client would encode them
	m, _ := reflect.TypeOf((*credgate.Core)(nil)).Elem().MethodByName("CodexSelect")
	var args []any
	for i := 0; i < m.Type.NumIn(); i++ {
		if pt := m.Type.In(i); pt != reflect.TypeOf((*context.Context)(nil)).Elem() && pt != reflect.TypeOf(credgate.Claims{}) {
			args = append(args, reflect.Zero(pt).Interface())
		}
	}
	body, _ := json.Marshal(map[string]any{"args": args})
	st, out := r.do(t, hub, req{path: rt.Path, body: body, cl: credgate.Claims{Sub: "gh:1"}})
	ref, _ := out["ref"].(string)
	if st != http.StatusInternalServerError || out["code"] != Internal || out["message"] != credgate.InternalWord || ref == "" {
		t.Fatalf("a panicking route: %d %v; want 500 %s with a ref", st, out, Internal)
	}
	if log := r.log.String(); !strings.Contains(log, "credgate: ref="+ref+" CodexSelect panicked:") || !strings.Contains(log, "goroutine") {
		t.Fatalf("no log line with the panic and its stack under ref %s:\n%s", ref, log)
	}
}

// TestResultsBesideErrorOnlyRefresh (⑤b 第 8 条): a method's results travel
// beside its error only for Refresh (the secret it was given, which the vault
// stores again); any other method's refusal carries no results.
func TestResultsBesideErrorOnlyRefresh(t *testing.T) {
	if len(resultsWithErr) != 1 || !resultsWithErr["Refresh"] {
		t.Fatalf("resultsWithErr is %v; only Refresh", resultsWithErr)
	}
	if out, err := encodeOut(errors.New("no"), "a row"); out != nil || err == nil {
		t.Fatalf("encodeOut with an error: %v %v", out, err)
	}
	r := newRig(t)
	hub := r.caller(t, "hub", credgate.AllScopes, hubSubjects, nil)
	// RevokePass on an unknown id: the method returns a row and a refusal —
	// only the refusal crosses
	rt, _ := credgate.RouteOf("RevokePass")
	st, out := r.do(t, hub, req{path: rt.Path, body: []byte(`{"args":["sc_none","","op","test","2026-12-01T00:00:00Z"]}`)})
	if st != http.StatusOK || out["error"] == nil || out["out"] != nil {
		t.Fatalf("RevokePass refused: %d %v; want the error and no results", st, out)
	}
	// Refresh refused upstream: its results beside the error, as in process
	r.vault.Refresher = scrubbedRefresher{in: failingRefresher{}, s: r.srv}
	rt, _ = credgate.RouteOf("Refresh")
	st, out = r.do(t, hub, req{path: rt.Path, body: []byte(`{"args":["codex",{"refresh_token":"rt-x"}]}`)})
	if outs, _ := out["out"].([]any); st != http.StatusOK || out["error"] == nil || len(outs) != 2 {
		t.Fatalf("Refresh refused: %d %v; want the error and both results", st, out)
	}
}

// TestLiveEndpointPassesCoreClock (⑤b 第 8 条): the hub asks with its own
// now as the cutoff; a core whose clock runs ahead counts the pass it issued
// since the hub's clock read.
func TestLiveEndpointPassesCoreClock(t *testing.T) {
	r := newRig(t)
	hub := r.caller(t, "hub", credgate.AllScopes, hubSubjects, nil)
	core := r.remote(t, hub)
	push(t, core, credgate.PolicyModeKey, map[string]bool{"strict": false}, 1)
	push(t, core, "m:m1", credgate.MachinePolicy{Machine: "m1", Endpoints: []string{"ep1"}}, 1)
	if _, _, err := core.MintPass(credgate.Claims{Sub: "gh:1", WorkerID: "f/a", Machine: "m1", Endpoint: "ep1"},
		credgate.MintRequest{Providers: []string{credgate.Codex}, TTL: time.Hour}, r.clk.now()); err != nil {
		t.Fatal(err)
	}
	r.clk.add(time.Second)
	behind := func() time.Time { return r.clk.now().Add(-20 * time.Second) } // within the claims' skew
	slow, err := credgate.NewRemote(credgate.RemoteConfig{URL: r.ts.URL, Key: hub.key, CallerID: hub.id, SignKey: hub.priv,
		Audience: coreID, Now: behind, Logf: r.log.logf})
	if err != nil {
		t.Fatal(err)
	}
	if n, err := slow.LiveEndpointPasses("ep1", behind(), behind()); err != nil || n != 1 {
		t.Fatalf("a hub 20 s behind the core: %d %v; want the pass counted", n, err)
	}
}
