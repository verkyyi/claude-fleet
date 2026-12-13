package api

import (
	"encoding/json"
	"fmt"
	"net/http"
	"strings"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credvault"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// A standing pass opened to DeepSeek (fleet.svc.<name>.providers): Codex
// stays the default; a service opened to DeepSeek gets it only when it asks
// (or when DeepSeek is all it is opened to), through the central proxy's
// /v1/proxy/deepseek/ route, held to the service's ordinary credential
// allowlist ("*" covers every DeepSeek key in reach, a named list must name
// it), opened only under a service budget (a paid key), and closed again at
// once — renewals too — while usage already under way is still filed.
// BREAK-IT svc-standing-claude-unasked (its DeepSeek half).

// newDSRig is a cpRig with a pool DeepSeek key in the vault (the rig's proxy
// sends DeepSeek to the same fake upstream).
func newDSRig(t *testing.T) *cpRig {
	t.Helper()
	r := newCPRig(t)
	if err := r.h.srv.Vault.Put(store.PoolPrincipal, credvault.DeepSeek, "ds-pool", credvault.Secret{APIKey: dsKey}); err != nil {
		t.Fatal(err)
	}
	return r
}

// dsCall is one request through the proxy's DeepSeek route.
func (r *cpRig) dsCall(t *testing.T, cred string) (int, string) {
	t.Helper()
	return r.call(t, credvault.DeepSeek, cred)
}

// dsBudget gives svc:<name> a budget, which opening DeepSeek needs.
func dsBudget(t *testing.T, h *harness, name string) {
	t.Helper()
	putSetting(t, h, SvcBudgetPrefix+name, "day=1000000", http.StatusOK)
}

// svcMetered is what svc:<name> has used in the last hour.
func dsSvcMetered(t *testing.T, rows *store.Store, name string) int64 {
	t.Helper()
	us, err := rows.SvcUsageSince("svc:"+name, "", time.Now().Add(-time.Hour), time.Time{})
	if err != nil {
		t.Fatal(err)
	}
	var n int64
	for _, x := range us {
		n += x.Tokens()
	}
	return n
}

// svcAllowCreds sets svc:<name>'s allowlist to the named pool rows.
func svcAllowCreds(t *testing.T, h *harness, name string, rows ...[2]string) {
	t.Helper()
	ids := []string{}
	for _, pa := range rows {
		c, err := h.srv.Store.Credential(store.PoolPrincipal, pa[0], pa[1])
		if err != nil || c == nil {
			t.Fatalf("pool %s/%s: %v", pa[0], pa[1], err)
		}
		ids = append(ids, h.srv.Vault.CredentialID(*c))
	}
	b, _ := json.Marshal(ids)
	if err := h.srv.Store.SetFleetSetting(credUserKey("svc:"+name), string(b), time.Now()); err != nil {
		t.Fatal(err)
	}
}

var (
	dsRow = [2]string{credvault.DeepSeek, "ds-pool"}
	cxRow = [2]string{credvault.Codex, "poolcx"}
)

func dsProviders(t *testing.T, out map[string]any) string {
	t.Helper()
	var ps []string
	for _, p := range out["providers"].([]any) {
		ps = append(ps, fmt.Sprint(p))
	}
	return strings.Join(ps, ",")
}

func TestSvcPassDeepSeekOnlyWhenOpened(t *testing.T) {
	r := newDSRig(t)
	tok := svcSetup(t, r.h, "example", "pass:issue")
	svcAllowCreds(t, r.h, "example", cxRow, dsRow)
	key := credgate.SvcProvidersKey("svc:example")
	ask := map[string]any{"providers": []string{"deepseek"}}
	if st, o := svcDo(t, r.h, http.MethodPost, SvcPassPath, tok, ask); st != http.StatusBadRequest {
		t.Fatalf("deepseek, the service not opened → %d %v; want 400", st, o)
	}
	// the setting: validated, normalised
	if o := putSetting(t, r.h, key, "codex,gemini", http.StatusBadRequest); !strings.Contains(fmt.Sprint(o["error"]), "deepseek") {
		t.Fatalf("the refusal names the providers it takes: %v", o)
	}
	dsBudget(t, r.h, "example")
	putSetting(t, r.h, key, " Codex , DeepSeek,codex", http.StatusOK)
	if s, _ := r.h.srv.Store.FleetSettings(); s[key] != "codex,deepseek" {
		t.Fatalf("stored %q", s[key])
	}
	// nothing asked: still Codex alone — DeepSeek is never added unasked
	plain := svcPassMint(t, r.h, tok, nil)
	if got := dsProviders(t, plain); got != credvault.Codex {
		t.Fatalf("nothing asked on codex,deepseek → %s; want codex", got)
	}
	if st, _ := r.dsCall(t, plain["cred"].(string)); st == 200 {
		t.Fatal("a codex-only standing pass reached deepseek")
	}
	out := svcPassMint(t, r.h, tok, ask)
	if got := dsProviders(t, out); got != credvault.DeepSeek {
		t.Fatalf("providers %s; want deepseek", got)
	}
	cred := out["cred"].(string)
	if st, body := r.dsCall(t, cred); st != 200 {
		t.Fatalf("deepseek through the opened standing pass → %d %s", st, body)
	}
	if st, _ := r.call(t, credvault.Codex, cred); st == 200 {
		t.Fatal("a deepseek-only standing pass reached codex")
	}
	waitFor(t, 3*time.Second, "the deepseek call metered under svc:example", func() bool {
		return dsSvcMetered(t, r.h.srv.Store, "example") == 150
	})
	// opened to deepseek alone: nothing asked is deepseek, codex is 400
	putSetting(t, r.h, key, "deepseek", http.StatusOK)
	if got := dsProviders(t, svcPassMint(t, r.h, tok, nil)); got != credvault.DeepSeek {
		t.Fatalf("nothing asked, deepseek alone → %s", got)
	}
	if st, o := svcDo(t, r.h, http.MethodPost, SvcPassPath, tok, map[string]any{"providers": []string{"codex"}}); st != http.StatusBadRequest {
		t.Fatalf("codex, opened to deepseek alone → %d %v; want 400", st, o)
	}
	// closed again: no new deepseek pass
	putSetting(t, r.h, key, "", http.StatusOK)
	if st, o := svcDo(t, r.h, http.MethodPost, SvcPassPath, tok, ask); st != http.StatusBadRequest {
		t.Fatalf("deepseek after the service was closed → %d %v; want 400", st, o)
	}
}

// The ordinary allowlist holds: a named list without the DeepSeek key is 403
// no_credential (at the mint), "*" covers it, no key at all is 403 too.
func TestSvcPassDeepSeekAllowlist(t *testing.T) {
	r := newDSRig(t)
	tok := svcSetup(t, r.h, "example", "pass:issue")
	svcAllowCreds(t, r.h, "example", cxRow)
	key := credgate.SvcProvidersKey("svc:example")
	dsBudget(t, r.h, "example")
	putSetting(t, r.h, key, "codex,deepseek", http.StatusOK) // no allowlist rule at the setting
	ask := map[string]any{"providers": []string{"codex", "deepseek"}}
	st, o := svcDo(t, r.h, http.MethodPost, SvcPassPath, tok, ask)
	if st != http.StatusForbidden || o["error_code"] != "no_credential" || !strings.Contains(fmt.Sprint(o["error"]), "deepseek") {
		t.Fatalf("deepseek not on the allowlist → %d %v; want 403 no_credential", st, o)
	}
	if !svcAudited(t, r.h, "svc.pass.issue", "REFUSED") {
		t.Fatal("no REFUSED svc.pass.issue audit")
	}
	// codex alone still mints under the same list
	if got := dsProviders(t, svcPassMint(t, r.h, tok, nil)); got != credvault.Codex {
		t.Fatalf("codex under a list without deepseek → %s", got)
	}
	// "*" covers the DeepSeek key
	if err := r.h.srv.Store.SetFleetSetting(credUserKey("svc:example"), `"*"`, time.Now()); err != nil {
		t.Fatal(err)
	}
	out := svcPassMint(t, r.h, tok, ask)
	if got := dsProviders(t, out); got != "codex,deepseek" {
		t.Fatalf("providers %s", got)
	}
	if st, body := r.dsCall(t, out["cred"].(string)); st != 200 {
		t.Fatalf("deepseek under \"*\" → %d %s", st, body)
	}

	// a hub with no DeepSeek key: 403 no_credential, whatever the list
	r2 := newCPRig(t)
	tok2 := svcStandingSetup(t, r2.h, "example", "pass:issue") // "*"
	dsBudget(t, r2.h, "example")
	putSetting(t, r2.h, key, "deepseek", http.StatusOK)
	if st, o := svcDo(t, r2.h, http.MethodPost, SvcPassPath, tok2, nil); st != http.StatusForbidden || o["error_code"] != "no_credential" {
		t.Fatalf("no deepseek key in the vault → %d %v; want 403 no_credential", st, o)
	}
}

// Closed mid-life: a live DeepSeek pass stops resolving within the cache
// (provider_not_open), its renewal keeps Codex only, and a DeepSeek-only
// pass is not renewed.
func TestSvcPassDeepSeekClosedMidLife(t *testing.T) {
	r := newDSRig(t)
	tok := svcSetup(t, r.h, "example", "pass:issue")
	svcAllowCreds(t, r.h, "example", cxRow, dsRow)
	key := credgate.SvcProvidersKey("svc:example")
	dsBudget(t, r.h, "example")
	putSetting(t, r.h, key, "codex,deepseek", http.StatusOK)
	cred := svcPassMint(t, r.h, tok, map[string]any{"providers": []string{"codex", "deepseek"}})["cred"].(string)
	if st, body := r.dsCall(t, cred); st != 200 {
		t.Fatalf("deepseek while opened → %d %s", st, body)
	}
	putSetting(t, r.h, key, "codex", http.StatusOK)
	r.pastCache()
	if out := cpResolve(t, r, cred, credvault.DeepSeek); out["valid"] == true || !strings.Contains(fmt.Sprint(out), "provider_not_open") {
		t.Fatalf("deepseek resolve after the service was closed → %v; want provider_not_open", out)
	}
	if st, body := r.dsCall(t, cred); st == 200 {
		t.Fatalf("deepseek after the service was closed still served: %s", body)
	}
	// a request that went out before the close reports its usage after it:
	// still filed under the service
	waitFor(t, 3*time.Second, "the first call metered", func() bool { return dsSvcMetered(t, r.h.srv.Store, "example") == 150 })
	st, rep := sessDo(t, r.h, http.MethodPost, CredProxyUsagePath, cpToken, "", map[string]any{
		"cred": cred, "provider": credvault.DeepSeek, "account": "ds-pool", "owner": store.PoolPrincipal,
		"model": "deepseek-chat", "in": 100, "out": 50})
	if st != http.StatusOK {
		t.Fatalf("usage of a request already under way when deepseek was closed: %d %v; want it filed", st, rep)
	}
	if got := dsSvcMetered(t, r.h.srv.Store, "example"); got != 300 {
		t.Fatalf("metered %d after the late report; want 300", got)
	}
	if st, body := r.call(t, credvault.Codex, cred); st != 200 {
		t.Fatalf("codex on the same pass after closing deepseek → %d %s", st, body)
	}
	st, re := svcDo(t, r.h, http.MethodPost, SvcPassRenewPath, tok, map[string]string{"cred": cred})
	if st != http.StatusOK {
		t.Fatalf("renew: %d %v", st, re)
	}
	if got := dsProviders(t, re); got != credvault.Codex {
		t.Fatalf("renewed providers %s; want codex alone", got)
	}
	if c, _ := r.h.srv.parseSessionPass(re["cred"].(string), time.Now()); c == nil || hasString(c.Providers, credvault.DeepSeek) {
		t.Fatalf("the renewed pass still names deepseek: %+v", c)
	}
	// deepseek alone, then the service switched to codex: nothing to renew
	putSetting(t, r.h, key, "deepseek", http.StatusOK)
	only := svcPassMint(t, r.h, tok, nil)["cred"].(string)
	putSetting(t, r.h, key, "codex", http.StatusOK)
	if st, o := svcDo(t, r.h, http.MethodPost, SvcPassRenewPath, tok, map[string]string{"cred": only}); st != http.StatusForbidden {
		t.Fatalf("renewing a deepseek-only pass of a service closed to deepseek → %d %v; want 403", st, o)
	}
}

// DeepSeek is a paid key: opening it needs a service budget; without one only
// the pass_rate would cap what the service can spend.
func TestSvcPassDeepSeekNeedsBudget(t *testing.T) {
	r := newDSRig(t)
	svcStandingSetup(t, r.h, "example", "pass:issue")
	key := credgate.SvcProvidersKey("svc:example")
	for _, v := range []string{"deepseek", "codex,deepseek", "claude,deepseek"} {
		if o := putSetting(t, r.h, key, v, http.StatusBadRequest); !strings.Contains(fmt.Sprint(o["error"]), SvcBudgetPrefix+"example") {
			t.Fatalf("%q with no budget: %v; want 400 naming the budget key", v, o)
		}
	}
	putSetting(t, r.h, key, "codex", http.StatusOK) // no DeepSeek: no budget needed
	dsBudget(t, r.h, "example")
	putSetting(t, r.h, key, "codex,deepseek", http.StatusOK)
}

// A named allowlist of a Codex account and a DeepSeek key names no Claude
// account: both IDs are cred:<sha>, neither is a Claude subscription.
func TestSvcPassClaudeNotNamedByDeepSeekID(t *testing.T) {
	r := newDSRig(t)
	claudePool(t, r, "pool1")
	tok := svcSetup(t, r.h, "example", "pass:issue")
	svcAllowCreds(t, r.h, "example", cxRow, dsRow)
	key := credgate.SvcProvidersKey("svc:example")
	if o := putSetting(t, r.h, key, "codex,claude", http.StatusBadRequest); !strings.Contains(fmt.Sprint(o["error"]), "names no Claude subscription") {
		t.Fatalf("opening claude on a codex + deepseek list: %v; want 400", o)
	}
	if err := r.h.srv.Store.SetFleetSetting(key, "codex,claude", time.Now()); err != nil {
		t.Fatal(err)
	}
	st, o := svcDo(t, r.h, http.MethodPost, SvcPassPath, tok, map[string]any{"providers": []string{"codex", "claude"}})
	if st != http.StatusForbidden || o["error_code"] != "no_credential" {
		t.Fatalf("claude on a codex + deepseek list → %d %v; want 403 no_credential", st, o)
	}
}

// The same DeepSeek standing pass in both wirings: the hub judges what is
// open, the core (embedded or on its own) signs it, serves it through the
// central proxy, meters it under the service, and narrows the renewal.
func TestSvcPassDeepSeekBothWirings(t *testing.T) {
	svcBothWirings(t, func(t *testing.T, w *svcWire) {
		h := w.h
		a := svcStandingSetup(t, h, "example", "pass:issue") // "*": covers the DeepSeek key
		key := credgate.SvcProvidersKey("svc:example")
		ask := map[string]any{"providers": []string{"codex", "deepseek"}}
		if st, o := svcDo(t, h, http.MethodPost, SvcPassPath, a, ask); st != http.StatusBadRequest {
			t.Fatalf("deepseek, not opened → %d %v", st, o)
		}
		dsBudget(t, h, "example")
		putSetting(t, h, key, "codex,deepseek", http.StatusOK)
		if got := dsProviders(t, svcPassMint(t, h, a, nil)); got != credvault.Codex {
			t.Fatalf("nothing asked → %s; want codex", got)
		}
		out := svcPassMint(t, h, a, ask)
		if got := dsProviders(t, out); got != "codex,deepseek" {
			t.Fatalf("providers %s", got)
		}
		pa := out["cred"].(string)
		if st, body := w.call(t, credvault.DeepSeek, pa); st != http.StatusOK {
			t.Fatalf("deepseek through the opened standing pass → %d %s", st, body)
		}
		waitFor(t, 3*time.Second, "the deepseek call metered under svc:example", func() bool {
			return dsSvcMetered(t, w.rows, "example") > 0
		})
		putSetting(t, h, key, "codex", http.StatusOK)
		st, re := svcDo(t, h, http.MethodPost, SvcPassRenewPath, a, map[string]string{"cred": pa})
		if st != http.StatusOK || dsProviders(t, re) != credvault.Codex {
			t.Fatalf("renew after closing deepseek → %d %v; want codex alone", st, re)
		}
		putSetting(t, h, key, "deepseek", http.StatusOK)
		only := svcPassMint(t, h, a, nil)
		if got := dsProviders(t, only); got != credvault.DeepSeek {
			t.Fatalf("nothing asked, deepseek alone → %s", got)
		}
		putSetting(t, h, key, "codex", http.StatusOK)
		if st, o := svcDo(t, h, http.MethodPost, SvcPassRenewPath, a, map[string]string{"cred": only["cred"].(string)}); st != http.StatusForbidden {
			t.Fatalf("renewing a deepseek-only pass after closing deepseek → %d %v; want 403", st, o)
		}
	})
}

// While DeepSeek is open the service's budget cannot be taken away — cleared
// or all zero — and a zero budget does not open it either: one rule
// (credgate.SvcBudgetEffective) for both writes. Closed, it can be cleared.
func TestSvcPassDeepSeekBudgetHeld(t *testing.T) {
	r := newDSRig(t)
	svcStandingSetup(t, r.h, "example", "pass:issue")
	key := credgate.SvcProvidersKey("svc:example")
	bkey := SvcBudgetPrefix + "example"
	// a zero budget opens nothing, written through the route or found in the store
	putSetting(t, r.h, bkey, "day=0", http.StatusOK) // allowed: DeepSeek is not open
	putSetting(t, r.h, key, "deepseek", http.StatusBadRequest)
	if err := r.h.srv.Store.SetFleetSetting(bkey, "day=0,week=0", time.Now()); err != nil {
		t.Fatal(err)
	}
	putSetting(t, r.h, key, "codex,deepseek", http.StatusBadRequest)
	putSetting(t, r.h, bkey, "week=5M", http.StatusOK)
	putSetting(t, r.h, key, "codex,deepseek", http.StatusOK)
	for _, v := range []string{"", "day=0", "day=0,week=0", " week=0 "} {
		if o := putSetting(t, r.h, bkey, v, http.StatusBadRequest); !strings.Contains(fmt.Sprint(o["error"]), "close DeepSeek first") {
			t.Fatalf("budget %q while deepseek is open: %v; want 400 saying to close deepseek first", v, o)
		}
	}
	putSetting(t, r.h, bkey, "day=1M", http.StatusOK) // another effective budget is fine
	if s, _ := r.h.srv.Store.FleetSettings(); s[bkey] != "day=1000000" {
		t.Fatalf("budget stored %q", s[bkey])
	}
	putSetting(t, r.h, key, "codex", http.StatusOK)
	putSetting(t, r.h, bkey, "", http.StatusOK)
}

// Defence in depth: a budget gone behind the settings route (a direct store
// edit, old data) takes DeepSeek away at once — no new DeepSeek pass, a live
// one refused at resolve (provider_not_open, a soft reason: a late usage
// report is still filed), its renewal narrowed — while Codex on the same
// service is untouched. Both wirings.
func TestSvcPassDeepSeekBudgetGone(t *testing.T) {
	svcBothWirings(t, func(t *testing.T, w *svcWire) {
		h := w.h
		a := svcStandingSetup(t, h, "example", "pass:issue")
		key := credgate.SvcProvidersKey("svc:example")
		dsBudget(t, h, "example")
		putSetting(t, h, key, "codex,deepseek", http.StatusOK)
		pa := svcPassMint(t, h, a, map[string]any{"providers": []string{"codex", "deepseek"}})["cred"].(string)
		if st, body := w.call(t, credvault.DeepSeek, pa); st != http.StatusOK {
			t.Fatalf("deepseek under a budget → %d %s", st, body)
		}
		// the budget removed in the store, then told to the core as any change is
		if err := h.srv.Store.SetFleetSetting(SvcBudgetPrefix+"example", "", time.Now()); err != nil {
			t.Fatal(err)
		}
		if h.srv.CredRemote != nil {
			if err := h.srv.PushCredDocs(t.Context()); err != nil {
				t.Fatal(err)
			}
		}
		st, o := svcDo(t, h, http.MethodPost, SvcPassPath, a, map[string]any{"providers": []string{"deepseek"}})
		if st != http.StatusBadRequest || o["error_code"] != "invalid_argument" || !strings.Contains(fmt.Sprint(o["error"]), "no budget") {
			t.Fatalf("deepseek mint with the budget gone → %d %v; want 400 invalid_argument naming the budget", st, o)
		}
		if got := dsProviders(t, svcPassMint(t, h, a, nil)); got != credvault.Codex {
			t.Fatalf("codex mint with the budget gone → %s", got)
		}
		time.Sleep(cpCacheTTL + 50*time.Millisecond) // the proxy's answer cache
		if st, body := w.call(t, credvault.DeepSeek, pa); st == http.StatusOK {
			t.Fatalf("deepseek on a live pass with the budget gone still served: %s", body)
		}
		if st, body := w.call(t, credvault.Codex, pa); st != http.StatusOK {
			t.Fatalf("codex on the same pass → %d %s", st, body)
		}
		st, re := svcDo(t, h, http.MethodPost, SvcPassRenewPath, a, map[string]string{"cred": pa})
		if st != http.StatusOK || dsProviders(t, re) != credvault.Codex {
			t.Fatalf("renew with the budget gone → %d %v; want codex alone", st, re)
		}
	})
}

// The resolve's reason for a budget gone is the soft provider_not_open: the
// proxy refuses, but a late usage report is still filed (embedded hub).
func TestSvcPassDeepSeekBudgetGoneUsageFiled(t *testing.T) {
	r := newDSRig(t)
	tok := svcStandingSetup(t, r.h, "example", "pass:issue")
	dsBudget(t, r.h, "example")
	putSetting(t, r.h, credgate.SvcProvidersKey("svc:example"), "deepseek", http.StatusOK)
	cred := svcPassMint(t, r.h, tok, nil)["cred"].(string)
	if err := r.h.srv.Store.SetFleetSetting(SvcBudgetPrefix+"example", "", time.Now()); err != nil {
		t.Fatal(err)
	}
	r.pastCache()
	if out := cpResolve(t, r, cred, credvault.DeepSeek); out["valid"] == true || !strings.Contains(fmt.Sprint(out), "provider_not_open") {
		t.Fatalf("resolve with the budget gone → %v; want provider_not_open", out)
	}
	st, rep := sessDo(t, r.h, http.MethodPost, CredProxyUsagePath, cpToken, "", map[string]any{
		"cred": cred, "provider": credvault.DeepSeek, "account": "ds-pool", "owner": store.PoolPrincipal,
		"model": "deepseek-chat", "in": 100, "out": 50})
	if st != http.StatusOK || dsSvcMetered(t, r.h.srv.Store, "example") != 150 {
		t.Fatalf("late usage with the budget gone: %d %v, metered %d; want filed", st, rep, dsSvcMetered(t, r.h.srv.Store, "example"))
	}
}

// The core on its own files the usage of a DeepSeek request already in flight
// when the service was closed to DeepSeek (its usage route accepts
// credgate.ProviderClosed), while a new request is refused.
func TestSvcPassDeepSeekLateUsageSeparateCore(t *testing.T) {
	w := svcRemoteWire(t)
	h := w.h
	a := svcStandingSetup(t, h, "example", "pass:issue")
	key := credgate.SvcProvidersKey("svc:example")
	dsBudget(t, h, "example")
	putSetting(t, h, key, "codex,deepseek", http.StatusOK)
	pa := svcPassMint(t, h, a, map[string]any{"providers": []string{"codex", "deepseek"}})["cred"].(string)
	release, arrived := make(chan struct{}), make(chan struct{}, 1)
	w.holdUp(release, arrived)
	done := make(chan int, 1)
	go func() { st, _ := w.call(t, credvault.DeepSeek, pa); done <- st }()
	// the request is past the resolve and held upstream; close DeepSeek now
	select {
	case <-arrived:
	case <-time.After(5 * time.Second):
		t.Fatal("the request never reached the upstream")
	}
	putSetting(t, h, key, "codex", http.StatusOK)
	close(release)
	if st := <-done; st != http.StatusOK {
		t.Fatalf("the request in flight → %d", st)
	}
	waitFor(t, 3*time.Second, "the in-flight call's usage filed by the core", func() bool {
		return dsSvcMetered(t, w.rows, "example") > 0
	})
	time.Sleep(cpCacheTTL + 50*time.Millisecond)
	if st, body := w.call(t, credvault.DeepSeek, pa); st == http.StatusOK {
		t.Fatalf("a new deepseek request after the close served: %s", body)
	}
}
