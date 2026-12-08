package credgate

import (
	"testing"
	"time"
)

// P1 ③b's budget evaluation and ledger methods, directly on the embedded core.

func TestEmbedLedgerReadsAndWrites(t *testing.T) {
	f := newFixture(t)
	now := time.Now().UTC().Truncate(time.Hour)
	if err := f.core.RecordAggregate(alice, Claude, 500, 3, now.Add(-time.Hour)); err != nil {
		t.Fatal(err)
	}
	if err := f.core.RecordAggregate(alice, Claude, 0, 3, now); err != nil { // no tokens: nothing filed
		t.Fatal(err)
	}
	if err := f.core.RecordUsage(PoolUsage{Principal: alice, Provider: Claude, Model: "claude-opus-4-5", In: 100, CacheRead: 999, Out: 10, Requests: 1, At: now.Add(-30 * time.Minute)}); err != nil {
		t.Fatal(err)
	}
	if err := f.core.RecordUsage(PoolUsage{Principal: "svc:s", Provider: Codex, In: 7, Requests: 1, Tenant: "t1", At: now.Add(-20 * time.Minute)}); err != nil {
		t.Fatal(err)
	}
	rows, err := f.core.PersonUsage(alice, now.Add(-24*time.Hour))
	if err != nil || len(rows) != 2 || rows[0].Tokens+rows[1].Tokens != 610 {
		t.Fatal(rows, err)
	}
	if all, err := f.core.PersonUsage("", now.Add(-24*time.Hour)); err != nil || len(all) != 3 {
		t.Fatal(all, err)
	}
	priced, err := f.core.PricedUsage(alice, now.Add(-24*time.Hour))
	if err != nil || len(priced) != 2 || PriceUsage(priced) <= 0 {
		t.Fatal(priced, err)
	}
	if sv, err := f.core.SvcUsage("svc:s", "t1", now.Add(-time.Hour), time.Time{}); err != nil || len(sv) != 1 || sv[0].Tokens() != 7 {
		t.Fatal(sv, err)
	}
	if sv, _ := f.core.SvcUsage("svc:s", "t2", now.Add(-time.Hour), time.Time{}); len(sv) != 0 {
		t.Fatal(sv)
	}
}

func TestEmbedEvalBudgets(t *testing.T) {
	f := newFixture(t)
	now := time.Now().UTC().Truncate(time.Hour).Add(time.Minute)
	for _, d := range []time.Duration{6 * time.Hour, 3 * time.Hour, 2 * time.Hour} {
		if err := f.core.RecordUsage(PoolUsage{Principal: alice, Provider: Claude, Model: "claude-opus-4-5", In: 100, Requests: 1, At: now.Add(-d)}); err != nil {
			t.Fatal(err)
		}
	}
	if err := f.core.RecordUsage(PoolUsage{Principal: bob, Provider: Claude, In: 50, Requests: 1, At: now.Add(-time.Hour)}); err != nil {
		t.Fatal(err)
	}
	pm := Meter{Ledger: LedgerPerson, ID: alice}
	until := now.Add(-time.Minute)
	docs := []BudgetDoc{
		{Subject: "p:" + alice, Rules: []BudgetRule{
			{Window: WindowRolling, Name: "5h", Span: "5h", LimitTokens: 150, Code: "person_budget_exceeded", Meter: pm},
			{Window: WindowRolling, Name: "week", Span: "7d", LimitTokens: 1000, Code: "person_budget_exceeded", Meter: pm},
		}},
		{Subject: "p:" + bob, Rules: []BudgetRule{
			{Window: WindowRolling, Name: "5h", Span: "5h", Meter: Meter{Ledger: LedgerPerson, ID: bob}},
			{Window: WindowRolling, Name: "week", Span: "7d", Meter: Meter{Ledger: LedgerPerson, ID: bob}},
			{Window: WindowFixed, Name: "trial", Until: &until, LimitTokens: 10, Code: "person_budget_exceeded", Meter: Meter{Ledger: LedgerPriced, ID: bob}},
		}},
	}
	evs, err := f.core.EvalBudgets(docs, now)
	if err != nil {
		t.Fatal(err)
	}
	a := evs[0]
	if !a.Over || a.Rule != 0 || a.Code != "person_budget_exceeded" || a.Rules[0].Used != 200 || a.Rules[1].Used != 300 || a.Rules[0].Requests != 2 {
		t.Fatalf("alice: %+v", a)
	}
	// 200 in 5h over 150: frees up when the 3-hour-old bucket leaves the window
	if a.Rules[0].ResetAt == nil || a.Rules[0].ResetAt.Sub(now) > 2*time.Hour+10*time.Minute || a.Rules[0].ResetAt.Before(now) {
		t.Fatalf("reset: %v", a.Rules[0].ResetAt)
	}
	b := evs[1]
	if !b.Over || b.Rule != 2 || b.Rules[2].Why != "until" || b.Rules[2].Used != 50 || b.Rules[0].Over {
		t.Fatalf("bob: %+v", b)
	}
	// unknown spans / windows are errors, never «allowed»
	if _, err := f.core.EvalBudgets([]BudgetDoc{{Rules: []BudgetRule{{Window: WindowRolling, Span: "9y", Meter: pm}}}}, now); err == nil {
		t.Fatal("unknown span")
	}
	if _, err := f.core.EvalBudgets([]BudgetDoc{{Rules: []BudgetRule{{Window: "monthly", Meter: pm}}}}, now); err == nil {
		t.Fatal("unknown window")
	}
	// the pure form agrees with the ledger form
	rs := EvalRolling(docs[0].Rules, []BudgetSample{{At: now.Add(-6 * time.Hour).Add(10 * time.Minute), Tokens: 100},
		{At: now.Add(-3 * time.Hour), Tokens: 100}, {At: now.Add(-2 * time.Hour), Tokens: 100}}, now)
	if rs[0].Used != 200 || !rs[0].Over || rs[1].Used != 300 || rs[1].Over {
		t.Fatalf("EvalRolling: %+v", rs)
	}
}

// The longest window holds its own edge too: rows from before now − 7d handed
// to the evaluation (a wider read than the window's) are not counted. Until
// ③c the 7d rule counted every row it was given; this went red then.
func TestEvalRollingLongestWindowCutsOldRows(t *testing.T) {
	now := time.Date(2026, 12, 1, 12, 0, 0, 0, time.UTC)
	m := Meter{Ledger: LedgerPerson, ID: alice}
	rules := []BudgetRule{
		{Window: WindowRolling, Name: "5h", Span: "5h", LimitTokens: 1000, Meter: m},
		{Window: WindowRolling, Name: "week", Span: "7d", LimitTokens: 1000, Meter: m},
	}
	rows := []BudgetSample{
		{At: now.Add(-8 * 24 * time.Hour), Tokens: 900}, // before the week
		{At: now.Add(-7*24*time.Hour - time.Second), Tokens: 900},
		{At: now.Add(-7 * 24 * time.Hour), Tokens: 300}, // on the edge: counts
		{At: now.Add(-time.Hour), Tokens: 200},
	}
	got := EvalRolling(rules, rows, now)
	if got[1].Used != 500 || got[1].Over {
		t.Fatalf("week = %+v; want 500 used, not over (rows older than 7d left out)", got[1])
	}
	if got[0].Used != 200 {
		t.Fatalf("5h = %+v", got[0])
	}
}
