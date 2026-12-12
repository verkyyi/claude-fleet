package api

import (
	"net/http"
	"strings"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credvault"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// A standing pass opened to Claude (fleet.svc.<name>.providers): Codex stays
// the default; a service opened to Claude gets it only when it asks, through
// the central proxy, metered under the service, held to its budget, yielding
// a tight pool at every resolve. BREAK-IT svc-standing-claude-unasked ·
// svc-standing-claude-sticks.

func claudePool(t *testing.T, r *cpRig, accts ...string) {
	t.Helper()
	for _, acct := range accts {
		if err := r.h.srv.Vault.Put(store.PoolPrincipal, credvault.Claude, acct, credvault.Secret{RefreshToken: "rt-" + acct}); err != nil {
			t.Fatal(err)
		}
	}
}

func TestSvcPassClaudeOnlyWhenOpened(t *testing.T) {
	r := newCPRig(t)
	claudePool(t, r, "pool1")
	tok := svcStandingSetup(t, r.h, "livepage-us", "pass:issue")
	ask := map[string]any{"providers": []string{"codex", "claude"}}
	if st, o := svcDo(t, r.h, http.MethodPost, SvcPassPath, tok, ask); st != http.StatusBadRequest {
		t.Fatalf("claude, the service not opened → %d %v; want 400", st, o)
	}
	// the setting: validated, normalised
	putSetting(t, r.h, credgate.SvcProvidersKey("svc:livepage-us"), "codex,gemini", http.StatusBadRequest)
	putSetting(t, r.h, credgate.SvcProvidersKey("svc:livepage-us"), " Codex , claude,codex", http.StatusOK)
	if s, _ := r.h.srv.Store.FleetSettings(); s[credgate.SvcProvidersKey("svc:livepage-us")] != "codex,claude" {
		t.Fatalf("stored %q", s[credgate.SvcProvidersKey("svc:livepage-us")])
	}
	// nothing asked: still Codex alone (an old caller is byte for byte)
	plain := svcPassMint(t, r.h, tok, nil)
	if ps := plain["providers"].([]any); len(ps) != 1 || ps[0] != credvault.Codex {
		t.Fatalf("nothing asked → %v; want codex", ps)
	}
	if st, _ := r.call(t, credvault.Claude, plain["cred"].(string)); st == 200 {
		t.Fatal("a codex-only standing pass reached claude")
	}
	out := svcPassMint(t, r.h, tok, ask)
	if ps := out["providers"].([]any); len(ps) != 2 {
		t.Fatalf("providers %v", ps)
	}
	if !svcAudited(t, r.h, "svc.pass.issue", "ok") {
		t.Fatal("no svc.pass.issue audit")
	}
	cred := out["cred"].(string)
	if st, body := r.call(t, credvault.Claude, cred); st != 200 {
		t.Fatalf("claude through the opened standing pass → %d %s", st, body)
	}
	if st, body := r.call(t, credvault.Codex, cred); st != 200 {
		t.Fatalf("codex through it → %d %s", st, body)
	}
	if acct, _ := r.boundTo(t, "svc-standing/livepage-us"); acct != "pool1" {
		t.Fatalf("bound to %q; a service draws the pool", acct)
	}
	metered := func() int64 {
		rows, err := r.h.srv.Store.SvcUsageSince("svc:livepage-us", "", time.Now().Add(-time.Hour), time.Time{})
		if err != nil {
			t.Fatal(err)
		}
		var n int64
		for _, x := range rows {
			n += x.Tokens()
		}
		return n
	}
	waitFor(t, 3*time.Second, "both calls metered under svc:livepage-us", func() bool { return metered() == 300 })

	// over its budget: claude refused at resolve too, a person is not
	putSetting(t, r.h, SvcBudgetPrefix+"livepage-us", "day=300", http.StatusOK)
	r.pastCache()
	if st, body := r.call(t, credvault.Claude, cred); st != http.StatusForbidden || !strings.Contains(body, PersonBudgetExceeded) {
		t.Fatalf("claude over the service's budget → %d %s; want 403", st, body)
	}
	frank, _ := r.issue(t, fidA)
	if st, body := r.call(t, credvault.Claude, frank); st != 200 {
		t.Fatalf("a person, the service over its budget → %d %s", st, body)
	}
	putSetting(t, r.h, SvcBudgetPrefix+"livepage-us", "", http.StatusOK)

	// closed again: no new claude pass (a live one runs out within its life)
	putSetting(t, r.h, credgate.SvcProvidersKey("svc:livepage-us"), "", http.StatusOK)
	if st, o := svcDo(t, r.h, http.MethodPost, SvcPassPath, tok, ask); st != http.StatusBadRequest {
		t.Fatalf("claude after the service was closed → %d %v; want 400", st, o)
	}
}

// Opened to Claude but no Claude subscription on the allowlist: 403, nothing.
func TestSvcPassClaudeNeedsAllowlist(t *testing.T) {
	r := newCPRig(t)
	tok := svcSetup(t, r.h, "livepage-us", "pass:issue")
	if err := r.h.srv.Store.SetFleetSetting(credUserKey("svc:livepage-us"), `"codex:*"`, time.Now()); err != nil {
		t.Fatal(err)
	}
	claudePool(t, r, "pool1")
	putSetting(t, r.h, credgate.SvcProvidersKey("svc:livepage-us"), "codex,claude", http.StatusOK)
	st, o := svcDo(t, r.h, http.MethodPost, SvcPassPath, tok, map[string]any{"providers": []string{"codex", "claude"}})
	if st != http.StatusForbidden || o["error_code"] != "no_credential" {
		t.Fatalf("no claude on the allowlist → %d %v; want 403 no_credential", st, o)
	}
}

// A standing Claude pass yields at every resolve: once its account crosses
// yield_pct the next resolve moves it; all tight ⇒ it waits, a person not.
func TestSvcPassClaudeYieldsEveryResolve(t *testing.T) {
	r := newCPRig(t)
	claudePool(t, r, "pool1", "pool2")
	tok := svcStandingSetup(t, r.h, "livepage-us", "pass:issue")
	putSetting(t, r.h, credgate.SvcProvidersKey("svc:livepage-us"), "claude", http.StatusOK)
	out := svcPassMint(t, r.h, tok, nil) // opened to claude alone: nothing asked is claude
	if ps := out["providers"].([]any); len(ps) != 1 || ps[0] != credvault.Claude {
		t.Fatalf("providers %v; want claude", ps)
	}
	cred := out["cred"].(string)
	if st, body := r.call(t, credvault.Claude, cred); st != 200 {
		t.Fatalf("first call → %d %s", st, body)
	}
	first, _ := r.boundTo(t, "svc-standing/livepage-us")
	second := map[string]string{"pool1": "pool2", "pool2": "pool1"}[first]
	soon := time.Now().Add(48 * time.Hour)
	atLimit(t, r, store.PoolPrincipal, first, 85, soon)
	r.pastCache()
	if st, body := r.call(t, credvault.Claude, cred); st != 200 {
		t.Fatalf("second call → %d %s", st, body)
	}
	if got, _ := r.boundTo(t, "svc-standing/livepage-us"); got != second {
		t.Fatalf("%s crossed 80%%; the standing claude pass stayed on %s, want %s", first, got, second)
	}
	atLimit(t, r, store.PoolPrincipal, second, 90, soon)
	r.pastCache()
	if st, body := r.call(t, credvault.Claude, cred); st == 200 {
		t.Fatalf("every pool account tight, the standing pass still got one: %s", body)
	}
	frank, _ := r.issue(t, fidA)
	if st, body := r.call(t, credvault.Claude, frank); st != 200 {
		t.Fatalf("a person in a tight pool → %d %s", st, body)
	}
}

// The same opened standing pass in both wirings: the hub judges the
// providers, the core (embedded or on its own) signs them, the central
// proxy serves Claude on it and meters it under the service.
func TestSvcPassClaudeBothWirings(t *testing.T) {
	svcBothWirings(t, func(t *testing.T, w *svcWire) {
		h := w.h
		a := svcStandingSetup(t, h, "livepage-us", "pass:issue")
		ask := map[string]any{"providers": []string{"codex", "claude"}}
		if st, o := svcDo(t, h, http.MethodPost, SvcPassPath, a, ask); st != http.StatusBadRequest {
			t.Fatalf("claude, not opened → %d %v", st, o)
		}
		putSetting(t, h, credgate.SvcProvidersKey("svc:livepage-us"), "codex,claude", http.StatusOK)
		pa := svcPassMint(t, h, a, ask)["cred"].(string)
		if st, body := w.call(t, credvault.Claude, pa); st != http.StatusOK {
			t.Fatalf("claude through the opened standing pass → %d %s", st, body)
		}
		waitFor(t, 3*time.Second, "the claude call metered under svc:livepage-us", func() bool {
			rows, _ := w.rows.SvcUsageSince("svc:livepage-us", "", time.Now().Add(-time.Hour), time.Time{})
			for _, x := range rows {
				if x.Tokens() > 0 {
					return true
				}
			}
			return false
		})
	})
}
