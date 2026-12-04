package credvault

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// fakeUpstream answers /v1/svc/credentials like an upstream hub
// (claude-fleet#5846): one Codex pool account, its access re-minted only when
// a refusal of the current one arrives.
type fakeUpstream struct {
	mu        sync.Mutex
	asks      int
	token     string
	gen       int
	paused    bool
	withdrawn bool
	rejected  []UpstreamRejection
	auth      string
}

func (f *fakeUpstream) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.asks++
	f.auth = r.Header.Get("Authorization")
	if r.URL.Path != UpstreamCredentialsPath {
		http.NotFound(w, r)
		return
	}
	var req UpstreamLeaseRequest
	_ = json.NewDecoder(r.Body).Decode(&req)
	for _, rj := range req.UpstreamRejected {
		f.rejected = append(f.rejected, rj)
		if rj.Fingerprint == AccessFingerprint(f.token) {
			f.gen++
		}
	}
	f.token = "AT-up-" + string(rune('0'+f.gen))
	exp := time.Now().Add(9 * 24 * time.Hour).UTC()
	ans := map[string]any{"credentials": []any{}}
	if f.withdrawn {
		ans["withdrawn"] = []any{map[string]any{"provider": Codex, "account": "JoyGao", "error": "not in service svc:internal-hub's allowlist"}}
	} else {
		ans["credentials"] = []any{map[string]any{"provider": Codex, "account": "JoyGao", "pool": true, "paused": f.paused,
			"access": Access{AccessToken: f.token, IDToken: "idtok", AccountID: "acct-up", ExpiresAt: &exp}}}
	}
	_ = json.NewEncoder(w).Encode(ans)
}

