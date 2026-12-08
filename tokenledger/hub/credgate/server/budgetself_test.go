package server

import (
	"context"
	"crypto/ed25519"
	"encoding/base64"
	"errors"
	"net/http"
	"strconv"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate/corestore"
)

// serviceCaller is a narrow caller "search" as a service is one: pass:self
// (when self), budget:read, its tenants on record, its budgets as given.
func (r *rig) serviceCaller(t *testing.T, id string, scopes, tenants, budgets []string) who {
	t.Helper()
	pub, priv, _ := ed25519.GenerateKey(nil)
	if err := r.st.PutCredgateCaller(corestore.Caller{ID: id, Name: id, PublicKey: base64.StdEncoding.EncodeToString(pub),
		Scopes: scopes, Subjects: []string{"svc:" + id, "svc:" + id + "/*"}, Sources: []string{"*"}, Tenants: tenants,
		Budgets: budgets, Enabled: true}, r.clk.now()); err != nil {
		t.Fatal(err)
	}
	key, k, err := credgate.MintCallerKey(r.st, id, nil, r.clk.now())
	if err != nil {
		t.Fatal(err)
	}
	return who{id: id, key: key, priv: priv, pfx: k.Prefix}
}

func svcRule(id, tenant string, limit int64) credgate.BudgetRule {
	return credgate.BudgetRule{Window: credgate.WindowRolling, Name: "5h", Span: "5h", LimitTokens: limit,
		Meter: credgate.Meter{Ledger: credgate.LedgerSvc, ID: id, Tenant: tenant}}
}

