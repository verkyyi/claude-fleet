package server

import (
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
)

// The replay cache is the core's own table (CRED-GATEWAY.md §7 ⑤b,
// BREAK-IT credgate-replay-restart): a claim spent on one core process is
// refused by the next one on the same database, and by every other replica
// on it; one caller filling its own share is refused alone; a table that
// cannot be read refuses, never lets a claim through.

// TestReplayAcrossRestart: the same signed request, sent again to a core
// started over on the same database, is refused 401 claims_replay and not
// done twice.
func TestReplayAcrossRestart(t *testing.T) {
	r := newRig(t)
	w := r.caller(t, "hub", credgate.AllScopes, hubSubjects, nil)
	path := "/v1/gw/usage/record"
	body := []byte(`{"args":[{"principal":"gh:1","provider":"claude","in":10,"out":5,"requests":1,"at":"2026-12-01T00:00:00Z"}]}`)
	tok := r.sign(w, req{path: path, body: body})
	if code, out := r.do(t, w, req{path: path, body: body, token: tok}); code != http.StatusOK || out["error"] != nil {
		t.Fatalf("first: %d %v", code, out)
	}
	// the process ends; a new one starts on the same database
	r.ts.Close()
	r.srv = New(Config{ID: coreID, Store: r.st, Vault: r.vault, SessionKey: make([]byte, 32), Logf: r.log.logf, Now: r.clk.now})
	r.ts = httptest.NewServer(r.srv)
	t.Cleanup(r.ts.Close)
	if code, out := r.do(t, w, req{path: path, body: body, token: tok}); code != http.StatusUnauthorized || out["code"] != credgate.ClaimsReplay {
		t.Fatalf("a replay after the restart: %d %v; want 401 %s", code, out, credgate.ClaimsReplay)
	}
	if rows, _ := r.st.PoolUsageAfter(0, 0); len(rows) != 1 {
		t.Fatalf("%d rows; the replay was done again", len(rows))
	}
}

// TestReplayAcrossReplicas: two core processes on one database — a claim
// spent on one is refused on the other.
func TestReplayAcrossReplicas(t *testing.T) {
	r := newRig(t)
	w := r.caller(t, "hub", credgate.AllScopes, hubSubjects, nil)
	other := httptest.NewServer(New(Config{ID: coreID, Store: r.st, Vault: r.vault, SessionKey: make([]byte, 32), Logf: r.log.logf, Now: r.clk.now}))
	t.Cleanup(other.Close)
	path := "/v1/gw/revocations/list"
	tok := r.sign(w, req{path: path})
	if code, out := r.do(t, w, req{path: path, token: tok}); code != http.StatusOK {
		t.Fatalf("first, on replica A: %d %v", code, out)
	}
	first := r.ts
	r.ts = other
	defer func() { r.ts = first }()
	if code, out := r.do(t, w, req{path: path, token: tok}); code != http.StatusUnauthorized || out["code"] != credgate.ClaimsReplay {
		t.Fatalf("the same claim on replica B: %d %v; want 401 %s", code, out, credgate.ClaimsReplay)
	}
}

// TestReplayShareFull: a caller at its own share of the replay table is
// refused 429 claims_replay_full; every other caller — the hub, the proxy —
// goes on; the share frees as its claims run out.
func TestReplayShareFull(t *testing.T) {
	r := newRig(t)
	r.ts.Close()
	r.srv = New(Config{ID: coreID, Store: r.st, Vault: r.vault, SessionKey: make([]byte, 32), Logf: r.log.logf, Now: r.clk.now, ReplayMax: 3})
	r.ts = httptest.NewServer(r.srv)
	t.Cleanup(r.ts.Close)
	flood := r.caller(t, "proxy", []string{credgate.ScopeProxy}, nil, nil)
	hub := r.caller(t, "hub", credgate.AllScopes, hubSubjects, nil)
	for i := 0; i < 3; i++ {
		if st, m := r.proxyPost(t, flood, ProxyResolvePath, map[string]any{"cred": "fcp-h1.x", "provider": "codex", "n": i}, true); st == 401 || st == 429 {
			t.Fatalf("flood %d: %d %v", i, st, m)
		}
	}
	if st, m := r.proxyPost(t, flood, ProxyResolvePath, map[string]any{"cred": "fcp-h1.x", "provider": "codex", "n": 9}, true); st != http.StatusTooManyRequests || m["code"] != ReplayFull {
		t.Fatalf("the caller at its share: %d %v; want 429 %s", st, m, ReplayFull)
	}
	for i := 0; i < 3; i++ {
		if code, out := r.do(t, hub, req{path: "/v1/gw/revocations/list"}); code != http.StatusOK {
			t.Fatalf("the hub beside a full share (%d): %d %v", i, code, out)
		}
	}
	// the flood's claims run out: its share is free again
	r.clk.add(2*credgate.MaxClaimsTTL + time.Second)
	if st, m := r.proxyPost(t, flood, ProxyResolvePath, map[string]any{"cred": "fcp-h1.x", "provider": "codex", "n": 10}, true); st == 401 || st == 429 {
		t.Fatalf("after its claims ran out: %d %v", st, m)
	}
	if n, err := r.srv.Prune(r.clk.now()); err != nil || n < 3 {
		t.Fatalf("prune: %d %v", n, err)
	}
}

// TestReplayTableDown: the replay table cannot be read — refused 503
// replay_unavailable, the request not done (never a memory of its own).
func TestReplayTableDown(t *testing.T) {
	r := newRig(t)
	w := r.caller(t, "hub", credgate.AllScopes, hubSubjects, nil)
	if _, err := r.st.DB().Exec(`DROP TABLE credgate_seen`); err != nil {
		t.Fatal(err)
	}
	path := "/v1/gw/usage/record"
	body := []byte(`{"args":[{"principal":"gh:1","provider":"claude","in":10,"out":5,"requests":1,"at":"2026-12-01T00:00:00Z"}]}`)
	if code, out := r.do(t, w, req{path: path, body: body}); code != http.StatusServiceUnavailable || out["code"] != ReplayUnavailable {
		t.Fatalf("with the table gone: %d %v; want 503 %s", code, out, ReplayUnavailable)
	}
	if rows, _ := r.st.PoolUsageAfter(0, 0); len(rows) != 0 {
		t.Fatalf("%d rows written without a replay check", len(rows))
	}
}
