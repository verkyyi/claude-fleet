package server

import (
	"context"
	"errors"
	"net/http"
	"strings"
	"testing"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
)

// TestSelfPassProviders: a pass:self service's standing pass is Codex unless
// the hub pushed fleet.svc.<id>.providers opening it to Claude or DeepSeek — the same
// word /v1/svc/pass reads (BREAK-IT svc-standing-claude-unasked).
func TestSelfPassProviders(t *testing.T) {
	r := newRig(t)
	hub := r.caller(t, "hub", credgate.AllScopes, credgate.FullRangeSubjects, nil)
	hrem := r.remote(t, hub)
	now := r.clk.now()
	push(t, hrem, credgate.PolicyModeKey, map[string]bool{"strict": false}, 1)
	uuid := map[string]string{credgate.Codex: "0000000c-0000-4000-8000-000000000000", credgate.Claude: "0000000a-0000-4000-8000-000000000000"}
	for _, p := range []string{credgate.Codex, credgate.Claude} {
		if err := hrem.Put(credgate.PoolPrincipal, p, "acct-"+p, credgate.Secret{RefreshToken: "rt-" + p, AccountID: "a-" + p, AccountUUID: uuid[p]}); err != nil {
			t.Fatal(err)
		}
	}
	// "*" on its record: Codex, never Claude, for a standing pass
	star := r.serviceCaller(t, "search", []string{credgate.ScopePassSelf}, nil, nil)
	srem := r.remote(t, star)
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
	var rf *credgate.Refusal
	if _, err := mint(credgate.Codex, credgate.Claude); !errors.As(err, &rf) || rf.Status != http.StatusForbidden || rf.Code != "no_credential" {
		t.Fatalf("claude with \"*\" on its record: %v; want 403 no_credential", err)
	}
	// its record names the Claude account: Claude too
	c, err := r.st.CredgateCaller("search")
	if err != nil {
		t.Fatal(err)
	}
	c.Sources = []string{uuid[credgate.Codex], uuid[credgate.Claude]}
	if err := r.st.PutCredgateCaller(*c, now); err != nil {
		t.Fatal(err)
	}
	if pc, err := mint(credgate.Codex, credgate.Claude); err != nil || len(pc.Providers) != 2 {
		t.Fatalf("codex+claude, opened and listed: %+v %v", pc, err)
	}
	if _, err := mint(credgate.DeepSeek); !is400(err) {
		t.Fatalf("deepseek before the service is opened to it: %v; want 400", err)
	}

	// DeepSeek: asked for only, its key under "*" or named, narrowed on renewal
	if err := hrem.Put(credgate.PoolPrincipal, credgate.DeepSeek, "acct-ds", credgate.Secret{APIKey: "fake-ds-key"}); err != nil {
		t.Fatal(err)
	}
	if _, err := hrem.PushPolicy(context.Background(), credgate.SvcProvidersKey("svc:search"), []byte("codex,deepseek"), now.UnixMicro()+1); err != nil {
		t.Fatal(err)
	}
	if pc, err := mint(); err != nil || len(pc.Providers) != 1 || pc.Providers[0] != credgate.Codex {
		t.Fatalf("nothing asked, opened to codex,deepseek: %+v %v; want codex alone", pc, err)
	}
	// no budget on its record or pushed: DeepSeek is not usable (a paid key)
	if _, err := mint(credgate.DeepSeek); !is400(err) || !strings.Contains(err.Error(), "no budget") {
		t.Fatalf("deepseek with no budget: %v; want 400 naming the budget", err)
	}
	c.Budgets = []string{"7d=1000000"} // its own ceiling counts as one
	if err := r.st.PutCredgateCaller(*c, now); err != nil {
		t.Fatal(err)
	}
	// its record names Codex and Claude only: no DeepSeek key it may use
	if _, err := mint(credgate.DeepSeek); !errors.As(err, &rf) || rf.Status != http.StatusForbidden || rf.Code != "no_credential" {
		t.Fatalf("deepseek, the record naming no deepseek key: %v; want 403 no_credential", err)
	}
	c.Sources = []string{"*"} // covers the DeepSeek key
	if err := r.st.PutCredgateCaller(*c, now); err != nil {
		t.Fatal(err)
	}
	pc, tok, err := srem.MintPass(credgate.Claims{Sub: "c:search"}, credgate.MintRequest{Providers: []string{credgate.Codex, credgate.DeepSeek}}, now)
	if err != nil || len(pc.Providers) != 2 {
		t.Fatalf("codex+deepseek under \"*\": %+v %v", pc, err)
	}
	if _, err := hrem.PushPolicy(context.Background(), credgate.SvcProvidersKey("svc:search"), []byte("codex"), now.UnixMicro()+2); err != nil {
		t.Fatal(err)
	}
	rn, err := hrem.RenewPass(credgate.Claims{Sub: "svc:search", Machine: credgate.SvcStandingMachine}, tok, now)
	if err != nil || len(rn.Claims.Providers) != 1 || rn.Claims.Providers[0] != credgate.Codex {
		t.Fatalf("renewed after closing deepseek: %+v %v; want codex alone", rn.Claims, err)
	}
}
