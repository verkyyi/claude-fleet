package server

import (
	"context"
	"errors"
	"net/http"
	"testing"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
)

// TestSelfPassProviders: a pass:self service's standing pass is Codex unless
// the hub pushed fleet.svc.<id>.providers opening it to Claude — the same
// word /v1/svc/pass reads (BREAK-IT svc-standing-claude-unasked).
func TestSelfPassProviders(t *testing.T) {
	r := newRig(t)
	hub := r.caller(t, "hub", credgate.AllScopes, credgate.FullRangeSubjects, nil)
	hrem := r.remote(t, hub)
	now := r.clk.now()
	push(t, hrem, credgate.PolicyModeKey, map[string]bool{"strict": false}, 1)
	for _, p := range []string{credgate.Codex, credgate.Claude} {
		if err := hrem.Put(credgate.PoolPrincipal, p, "acct-"+p, credgate.Secret{RefreshToken: "rt-" + p, AccountID: "a-" + p}); err != nil {
			t.Fatal(err)
		}
	}
	svc := r.serviceCaller(t, "search", []string{credgate.ScopePassSelf}, nil, nil)
	srem := r.remote(t, svc)
	mint := func(ps ...string) (credgate.PassClaims, error) {
		pc, _, err := srem.MintPass(credgate.Claims{Sub: "c:search"}, credgate.MintRequest{Providers: ps}, now)
		return pc, err
	}
	is400 := func(err error) bool {
		var rf *credgate.Refusal
		return errors.As(err, &rf) && rf.Status == http.StatusBadRequest
	}
	if pc, err := mint(); err != nil || len(pc.Providers) != 1 || pc.Providers[0] != credgate.Codex {
		t.Fatalf("the default: %+v %v", pc, err)
	}
	if _, err := mint(credgate.Claude); !is400(err) {
		t.Fatalf("claude before the service is opened to it: %v; want 400", err)
	}
	if _, err := hrem.PushPolicy(context.Background(), credgate.SvcProvidersKey("svc:search"), []byte("codex,claude"), now.UnixMicro()); err != nil {
		t.Fatal(err)
	}
	if pc, err := mint(); err != nil || len(pc.Providers) != 1 || pc.Providers[0] != credgate.Codex {
		t.Fatalf("nothing asked, opened to claude: %+v %v; want codex alone", pc, err)
	}
	if pc, err := mint(credgate.Codex, credgate.Claude); err != nil || len(pc.Providers) != 2 {
		t.Fatalf("codex+claude, opened: %+v %v", pc, err)
	}
	if _, err := mint("deepseek"); !is400(err) {
		t.Fatalf("a provider no service can be opened to: %v; want 400", err)
	}
}