// TestNarrowEvalBudgets (⑤a): a narrow caller reads its own standing — a
// document about svc:<its id> or a tenant on its record, each rule over its
// own service ledger — on the core's clock; anything else, alone or mixed in,
// refuses the whole call 403 not_own.
func TestNarrowEvalBudgets(t *testing.T) {
	r := newRig(t)
	hub := r.caller(t, "hub", credgate.AllScopes, credgate.FullRangeSubjects, nil)
	svc := r.serviceCaller(t, "search", []string{credgate.ScopeBudgetRead}, []string{"t1"}, nil)
	hrem, srem := r.remote(t, hub), r.remote(t, svc)
	now := r.clk.now()
	for _, u := range []credgate.PoolUsage{
		{Principal: "svc:search", Tenant: "t1", Provider: credgate.Codex, In: 100, Out: 20, Requests: 1, At: now},
		{Principal: "svc:search", Tenant: "t2", Provider: credgate.Codex, In: 7, Out: 0, Requests: 1, At: now},
		{Principal: "svc:other", Provider: credgate.Codex, In: 5000, Out: 0, Requests: 1, At: now},
		{Principal: "gh:1", Provider: credgate.Codex, In: 9000, Out: 0, Requests: 1, At: now},
	} {
		if err := hrem.RecordUsage(u); err != nil {
			t.Fatal(err)
		}
	}
	own := credgate.BudgetDoc{Subject: "svc:search", Rules: []credgate.BudgetRule{svcRule("svc:search", "", 1000)}}
	tenant := credgate.BudgetDoc{Subject: "svc:search/t1", Rules: []credgate.BudgetRule{svcRule("svc:search", "t1", 1000)}}
	// a caller's now ten hours back: the core's clock counts the rows anyway
	evs, err := srem.EvalBudgets([]credgate.BudgetDoc{own, tenant}, now.Add(-10*time.Hour))
	if err != nil || len(evs) != 2 || evs[0].Rules[0].Used != 127 || evs[1].Subject != "svc:search/t1" {
		t.Fatalf("its own standing: %+v %v", evs, err)
	}
	if evs, err := srem.EvalBudgets([]credgate.BudgetDoc{own}, now.Add(10*time.Hour)); err != nil || evs[0].Rules[0].Used != 127 {
		t.Fatalf("a caller's now ten hours ahead: %+v %v", evs, err)
	}
	if evs, err := srem.EvalBudgets(nil, now); err != nil || len(evs) != 0 {
		t.Fatalf("no documents: %+v %v", evs, err)
	}
	for name, docs := range map[string][]credgate.BudgetDoc{
		"another service":             {{Subject: "svc:other", Rules: []credgate.BudgetRule{svcRule("svc:other", "", 1)}}},
		"another service's meter":     {{Subject: "svc:search", Rules: []credgate.BudgetRule{svcRule("svc:other", "", 1)}}},
		"an empty subject":            {{Subject: "", Rules: []credgate.BudgetRule{svcRule("svc:search", "", 1)}}},
		"c:<itself>":                  {{Subject: "c:search", Rules: []credgate.BudgetRule{svcRule("svc:search", "", 1)}}},
		"an empty meter":              {{Subject: "svc:search", Rules: []credgate.BudgetRule{svcRule("", "", 1)}}},
		"a person's ledger":           {{Subject: "svc:search", Rules: []credgate.BudgetRule{{Window: credgate.WindowRolling, Span: "5h", Meter: credgate.Meter{Ledger: credgate.LedgerPerson, ID: "gh:1"}}}}},
		"a person's ledger as itself": {{Subject: "svc:search", Rules: []credgate.BudgetRule{{Window: credgate.WindowRolling, Span: "5h", Meter: credgate.Meter{Ledger: credgate.LedgerPerson, ID: "svc:search"}}}}},
		"an organisation":             {{Subject: "svc:search", Rules: []credgate.BudgetRule{{Window: credgate.WindowRolling, Span: "5h", Meter: credgate.Meter{Ledger: credgate.LedgerOrg, ID: "org1"}}}}},
		"a priced ledger":             {{Subject: "svc:search", Rules: []credgate.BudgetRule{{Window: credgate.WindowFixed, LimitUSD: 1, Meter: credgate.Meter{Ledger: credgate.LedgerPriced, ID: "gh:1"}}}}},
		"a fixed window on a person":  {{Subject: "svc:search", Rules: []credgate.BudgetRule{{Window: credgate.WindowFixed, LimitTokens: 1, Meter: credgate.Meter{Ledger: credgate.LedgerSvc, ID: "gh:1"}}}}},
		"a tenant not on its record":  {{Subject: "svc:search/t2", Rules: []credgate.BudgetRule{svcRule("svc:search", "t2", 1)}}},
		"a meter's unlisted tenant":   {{Subject: "svc:search", Rules: []credgate.BudgetRule{svcRule("svc:search", "t2", 1)}}},
		"the uniform tenant key":      {{Subject: "svc:search/*", Rules: []credgate.BudgetRule{svcRule("svc:search", "", 1)}}},
		"a prefix of another service": {{Subject: "svc:searchx", Rules: []credgate.BudgetRule{svcRule("svc:searchx", "", 1)}}},
		"its own beside another":      {own, {Subject: "svc:other", Rules: []credgate.BudgetRule{svcRule("svc:other", "", 1)}}},
	} {
		evs, err := srem.EvalBudgets(docs, now)
		var rf *credgate.Refusal
		if !errors.As(err, &rf) || rf.Status != http.StatusForbidden || rf.Code != NotOwn || len(evs) != 0 {
			t.Errorf("%s: %+v %v", name, evs, err)
		}
	}
	// the full range reads anyone's, as before (decided: the hub states them)
	if evs, err := hrem.EvalBudgets([]credgate.BudgetDoc{{Subject: "p:gh:1", Rules: []credgate.BudgetRule{{Window: credgate.WindowRolling,
		Span: "5h", LimitTokens: 1, Meter: credgate.Meter{Ledger: credgate.LedgerPerson, ID: "gh:1"}}}}}, now); err != nil || len(evs) != 1 || !evs[0].Over {
		t.Fatalf("the hub's read: %+v %v", evs, err)
	}
	// without budget:read the route is not open at all
	bare := r.serviceCaller(t, "bare", []string{credgate.ScopePassSelf}, nil, []string{"5h=1"})
	if _, err := r.remote(t, bare).EvalBudgets([]credgate.BudgetDoc{{Subject: "svc:bare"}}, now); err == nil {
		t.Fatal("a caller without budget:read read its budget")
	}
}

