package api

import (
	"encoding/json"
	"net/http"
	"strings"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// claude-fleet T796: a trial member reads their own limits on /v1/me/usage —
// days left, tokens used against the ceiling, the session count, one state —
// asks to 转正 once, and the admin's person-usage shows the ask. Tokens are
// counted as every limit counts them: a cache read is not one.
func TestMeUsageTrial(t *testing.T) {
	h := newFullGitHubHarness(t, nil, "ivan")
	now := time.Now()
	h.srv.budgetNow = func() time.Time { return now }
	for _, u := range []fakeGHUser{ghBob, ghCarol} {
		h.addUser(t, u)
		if _, err := h.srv.Store.AdoptPrincipal(githubPrincipal(u.ID), u.Login, u.Login, now); err != nil {
			t.Fatal(err)
		}
	}
	bobID := githubPrincipal(ghBob.ID)
	setHubSetting(t, h.srv, MemberLimitsPrefix+bobID,
		MemberLimits{Until: now.Add(6*24*time.Hour + time.Hour), Tokens: 1_000_000, Sessions: 1, Since: now.Add(-time.Hour)}.String())
	if err := h.srv.Store.AddPoolUsage(store.PoolUsage{Principal: bobID, Provider: "claude", Model: "claude-opus-5",
		In: 100_000, CacheWrite: 50_000, Out: 50_000, CacheRead: 9_000_000, At: now.Add(-time.Minute)}); err != nil {
		t.Fatal(err)
	}
	_, bob := h.signIn(t, ghBob)
	_, carol := h.signIn(t, ghCarol)
	_, admin := h.signIn(t, fakeGHUser{ID: 100, Login: "ivan"})

	trial := func(c *http.Cookie) *MeUsageTrial {
		t.Helper()
		code, b := rolesGet(t, h, c, "/v1/me/usage?range=today")
		if code != http.StatusOK {
			t.Fatalf("HTTP %d %s", code, b)
		}
		var a MeUsage
		if err := json.Unmarshal(b, &a); err != nil {
			t.Fatalf("%v: %s", err, b)
		}
		return a.Trial
	}
	tr := trial(bob)
	if tr == nil || tr.State != trialOK || tr.Tokens != 1_000_000 || tr.UsedTokens != 200_000 || tr.Sessions != 1 ||
		tr.DaysLeft == nil || *tr.DaysLeft != 7 || tr.Until == nil || tr.UpgradeAsked != nil {
		t.Fatalf("bob's trial = %+v", tr)
	}
	if tr := trial(carol); tr != nil {
		t.Fatalf("carol is on no trial: %+v", tr)
	}
	if code, _ := requestsDo(t, h, carol, http.MethodPost, MeTrialUpgradePath, map[string]any{}); code != http.StatusConflict {
		t.Fatalf("carol's 转正 = %d; want 409", code)
	}
	code, b := requestsDo(t, h, bob, http.MethodPost, MeTrialUpgradePath, map[string]any{})
	if code != http.StatusOK || !strings.Contains(string(b), "upgrade_asked") {
		t.Fatalf("bob's 转正 = %d %s", code, b)
	}
	first := trial(bob).UpgradeAsked
	if first == nil {
		t.Fatal("no upgrade_asked after asking")
	}
	requestsDo(t, h, bob, http.MethodPost, MeTrialUpgradePath, map[string]any{})
	if again := trial(bob).UpgradeAsked; again == nil || !again.Equal(*first) {
		t.Fatalf("asking again moved the time: %v → %v", first, again)
	}
	// T805: the admin is told once, however often bob asks
	if ns, _ := h.srv.Store.NoticesOf(githubPrincipal(100), store.NotifyKindUpgrade); len(ns) != 1 || ns[0].Refs[0] != bobID {
		t.Fatalf("the admin's 转正 notices = %+v", ns)
	}
	code, b = rolesGet(t, h, admin, "/v1/fleet/person-usage")
	var people struct {
		People []PersonBudgetState `json:"people"`
	}
	if code != http.StatusOK || json.Unmarshal(b, &people) != nil {
		t.Fatalf("person-usage = %d %s", code, b)
	}
	found := false
	for _, p := range people.People {
		if p.Principal == bobID {
			found = p.TrialTokens == 1_000_000 && p.TrialUsedTokens == 200_000 && p.TrialSessions == 1 && p.UpgradeAsked != nil
		}
	}
	if !found {
		t.Fatalf("admin's row for bob lacks the trial: %s", b)
	}

	// 80 % used: soon; all of it: spent, and the proxies refuse.
	if err := h.srv.Store.AddPoolUsage(store.PoolUsage{Principal: bobID, Provider: "claude", Model: "claude-opus-5",
		Out: 650_000, At: now.Add(-time.Minute)}); err != nil {
		t.Fatal(err)
	}
	if tr := trial(bob); tr.State != trialSoon {
		t.Fatalf("85%% used = %+v", tr)
	}
	if err := h.srv.Store.AddPoolUsage(store.PoolUsage{Principal: bobID, Provider: "claude", Model: "claude-opus-5",
		Out: 200_000, At: now.Add(-time.Minute)}); err != nil {
		t.Fatal(err)
	}
	if tr := trial(bob); tr.State != trialSpent {
		t.Fatalf("all used = %+v", tr)
	}
	st, _ := h.srv.personBudgetState(bobID, now)
	if !st.Over || st.Window != "trial_tokens" || !strings.Contains(st.Message, "试用额度已用完") || !strings.Contains(st.Message, "100 万") {
		t.Fatalf("spent state = %+v", st)
	}
}

func TestTrialStateOf(t *testing.T) {
	now := time.Date(2026, 10, 21, 8, 0, 0, 0, time.UTC)
	at := func(d time.Duration) *time.Time { u := now.Add(d); return &u }
	for _, c := range []struct {
		t    MeUsageTrial
		want string
	}{
		{MeUsageTrial{Until: at(48 * time.Hour)}, trialOK},
		{MeUsageTrial{Until: at(23 * time.Hour)}, trialSoon},
		{MeUsageTrial{Until: at(-time.Second)}, trialExpired},
		{MeUsageTrial{Tokens: 100, UsedTokens: 79}, trialOK},
		{MeUsageTrial{Tokens: 100, UsedTokens: 80}, trialSoon},
		{MeUsageTrial{Tokens: 100, UsedTokens: 100}, trialSpent},
		{MeUsageTrial{USD: 20, SpentUSD: 20}, trialSpent},
		{MeUsageTrial{Until: at(-time.Second), Tokens: 100, UsedTokens: 100}, trialExpired},
	} {
		if got := trialStateOf(&c.t, now); got != c.want {
			t.Errorf("%+v = %s; want %s", c.t, got, c.want)
		}
	}
}

// Where a plan is on sale, buying is what lifts a trial: the trial says so
// (`buy`), 申请转正 is not taken and no admin is written to, and the words that
// sent a person to ask send them to the plan. With nothing on sale all of it
// is as before.
func TestMeTrialWhereAPlanIsSold(t *testing.T) {
	h := newFullGitHubHarness(t, nil, "ivan")
	now := time.Now()
	h.srv.budgetNow = func() time.Time { return now }
	h.addUser(t, ghBob)
	if _, err := h.srv.Store.AdoptPrincipal(githubPrincipal(ghBob.ID), ghBob.Login, ghBob.Login, now); err != nil {
		t.Fatal(err)
	}
	bobID := githubPrincipal(ghBob.ID)
	setHubSetting(t, h.srv, MemberLimitsPrefix+bobID,
		MemberLimits{Until: now.Add(-time.Hour), Tokens: 1_000_000, Sessions: 1, Since: now.Add(-8 * 24 * time.Hour)}.String())
	_, bob := h.signIn(t, ghBob)
	trial := func() *MeUsageTrial {
		t.Helper()
		code, b := rolesGet(t, h, bob, "/v1/me/usage?range=today")
		var a MeUsage
		if code != http.StatusOK || json.Unmarshal(b, &a) != nil || a.Trial == nil {
			t.Fatalf("usage = %d %s", code, b)
		}
		return a.Trial
	}
	words := func() (card, mail string) {
		return h.srv.trialCard("zh", qrTried, nil, bobID, now).Description,
			livePageEndMsg(now, false, "https://fleet.example", h.srv.tmTrialBuyLink() != "").Text
	}

	// nothing on sale: an admin is who lifts it
	if tr := trial(); tr.Buy || tr.State != trialExpired {
		t.Fatalf("no plan sold: %+v", tr)
	}
	if card, mail := words(); !strings.Contains(card, "申请转正") || !strings.Contains(mail, "申请转正") {
		t.Fatalf("no plan sold, the words = %q · %q", card, mail)
	}

	h.srv.WxPay = &WxPay{}
	if tr := trial(); !tr.Buy {
		t.Fatalf("a plan is sold: %+v", tr)
	}
	code, b := requestsDo(t, h, bob, http.MethodPost, MeTrialUpgradePath, map[string]any{})
	if code != http.StatusConflict {
		t.Fatalf("申请转正 where a plan is sold = %d %s; want 409", code, b)
	}
	if tr := trial(); tr.UpgradeAsked != nil {
		t.Fatalf("a refused ask was stamped: %+v", tr)
	}
	if ns, _ := h.srv.Store.NoticesOf(githubPrincipal(100), store.NotifyKindUpgrade); len(ns) != 0 {
		t.Fatalf("the admin was written to: %+v", ns)
	}
	if card, mail := words(); strings.Contains(card, "转正") || !strings.Contains(card, "开通套餐") ||
		strings.Contains(mail, "转正") || !strings.Contains(mail, "开通套餐") {
		t.Fatalf("a plan is sold, the words = %q · %q", card, mail)
	}
	// someone the list does not name is still sent to /apply, in its words
	if n := h.srv.trialCard("zh", qrTried, nil, "", now); !strings.HasSuffix(n.URL, ApplyPath) || !strings.Contains(n.Description, "申请") {
		t.Fatalf("a stranger's card = %+v", n)
	}

	// an ask made before the plan was sold is kept as it was
	h.srv.WxPay = nil
	if code, b := requestsDo(t, h, bob, http.MethodPost, MeTrialUpgradePath, map[string]any{}); code != http.StatusOK {
		t.Fatalf("申请转正 with nothing sold = %d %s", code, b)
	}
	h.srv.WxPay = &WxPay{}
	if code, b := requestsDo(t, h, bob, http.MethodPost, MeTrialUpgradePath, map[string]any{}); code != http.StatusOK || !strings.Contains(string(b), "upgrade_asked") {
		t.Fatalf("an old ask read back = %d %s", code, b)
	}
}
