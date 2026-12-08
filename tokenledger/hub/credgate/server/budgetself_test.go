package server

import (
	"crypto/ed25519"
	"encoding/base64"
	"errors"
	"net/http"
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