// TestCallerOwnCeiling (⑤a): Caller.Budgets is the service's own ceiling,
// held beside a pushed svc:<id> document — the stricter of the two refuses,
// whichever it is, on every road: a self-minted pass, resolve, the Bedrock
// fallback; with neither nothing holds it (the key mint refuses that unless
// told, TestCredgateKeyNeedsBudget). A ceiling on record that cannot be read,
// or a record whose id breaks the charset, is over on all three (⑤a review).
func TestCallerOwnCeiling(t *testing.T) {
	for _, c := range []struct {
		name   string
		id     string
		own    []string
		pushed int64 // 0 = no document
		over   bool
	}{
		{"neither", "search", nil, 0, false},
		{"its own ceiling, under", "search", []string{"5h=1000"}, 0, false},
		{"its own ceiling, over", "search", []string{"5h=100"}, 0, true},
		{"its own over, the pushed one loose", "search", []string{"24h=100"}, 1_000_000, true},
		{"the pushed one over, its own loose", "search", []string{"7d=1000000"}, 100, true},
		{"both loose", "search", []string{"7d=1000000"}, 1_000_000, false},
		{"its own unreadable", "search", []string{"9y=1"}, 0, true},
		{"its own unreadable, the pushed one loose", "search", []string{"5h=abc"}, 1_000_000, true},
		{"an id off the charset", "bad*id", nil, 0, true},
	} {
		t.Run(c.name, func(t *testing.T) {
			r := newRig(t)
			hub := r.caller(t, "hub", credgate.AllScopes, credgate.FullRangeSubjects, nil)
			hrem := r.remote(t, hub)
			now := r.clk.now()
			principal := "svc:" + c.id
			push(t, hrem, credgate.PolicyModeKey, map[string]bool{"strict": false}, 1)
			push(t, hrem, "m:m1", credgate.MachinePolicy{Machine: "m1", Endpoints: []string{"ep1"}}, 1)
			if _, err := hrem.PushPolicy(context.Background(), "fleet.fallback.bedrock", []byte("on"), now.UnixMicro()); err != nil {
				t.Fatal(err)
			}
			if err := hrem.Put("pool", credgate.Codex, "acct1", credgate.Secret{RefreshToken: "rt-1", AccountID: "a1"}); err != nil {
				t.Fatal(err)
			}
			if err := hrem.Put(credgate.PoolPrincipal, credgate.Claude, "bedrock1", credgate.Secret{AWSAccessKeyID: "AKID", AWSSecretAccessKey: "sk"}); err != nil {
				t.Fatal(err)
			}
			if c.pushed > 0 {
				b := []byte(`{"rules":[{"window":"rolling","name":"day","span":"24h","limit_tokens":` +
					strconv.FormatInt(c.pushed, 10) + `,"code":"quota_exceeded","meter":{"ledger":"svc","id":"` + principal + `"}}]}`)
				if _, err := hrem.PushBudget(context.Background(), principal, b, now.UnixMicro()); err != nil {
					t.Fatal(err)
				}
			}
			svc := r.serviceCaller(t, c.id, []string{credgate.ScopePassSelf}, nil, c.own)
			// the hub's pass for the service (a run's), minted before any use
			_, hubPass, err := hrem.MintPass(credgate.Claims{Sub: principal, Svc: principal, WorkerID: "svc/w1", Machine: "m1", Endpoint: "ep1"},
				credgate.MintRequest{Providers: []string{credgate.Codex, credgate.Claude}, TTL: time.Hour}, now)
			if err != nil || hubPass == "" {
				t.Fatalf("the hub's pass for %s (no use yet): %v", principal, err)
			}
			if err := hrem.RecordUsage(credgate.PoolUsage{Principal: principal, Provider: credgate.Codex, In: 500, Requests: 1, At: now}); err != nil {
				t.Fatal(err)
			}
			_, tok, err := r.remote(t, svc).MintPass(credgate.Claims{Sub: "c:" + c.id}, credgate.MintRequest{Providers: []string{credgate.Codex}}, now)
			var rf *credgate.Refusal
			if c.over != (errors.As(err, &rf) && rf.Status == http.StatusTooManyRequests && tok == "") || (!c.over && (err != nil || tok == "")) {
				t.Errorf("self mint: %q %v", tok, err)
			}
			st, res := r.proxyPost(t, hub, ProxyResolvePath, map[string]any{"cred": hubPass, "provider": credgate.Codex}, true)
			if c.over && (st != 200 || res["valid"] != false || res["error"] != credgate.PersonBudgetExceeded) ||
				!c.over && (st != 200 || res["valid"] != true) {
				t.Errorf("resolve: %d %v", st, res)
			}
			st, fb := r.proxyPost(t, hub, ProxyFallbackPath, map[string]any{"cred": hubPass, "provider": credgate.Claude, "model": "claude-opus-5-5"}, true)
			if c.over && (st != 200 || fb["ok"] != false || fb["reason"] != "budget") || !c.over && (st != 200 || fb["ok"] != true) {
				t.Errorf("fallback: %d %v", st, fb)
			}
		})
	}
	// a record that does not parse fails closed on the strict mint
	if _, err := credgate.CallerBudgetDoc(corestore.Caller{ID: "x", Budgets: []string{"9y=1"}}); err == nil {
		t.Fatal("an unknown span parsed")
	}
	for _, bad := range []string{"", "a/b", "a*", "a b", "a\tb", "a\x00"} {
		if credgate.ValidCallerID(bad) == nil {
			t.Errorf("caller id %q passed the charset", bad)
		}
	}
	if err := credgate.ValidCallerID("search-1.svc_x"); err != nil {
		t.Errorf("an ordinary id: %v", err)
	}
}
