package server

import (
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"slices"
	"sort"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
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

// TestReplayAcrossReplicas: two core processes on one database, each with
// its own connections (two *store.Store) — a claim spent on one is refused on
// the other.
func TestReplayAcrossReplicas(t *testing.T) {
	r := newRig(t)
	w := r.caller(t, "hub", credgate.AllScopes, hubSubjects, nil)
	st2, err := store.Open(r.path)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { st2.Close() })
	other := httptest.NewServer(New(Config{ID: coreID, Store: st2, Vault: r.vault, SessionKey: make([]byte, 32), Logf: r.log.logf, Now: r.clk.now}))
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

// TestReplayConcurrent: one signed request sent 16 times at once is done
// once — one 200, every other 401 claims_replay — and its caller's share
// counts one row.
func TestReplayConcurrent(t *testing.T) {
	r := newRig(t)
	w := r.caller(t, "hub", credgate.AllScopes, hubSubjects, nil)
	path := "/v1/gw/usage/record"
	body := []byte(`{"args":[{"principal":"gh:1","provider":"claude","in":10,"out":5,"requests":1,"at":"2026-12-01T00:00:00Z"}]}`)
	tok := r.sign(w, req{path: path, body: body})
	var wg sync.WaitGroup
	codes := make([]string, 16)
	for i := range codes {
		wg.Add(1)
		go func() {
			defer wg.Done()
			code, out := r.do(t, w, req{path: path, body: body, token: tok})
			codes[i] = fmt.Sprintf("%d %v", code, out["code"])
		}()
	}
	wg.Wait()
	sort.Strings(codes)
	want := append([]string{"200 <nil>"}, slices.Repeat([]string{"401 " + credgate.ClaimsReplay}, 15)...)
	if fmt.Sprint(codes) != fmt.Sprint(want) {
		t.Fatalf("16 sends at once: %v; want one 200, fifteen 401 %s", codes, credgate.ClaimsReplay)
	}
	if rows, _ := r.st.PoolUsageAfter(0, 0); len(rows) != 1 {
		t.Fatalf("%d rows; the request was done more than once", len(rows))
	}
	r.srv.replay.mu.Lock()
	n := r.srv.replay.n["jti:hub"]
	r.srv.replay.mu.Unlock()
	if n != 1 {
		t.Fatalf("the caller's share counts %d rows, want 1", n)
	}
}

// TestReplayShareFull: a caller at its own share of the replay table is
// refused 429 claims_replay_full; every other caller goes on; the share frees
// as its claims run out and are pruned. The table is counted once, at the
// first claim — never again per request, however full a share is.
func TestReplayShareFull(t *testing.T) {
	r := newRig(t)
	r.ts.Close()
	r.srv = New(Config{ID: coreID, Store: r.st, Vault: r.vault, SessionKey: make([]byte, 32), Logf: r.log.logf, Now: r.clk.now, ReplayMax: 3})
	var counts atomic.Int32
	r.srv.seenCounts = func(now time.Time) (map[string]int, error) {
		counts.Add(1)
		return r.st.CredgateSeenCounts("jti:", now)
	}
	r.ts = httptest.NewServer(r.srv)
	t.Cleanup(r.ts.Close)
	flood := r.caller(t, "flood", credgate.AllScopes, hubSubjects, nil)
	hub := r.caller(t, "hub", credgate.AllScopes, hubSubjects, nil)
	path := "/v1/gw/revocations/list"
	for i := 0; i < 3; i++ {
		if code, out := r.do(t, flood, req{path: path}); code != http.StatusOK {
			t.Fatalf("flood %d: %d %v; want 200", i, code, out)
		}
	}
	for i := 0; i < 20; i++ {
		if code, out := r.do(t, flood, req{path: path}); code != http.StatusTooManyRequests || out["code"] != ReplayFull {
			t.Fatalf("the caller at its share: %d %v; want 429 %s", code, out, ReplayFull)
		}
	}
	for i := 0; i < 3; i++ {
		if code, out := r.do(t, hub, req{path: path}); code != http.StatusOK {
			t.Fatalf("the hub beside a full share (%d): %d %v; want 200", i, code, out)
		}
	}
	// the hub reaching its own share: 429 too
	if code, out := r.do(t, hub, req{path: path}); code != http.StatusTooManyRequests || out["code"] != ReplayFull {
		t.Fatalf("the hub past its own share: %d %v; want 429 %s", code, out, ReplayFull)
	}
	if got := counts.Load(); got != 1 {
		t.Fatalf("the replay table counted %d times for %d requests, want once", got, 27)
	}
	// the claims run out and are pruned: the shares are free again
	r.clk.add(2*credgate.MaxClaimsTTL + time.Second)
	if n, err := r.srv.Prune(r.clk.now()); err != nil || n != 6 {
		t.Fatalf("prune: %d %v; want 6", n, err)
	}
	if code, out := r.do(t, flood, req{path: path}); code != http.StatusOK {
		t.Fatalf("after its claims ran out: %d %v; want 200", code, out)
	}
}

// TestReplayShareReplicaPrune: two replicas on one database — the claims one
// spent are pruned by the other; the first one's share is read again at its
// own prune and frees, never stuck on rows it no longer has.
func TestReplayShareReplicaPrune(t *testing.T) {
	r := newRig(t)
	cfg := Config{ID: coreID, Store: r.st, Vault: r.vault, SessionKey: make([]byte, 32), Logf: r.log.logf, Now: r.clk.now, ReplayMax: 2}
	r.ts.Close()
	r.srv = New(cfg)
	r.ts = httptest.NewServer(r.srv)
	t.Cleanup(r.ts.Close)
	st2, err := store.Open(r.path)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { st2.Close() })
	cfg.Store = st2
	other := New(cfg)
	w := r.caller(t, "hub", credgate.AllScopes, hubSubjects, nil)
	path := "/v1/gw/revocations/list"
	for i := 0; i < 2; i++ {
		if code, out := r.do(t, w, req{path: path}); code != http.StatusOK {
			t.Fatalf("%d: %d %v", i, code, out)
		}
	}
	r.clk.add(2*credgate.MaxClaimsTTL + time.Second)
	if n, err := other.Prune(r.clk.now()); err != nil || n != 2 {
		t.Fatalf("the other replica's prune: %d %v; want 2", n, err)
	}
	if n, err := r.srv.Prune(r.clk.now()); err != nil || n != 0 {
		t.Fatalf("this replica's prune: %d %v; want 0 (already gone)", n, err)
	}
	if code, out := r.do(t, w, req{path: path}); code != http.StatusOK {
		t.Fatalf("after the other replica pruned its rows: %d %v; want 200", code, out)
	}
	// a prune whose count fails, on a replica that never counted: no panic,
	// the next spend counts the table
	third := New(cfg)
	third.seenCounts = func(time.Time) (map[string]int, error) { return nil, errors.New("db: down") }
	if code, out := r.do(t, w, req{path: path}); code != http.StatusOK {
		t.Fatalf("a spend: %d %v", code, out)
	}
	r.clk.add(2*credgate.MaxClaimsTTL + time.Second)
	if _, err := third.Prune(r.clk.now()); err != nil {
		t.Fatalf("a prune with the count down: %v", err)
	}
}

// TestReplayShareRestart: a restarted core counts the caller's share from the
// table — one at its share before the restart is still at it after.
func TestReplayShareRestart(t *testing.T) {
	r := newRig(t)
	cfg := Config{ID: coreID, Store: r.st, Vault: r.vault, SessionKey: make([]byte, 32), Logf: r.log.logf, Now: r.clk.now, ReplayMax: 2}
	r.ts.Close()
	r.srv = New(cfg)
	r.ts = httptest.NewServer(r.srv)
	t.Cleanup(r.ts.Close)
	w := r.caller(t, "hub", credgate.AllScopes, hubSubjects, nil)
	path := "/v1/gw/revocations/list"
	for i := 0; i < 2; i++ {
		if code, out := r.do(t, w, req{path: path}); code != http.StatusOK {
			t.Fatalf("%d: %d %v", i, code, out)
		}
	}
	r.ts.Close()
	r.srv = New(cfg)
	r.ts = httptest.NewServer(r.srv)
	t.Cleanup(r.ts.Close)
	if code, out := r.do(t, w, req{path: path}); code != http.StatusTooManyRequests || out["code"] != ReplayFull {
		t.Fatalf("after a restart at its share: %d %v; want 429 %s", code, out, ReplayFull)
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
