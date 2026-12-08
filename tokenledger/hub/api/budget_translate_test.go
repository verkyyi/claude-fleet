package api

import (
	"encoding/json"
	"fmt"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credvault"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// TestBudgetTranslationEquivalent holds P1 ③b's budget move to today's
// judgement: for a matrix of representative settings — a person's limit, a
// trial's terms (until / tokens / usd / sessions), an organization's budget, a
// service's and its tenants' ceilings, valid and not — and at moments that move
// usage across every window's edge, the hub's rules translated into §4's
// documents and evaluated by the core give, field for field, what the code
// before the move gave (budget_legacy_oracle_test.go): allowed or refused,
// which window, used and limit (what is left), when it frees up, and the line.
func TestBudgetTranslationEquivalent(t *testing.T) {
	h, _, _ := policyRig(t)
	onList(t, h, pAlice, "alice")
	onList(t, h, pBob, "bob")
	if code, out := h.post(t, OrgsPath, map[string]any{"org_id": "acme"}); code != 200 {
		t.Fatal(code, out)
	}
	if code, out := h.post(t, OrgMembersPath, map[string]any{"principal": pBob, "org_id": "acme"}); code != 200 {
		t.Fatal(code, out)
	}
	const svc, carol = "svc:space", "gh:1003"
	// a moment with nanoseconds: a row on the very second a window starts is
	// where a careless translation would differ
	base := time.Now().UTC().Truncate(time.Hour).Add(-30*24*time.Hour + 123456789)
	add := func(u store.PoolUsage) {
		t.Helper()
		if err := h.srv.Store.AddPoolUsage(u); err != nil {
			t.Fatal(err)
		}
	}
	// usage spread over 30 days: every principal, several models (priced
	// differently, one unknown), cache reads (never counted), tenants
	for i := 0; i < 60; i++ {
		at := base.Add(time.Duration(i) * 12 * time.Hour).Add(time.Duration(i%7) * time.Minute)
		model := []string{"claude-opus-4-5", "claude-sonnet-4-5", "gpt-5-codex", "no-such-model"}[i%4]
		add(store.PoolUsage{Principal: pAlice, Provider: credvault.Claude, Account: "gmail", Model: model,
			In: int64(100 + i*7), CacheWrite: int64(i * 3), CacheRead: 5000, Out: int64(50 + i), Requests: 1, At: at})
		add(store.PoolUsage{Principal: pBob, Provider: credvault.Claude, Account: "gmail", Model: model,
			In: int64(300 + i), Out: 20, Requests: 2, At: at.Add(17 * time.Minute)})
		add(store.PoolUsage{Principal: carol, Provider: credvault.Codex, Account: "default", Model: model,
			In: 40, Out: 4, Requests: 1, At: at.Add(-3 * time.Minute)})
		add(store.PoolUsage{Principal: svc, Provider: credvault.Codex, Account: "default", Model: model,
			In: int64(200 + i), Out: 10, Requests: 1, Tenant: []string{"", "t1", "t2"}[i%3], At: at.Add(5 * time.Minute)})
	}
	// rows right at the edges of 5h / 24h / 7d / 30d from the last moment
	last := base.Add(30 * 24 * time.Hour)
	for _, d := range []time.Duration{5 * time.Hour, 24 * time.Hour, 7 * 24 * time.Hour, 30 * 24 * time.Hour} {
		for _, off := range []time.Duration{-time.Second, 0, time.Second, 10 * time.Minute} {
			at := last.Add(-d + off).Truncate(time.Second)
			add(store.PoolUsage{Principal: pBob, Provider: credvault.Claude, Account: "gmail", Model: "claude-opus-4-5", In: 900, Out: 9, Requests: 1, At: at})
			add(store.PoolUsage{Principal: svc, Provider: credvault.Codex, Account: "default", Model: "gpt-5-codex", In: 700, Out: 7, Requests: 1, Tenant: "t1", At: at})
		}
	}
	// exact sums: a limit met to the token, and a reset that frees up exactly
	// at the limit (left == limit is still over)
	const dave = "gh:1005"
	for _, d := range []time.Duration{4 * time.Hour, 3 * time.Hour, 2 * time.Hour, 50 * time.Hour} {
		add(store.PoolUsage{Principal: dave, Provider: credvault.Claude, Account: "gmail", Model: "claude-opus-4-5", In: 100, Requests: 1, At: last.Add(-d)})
	}
	if err := h.srv.Store.SetFleetSetting(PersonBudgetPrefix+dave, "5h=200,week=300", time.Now()); err != nil {
		t.Fatal(err)
	}
	rfc := func(t time.Time) string { return t.UTC().Format(time.RFC3339) }
	persons := []string{"", "5h=1k", "week=2k", "5h=500,week=100k", "5h=100k,week=1k", "5h=1", "5h=lots"}
	trials := []string{"", "until=" + rfc(last.Add(-time.Hour)), "until=" + rfc(last.Add(time.Hour)) + ",tokens=1000,since=" + rfc(base.Add(20*24*time.Hour)),
		"usd=0.01,since=" + rfc(base), "tokens=1", "sessions=1", "tokens=999999999,usd=99999,until=" + rfc(last.Add(48*time.Hour))}
	orgs := []string{"", "5h=1k", "week=500", "month=100", "month=1M", "5h=1M,week=1M,month=1M", "nonsense"}
	svcs := []string{"", "day=1k", "week=100", "day=1M,week=1M", "bad"}
	tenants := []string{"", "day=10", "week=1M"}
	nows := []time.Time{last, last.Add(3 * time.Hour), last.Add(-6 * 24 * time.Hour), last.Add(40 * time.Minute)}

	set := func(k, v string) {
		t.Helper()
		if err := h.srv.Store.SetFleetSetting(k, v, time.Now()); err != nil {
			t.Fatal(err)
		}
	}
	same := func(what string, got, want any, gotErr, wantErr error) {
		t.Helper()
		g, _ := json.Marshal(got)
		w, _ := json.Marshal(want)
		if string(g) != string(w) || fmt.Sprint(gotErr) != fmt.Sprint(wantErr) {
			t.Fatalf("%s:\n core:  %s (%v)\n today: %s (%v)", what, g, gotErr, w, wantErr)
		}
	}
	seenSite := map[string]bool{}
	// the call sites (P1 ③b review): resolve's verdict and the Bedrock
	// fallback's question, each against today's code at that site
	legacyVerdict := func(p, tenant string, now time.Time) [3]any {
		if st, err := h.srv.legacyPersonBudgetState(p, now); err == nil && st.Over {
			code := PersonBudgetExceeded
			if st.Error == OrgBudgetExceeded {
				code = OrgBudgetExceeded
			}
			return [3]any{true, code, st.Message}
		}
		if isSvcPrincipal(p) {
			if st, err := h.srv.legacySvcBudgetCheck(p, tenant, now); err == nil && st.Over {
				return [3]any{true, PersonBudgetExceeded, st.Message}
			}
		}
		return [3]any{false, "", ""}
	}
	legacyFallback := func(p, tenant string, now time.Time) bool {
		if st, err := h.srv.legacyPersonBudgetState(p, now); err != nil || st.Over {
			return true
		}
		if !isSvcPrincipal(p) {
			return false
		}
		st, err := h.srv.legacySvcBudgetCheck(p, tenant, now)
		return err == nil && st.Over
	}
	sites := func(what, p, tenant string, now time.Time) {
		t.Helper()
		h.srv.budgetNow = func() time.Time { return now }
		c := &credgate.PassClaims{Principal: p, Tenant: tenant}
		if isSvcPrincipal(p) {
			c.Svc = p
		}
		over, code, msg := credHub{h.srv}.BudgetVerdict(c)
		same("resolve "+what, [3]any{over, code, msg}, legacyVerdict(p, tenant, now), nil, nil)
		fo, _ := h.srv.fallbackBudget(c, now)()
		same("fallback "+what, fo, legacyFallback(p, tenant, now), nil, nil)
		if over {
			seenSite[code] = true
		}
		if fo {
			seenSite["fallback"] = true
		}
	}
	defer func() { h.srv.budgetNow = nil }()
	// the svc and tenant verdicts the matrix must reach (not only «allowed»)
	seenSvc := map[string]bool{}
	n := 0
	for i := 0; i < len(persons)*len(trials); i++ {
		pb, tr := persons[i%len(persons)], trials[(i/len(persons))%len(trials)]
		org, sb, tb := orgs[i%len(orgs)], svcs[i%len(svcs)], tenants[i%len(tenants)]
		set(PersonBudgetPrefix+pAlice, pb)
		set(PersonBudgetPrefix+pBob, persons[(i+3)%len(persons)])
		set(MemberLimitsPrefix+pBob, tr)
		set(MemberLimitsPrefix+carol, trials[(i+2)%len(trials)])
		set(OrgBudgetPrefix+"acme", org)
		set(SvcBudgetPrefix+"space", sb)
		set(SvcTenantBudgetPrefix+"space", tb)
		set(SvcTenantBudgetPrefix+"space.t2", tenants[(i+1)%len(tenants)])
		for _, now := range nows {
			ctx := fmt.Sprintf("person=%q trial=%q org=%q svc=%q tenant=%q now=%s", pb, tr, org, sb, tb, now)
			got, gerr := h.srv.personBudgetStates("", now)
			want, werr := h.srv.legacyPersonBudgetStates("", now)
			same("everyone · "+ctx, got, want, gerr, werr)
			for _, p := range []string{pAlice, pBob, carol, dave, svc, "gh:9999"} {
				got, gerr := h.srv.personBudgetState(p, now)
				want, werr := h.srv.legacyPersonBudgetState(p, now)
				same(p+" · "+ctx, got, want, gerr, werr)
				for _, tenant := range []string{"", "t1"} {
					sites(p+" "+tenant+" · "+ctx, p, tenant, now)
				}
				n++
			}
			gos, gerr := h.srv.orgBudgetState("acme", now)
			wos, werr := h.srv.legacyOrgBudgetState("acme", now)
			same("org · "+ctx, gos, wos, gerr, werr)
			for _, tenant := range []string{"", "t1", "t2", "t9"} {
				g, gerr := h.srv.svcBudgetCheck(svc, tenant, now)
				w, werr := h.srv.legacySvcBudgetCheck(svc, tenant, now)
				// Message is json:"-": compare it too
				same("svc "+tenant+" · "+ctx, [2]any{g, g.Message}, [2]any{w, w.Message}, gerr, werr)
				if g.Over {
					seenSvc[g.ErrorCode] = true
				}
				rows, err := h.srv.Store.SvcUsageSince(svc, "", store.PersonBucketStart(now.Add(-svcWindowWeek).Unix()/int64(store.PersonUsageBucket/time.Second)), time.Time{})
				if err != nil {
					t.Fatal(err)
				}
				whole, _ := svcBudgets(mustSettings(t, h), svc)
				gd := svcBudgetState(svc, whole, legacySvcRowsOf(rows, tenant), SvcErrTenantLimit, now)
				wd := legacySvcBudgetState(svc, whole, legacySvcRowsOf(rows, tenant), SvcErrTenantLimit, now)
				same("svc display "+tenant+" · "+ctx, [2]any{gd, gd.Message}, [2]any{wd, wd.Message}, nil, nil)
			}
		}
	}
	// the matrix must have exercised every verdict, not only «allowed»
	seen := map[string]bool{}
	for i := range persons {
		set(PersonBudgetPrefix+pBob, persons[i])
		for _, tr := range trials {
			set(MemberLimitsPrefix+pBob, tr)
			for _, org := range orgs {
				set(OrgBudgetPrefix+"acme", org)
				st, _ := h.srv.personBudgetState(pBob, last)
				seen[st.Window] = true
				if want, _ := h.srv.legacyPersonBudgetState(pBob, last); st.Window != want.Window || st.Message != want.Message {
					t.Fatalf("bob %q %q %q: %+v vs %+v", persons[i], tr, org, st, want)
				}
			}
		}
	}
	for _, w := range []string{"", "5h", "week", "trial", "trial_tokens", "trial_usd", "org_5h", "org_week", "org_month"} {
		if !seen[w] {
			t.Errorf("no combination reached window %q", w)
		}
	}
	for _, code := range []string{SvcErrQuotaExceeded, SvcErrTenantLimit} {
		if !seenSvc[code] {
			t.Errorf("no combination reached the service verdict %q", code)
		}
	}
	for _, k := range []string{PersonBudgetExceeded, OrgBudgetExceeded, "fallback"} {
		if !seenSite[k] {
			t.Errorf("no combination refused at the call sites with %q", k)
		}
	}
	if n == 0 {
		t.Fatal("nothing compared")
	}
}

// TestBudgetReadFailureAtCallSites: a ledger that cannot be read is handled
// at each call site as it was before the move — resolve lets the request
// through, the Bedrock fallback refuses, a service's pass check refuses
// nothing, and the usage answer is an error (500), never a silent «allowed».
func TestBudgetReadFailureAtCallSites(t *testing.T) {
	h, _, _ := policyRig(t)
	const svc = "svc:space"
	for k, v := range map[string]string{
		PersonBudgetPrefix + pAlice: "5h=1,week=1",
		SvcBudgetPrefix + "space":   "day=1",
		OrgBudgetPrefix + "acme":    "5h=1",
	} {
		if err := h.srv.Store.SetFleetSetting(k, v, time.Now()); err != nil {
			t.Fatal(err)
		}
	}
	if err := h.srv.Store.AddPoolUsage(store.PoolUsage{Principal: pAlice, Provider: credvault.Claude, In: 100, Requests: 1, At: time.Now()}); err != nil {
		t.Fatal(err)
	}
	// with the ledger readable, alice is over: the sites refuse
	if over, _, _ := (credHub{h.srv}).BudgetVerdict(&credgate.PassClaims{Principal: pAlice}); !over {
		t.Fatal("alice should be over with the ledger readable")
	}
	if _, err := h.srv.Store.DB().Exec(`ALTER TABLE pool_usage RENAME TO pool_usage_gone`); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _, _ = h.srv.Store.DB().Exec(`ALTER TABLE pool_usage_gone RENAME TO pool_usage`) })
	now := time.Now()
	for _, p := range []string{pAlice, svc} {
		c := &credgate.PassClaims{Principal: p}
		// resolve: allowed — today and after the move
		if over, code, msg := (credHub{h.srv}).BudgetVerdict(c); over {
			t.Fatalf("resolve %s on a failed read: over %s %q; want let through", p, code, msg)
		}
		if lv, lerr := h.srv.legacyPersonBudgetState(p, now); lerr == nil && lv.Over {
			t.Fatalf("legacy oracle read the broken ledger: %+v", lv)
		}
		// the fallback: refused (fails closed), as legacy's err != nil refused
		fo, ferr := h.srv.fallbackBudget(c, now)()
		if !fo || ferr == nil {
			t.Fatalf("fallback %s on a failed read: over=%v err=%v; want refused with the error", p, fo, ferr)
		}
		if _, lerr := h.srv.legacyPersonBudgetState(p, now); lerr == nil {
			t.Fatal("legacy read did not fail either: the rig broke nothing")
		}
	}
	// a service's own check: the failure is an error, its refusal «nothing»
	if _, err := h.srv.svcBudgetCheck(svc, "", now); err == nil {
		t.Fatal("svc check on a failed read: no error")
	}
	if _, over := h.srv.svcBudgetRefusal(svc, "", now); over {
		t.Fatal("svc refusal on a failed read: refused; want nothing refused")
	}
	if _, err := h.srv.orgBudgetState("acme", now); err == nil {
		t.Fatal("org state on a failed read: no error")
	}
}

func mustSettings(t *testing.T, h *harness) map[string]string {
	t.Helper()
	m, err := h.srv.Store.FleetSettings()
	if err != nil {
		t.Fatal(err)
	}
	return m
}