func upstreamVault(t *testing.T) (*Vault, *fakeUpstream, *time.Time) {
	t.Helper()
	f := &fakeUpstream{}
	srv := httptest.NewServer(f)
	t.Cleanup(srv.Close)
	tf := filepath.Join(t.TempDir(), "token")
	if err := os.WriteFile(tf, []byte("fcs_test\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	v := newVault(t, &countingRefresher{ttl: time.Hour})
	now := time.Now()
	v.Now = func() time.Time { return now }
	v.Upstream = &Upstream{URL: srv.URL, TokenFile: tf}
	if err := v.Put(store.PoolPrincipal, Codex, "JoyGao", Secret{Upstream: "JoyGao"}); err != nil {
		t.Fatal(err)
	}
	return v, f, &now
}

func TestUpstreamLeaseBorrowsAndCaches(t *testing.T) {
	v, f, now := upstreamVault(t)
	ctx := context.Background()
	a, err := v.Lease(ctx, store.PoolPrincipal, Codex, "JoyGao")
	if err != nil || a.AccessToken != "AT-up-0" || a.AccountID != "acct-up" {
		t.Fatalf("lease = %+v, %v", a, err)
	}
	if f.auth != "Bearer fcs_test" {
		t.Fatalf("auth = %q", f.auth)
	}
	if _, err := v.Lease(ctx, store.PoolPrincipal, Codex, "JoyGao"); err != nil || f.asks != 1 {
		t.Fatalf("second lease asked again (asks=%d, %v)", f.asks, err)
	}
	*now = now.Add(UpstreamRecheck + time.Second)
	if _, err := v.Lease(ctx, store.PoolPrincipal, Codex, "JoyGao"); err != nil || f.asks != 2 {
		t.Fatalf("past the recheck: asks=%d, %v", f.asks, err)
	}
}

func TestUpstreamRejectionGoesUp(t *testing.T) {
	v, f, _ := upstreamVault(t)
	ctx := context.Background()
	a, _ := v.Lease(ctx, store.PoolPrincipal, Codex, "JoyGao")
	dropped, err := v.RejectUpstream(store.PoolPrincipal, Codex, "JoyGao", AccessFingerprint(a.AccessToken), "token_revoked", "verky@mini2")
	if err != nil || !dropped {
		t.Fatalf("reject = %v, %v", dropped, err)
	}
	b, err := v.Lease(ctx, store.PoolPrincipal, Codex, "JoyGao")
	if err != nil || b.AccessToken != "AT-up-1" {
		t.Fatalf("after reject = %+v, %v", b, err)
	}
	if len(f.rejected) != 1 || f.rejected[0].Fingerprint != AccessFingerprint(a.AccessToken) || f.rejected[0].Error != "token_revoked" {
		t.Fatalf("forwarded = %+v", f.rejected)
	}
	if v.Upstream.hasPending(Codex, "JoyGao") {
		t.Fatal("a delivered refusal stays pending")
	}
}

func TestUpstreamWithdrawnDropsCache(t *testing.T) {
	v, f, now := upstreamVault(t)
	ctx := context.Background()
	if _, err := v.Lease(ctx, store.PoolPrincipal, Codex, "JoyGao"); err != nil {
		t.Fatal(err)
	}
	f.withdrawn = true
	*now = now.Add(UpstreamRecheck + time.Second)
	if _, err := v.Lease(ctx, store.PoolPrincipal, Codex, "JoyGao"); !errors.Is(err, ErrUpstreamWithdrawn) {
		t.Fatalf("withdrawn lease err = %v", err)
	}
	c, _ := v.Store.Credential(store.PoolPrincipal, Codex, "JoyGao")
	if len(c.AccessSealed) != 0 {
		t.Fatal("a withdrawn account's access is still cached")
	}
}

func TestUpstreamPausedAndUnreachable(t *testing.T) {
	v, f, now := upstreamVault(t)
	ctx := context.Background()
	f.paused = true
	if _, err := v.Lease(ctx, store.PoolPrincipal, Codex, "JoyGao"); err != nil {
		t.Fatal(err)
	}
	c, _ := v.Store.Credential(store.PoolPrincipal, Codex, "JoyGao")
	if !v.UpstreamPaused(*c) {
		t.Fatal("the upstream's pause did not reach the borrower")
	}
	// Unreachable: the cached access still serves until it runs out.
	v.Upstream.URL = "http://127.0.0.1:1"
	*now = now.Add(UpstreamRecheck + time.Second)
	a, err := v.Lease(ctx, store.PoolPrincipal, Codex, "JoyGao")
	if err != nil || a.AccessToken != "AT-up-0" {
		t.Fatalf("unreachable upstream: %+v, %v", a, err)
	}
}

func TestUpstreamSecretValidate(t *testing.T) {
	for _, tc := range []struct {
		provider string
		s        Secret
		bad      string
	}{
		{Codex, Secret{Upstream: "JoyGao", RefreshToken: "rt"}, "holds no token"},
		{Codex, Secret{Upstream: ".x"}, "upstream must be"},
		{Claude, Secret{Upstream: "x", SetupToken: "sk-ant-oat01-x"}, "codex only"},
	} {
		if err := tc.s.Validate(tc.provider); err == nil || !strings.Contains(err.Error(), tc.bad) {
			t.Fatalf("%+v: %v", tc.s, err)
		}
	}
	if err := (Secret{Upstream: "JoyGao"}).Validate(Codex); err != nil {
		t.Fatal(err)
	}
}

func TestUpstreamRowsKeepTheirOwnIdentity(t *testing.T) {
	v, _, _ := upstreamVault(t)
	if err := v.Put(store.PoolPrincipal, Codex, "default", Secret{Upstream: "default"}); err != nil {
		t.Fatal(err)
	}
	a, _ := v.Store.Credential(store.PoolPrincipal, Codex, "JoyGao")
	b, _ := v.Store.Credential(store.PoolPrincipal, Codex, "default")
	if ia, ib := v.CredentialID(*a), v.CredentialID(*b); ia == "" || ia == ib {
		t.Fatalf("identities %q %q", ia, ib)
	}
}

func TestNoUpstreamConfiguredRefuses(t *testing.T) {
	v, _, _ := upstreamVault(t)
	v.Upstream = nil
	if _, err := v.Lease(context.Background(), store.PoolPrincipal, Codex, "JoyGao"); err == nil || !strings.Contains(err.Error(), "none is configured") {
		t.Fatalf("err = %v", err)
	}
}
