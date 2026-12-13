package api

import (
	"encoding/json"
	"fmt"
	"hash/crc32"
	"net/http"
	"strings"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credvault"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// A standing pass opened to Claude (fleet.svc.<name>.providers): Codex stays
// the default; a service opened to Claude gets it only when it asks and its
// allowlist names Claude accounts ("*" does not cover Claude), through the
// central proxy, metered under the service, held to its budget, yielding a
// tight pool at every resolve, and closed again at once — renewals too.
// BREAK-IT svc-standing-claude-unasked · svc-standing-claude-sticks.

// claudeUUID is the account UUID claudePool gives acct (the remote wiring's
// poolcl has the same one).
func claudeUUID(acct string) string {
	return fmt.Sprintf("%08x-0000-4000-8000-000000000000", crc32.ChecksumIEEE([]byte(acct)))
}

// claudePool adds pool Claude rows, each with account UUID claudeUUID(acct).
func claudePool(t *testing.T, r *cpRig, accts ...string) {
	t.Helper()
	for _, acct := range accts {
		if err := r.h.srv.Vault.Put(store.PoolPrincipal, credvault.Claude, acct, credvault.Secret{RefreshToken: "rt-" + acct, AccountUUID: claudeUUID(acct)}); err != nil {
			t.Fatal(err)
		}
	}
}

// svcAllow sets svc:<name>'s allowlist to the pool's Codex row (when the hub
// holds the vault) plus the Claude accounts named by UUID.
func svcAllow(t *testing.T, h *harness, name string, claudeUUIDs ...string) {
	t.Helper()
	ids := append([]string{}, claudeUUIDs...)
	if h.srv.Vault != nil {
		if c, _ := h.srv.Store.Credential(store.PoolPrincipal, credvault.Codex, "poolcx"); c != nil {
			ids = append(ids, h.srv.Vault.CredentialID(*c))
		}
	}
	b, _ := json.Marshal(ids)
	if err := h.srv.Store.SetFleetSetting(credUserKey("svc:"+name), string(b), time.Now()); err != nil {
		t.Fatal(err)
	}
}

func svcStandingClaudeSetup(t *testing.T, r *cpRig, name string, accts ...string) string {
	t.Helper()
	claudePool(t, r, accts...)
	tok := svcSetup(t, r.h, name, "pass:issue")
	var uuids []string
	for _, a := range accts {
		uuids = append(uuids, claudeUUID(a))
	}
	svcAllow(t, r.h, name, uuids...)
	return tok
}

func TestSvcPassClaudeOnlyWhenOpened(t *testing.T) {
	r := newCPRig(t)
	tok := svcStandingClaudeSetup(t, r, "livepage-us", "pool1")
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
		t.Fatalf("bound to %q; want the listed pool1", acct)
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

	// opened to claude alone: an explicit ["codex"] is 400, nothing asked is claude
	putSetting(t, r.h, credgate.SvcProvidersKey("svc:livepage-us"), "claude", http.StatusOK)
	if st, o := svcDo(t, r.h, http.MethodPost, SvcPassPath, tok, map[string]any{"providers": []string{"codex"}}); st != http.StatusBadRequest {
		t.Fatalf("codex, opened to claude alone → %d %v; want 400", st, o)
	}
	if ps := svcPassMint(t, r.h, tok, nil)["providers"].([]any); len(ps) != 1 || ps[0] != credvault.Claude {
		t.Fatalf("nothing asked, claude alone → %v", ps)
	}
	// closed again: no new claude pass
	putSetting(t, r.h, credgate.SvcProvidersKey("svc:livepage-us"), "", http.StatusOK)
	if st, o := svcDo(t, r.h, http.MethodPost, SvcPassPath, tok, ask); st != http.StatusBadRequest {
		t.Fatalf("claude after the service was closed → %d %v; want 400", st, o)
	}
}

// Closed mid-life: a live Claude pass stops reaching Claude within the cache,
// its renewal keeps Codex only, and a Claude-only pass is not renewed.
func TestSvcPassClaudeClosedMidLife(t *testing.T) {
	r := newCPRig(t)
	tok := svcStandingClaudeSetup(t, r, "livepage-us", "pool1")
	key := credgate.SvcProvidersKey("svc:livepage-us")
	putSetting(t, r.h, key, "codex,claude", http.StatusOK)
	out := svcPassMint(t, r.h, tok, map[string]any{"providers": []string{"codex", "claude"}})
	cred := out["cred"].(string)
	if st, body := r.call(t, credvault.Claude, cred); st != 200 {
		t.Fatalf("claude while opened → %d %s", st, body)
	}
	putSetting(t, r.h, key, "", http.StatusOK)
	r.pastCache()
	if st, body := r.call(t, credvault.Claude, cred); st == 200 {
		t.Fatalf("claude after the service was closed still served: %s", body)
	}
	if st, body := r.call(t, credvault.Codex, cred); st != 200 {
		t.Fatalf("codex on the same pass after closing claude → %d %s", st, body)
	}
	st, re := svcDo(t, r.h, http.MethodPost, SvcPassRenewPath, tok, map[string]string{"cred": cred})
	if st != http.StatusOK {
		t.Fatalf("renew: %d %v", st, re)
	}
	if ps := re["providers"].([]any); len(ps) != 1 || ps[0] != credvault.Codex {
		t.Fatalf("renewed providers %v; want codex alone", ps)
	}
	if c, _ := r.h.srv.parseSessionPass(re["cred"].(string), time.Now()); c == nil || hasString(c.Providers, credvault.Claude) {
		t.Fatalf("the renewed pass still names claude: %+v", c)
	}
	// claude alone, then the service switched to codex: nothing to renew
	putSetting(t, r.h, key, "claude", http.StatusOK)
	only := svcPassMint(t, r.h, tok, nil)["cred"].(string)
	putSetting(t, r.h, key, "codex", http.StatusOK)
	if st, o := svcDo(t, r.h, http.MethodPost, SvcPassRenewPath, tok, map[string]string{"cred": only}); st != http.StatusForbidden {
		t.Fatalf("renewing a claude-only pass of a service closed to claude → %d %v; want 403", st, o)
	}
}

// "*" does not cover Claude for a standing pass: opening Claude on such a
// service is refused at the setting, at the mint, and at the resolve.
func TestSvcPassClaudeStarAllowlist(t *testing.T) {
	r := newCPRig(t)
	claudePool(t, r, "pool1")
	tok := svcStandingSetup(t, r.h, "livepage-us", "pass:issue") // "*"
	key := credgate.SvcProvidersKey("svc:livepage-us")
	if o := putSetting(t, r.h, key, "codex,claude", http.StatusBadRequest); !strings.Contains(o["error"].(string), "names no Claude subscription") {
		t.Fatalf("the refusal says why: %v", o)
	}
	// set behind the settings route: the mint still refuses
	if err := r.h.srv.Store.SetFleetSetting(key, "codex,claude", time.Now()); err != nil {
		t.Fatal(err)
	}
	st, o := svcDo(t, r.h, http.MethodPost, SvcPassPath, tok, map[string]any{"providers": []string{"claude"}})
	if st != http.StatusForbidden || o["error_code"] != "no_credential" {
		t.Fatalf("claude with a \"*\" allowlist → %d %v; want 403 no_credential", st, o)
	}
	// a pass minted under a list naming Claude, the list then widened to "*"
	svcAllow(t, r.h, "livepage-us", claudeUUID("pool1"))
	cred := svcPassMint(t, r.h, tok, map[string]any{"providers": []string{"claude"}})["cred"].(string)
	if st, body := r.call(t, credvault.Claude, cred); st != 200 {
		t.Fatalf("claude, listed → %d %s", st, body)
	}
	if err := r.h.srv.Store.SetFleetSetting(credUserKey("svc:livepage-us"), `"*"`, time.Now()); err != nil {
		t.Fatal(err)
	}
	r.pastCache()
	if st, body := r.call(t, credvault.Claude, cred); st == 200 {
		t.Fatalf("claude after the list went back to \"*\": %s", body)
	}
}

// Opened to Claude but the listed Claude account is not in the pool: the
// setting is 400 (the list names no Claude account it can use), and set
// behind the settings route the mint is 403.
func TestSvcPassClaudeNeedsAllowlist(t *testing.T) {
	r := newCPRig(t)
	tok := svcSetup(t, r.h, "livepage-us", "pass:issue")
	claudePool(t, r, "pool1")
	svcAllow(t, r.h, "livepage-us", claudeUUID("elsewhere"))
	putSetting(t, r.h, credgate.SvcProvidersKey("svc:livepage-us"), "codex,claude", http.StatusBadRequest)
	if err := r.h.srv.Store.SetFleetSetting(credgate.SvcProvidersKey("svc:livepage-us"), "codex,claude", time.Now()); err != nil {
		t.Fatal(err)
	}
	st, o := svcDo(t, r.h, http.MethodPost, SvcPassPath, tok, map[string]any{"providers": []string{"codex", "claude"}})
	if st != http.StatusForbidden || o["error_code"] != "no_credential" {
		t.Fatalf("no listed claude in the pool → %d %v; want 403 no_credential", st, o)
	}
}

// A standing Claude pass yields at every resolve: once its account crosses
// yield_pct the next resolve moves it; all tight ⇒ it waits, a person not.
func TestSvcPassClaudeYieldsEveryResolve(t *testing.T) {
	r := newCPRig(t)
	tok := svcStandingClaudeSetup(t, r, "livepage-us", "pool1", "pool2")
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
// providers, the core (embedded or on its own) signs them and re-judges them
// at verify; the central proxy serves Claude on it and meters it under the
// service; closed, Claude stops and the renewal drops it.
func TestSvcPassClaudeBothWirings(t *testing.T) {
	svcBothWirings(t, func(t *testing.T, w *svcWire) {
		h := w.h
		a := svcSetup(t, h, "livepage-us", "pass:issue")
		svcAllow(t, h, "livepage-us", claudeUUID("poolcl"))
		key := credgate.SvcProvidersKey("svc:livepage-us")
		ask := map[string]any{"providers": []string{"claude"}}
		if st, o := svcDo(t, h, http.MethodPost, SvcPassPath, a, ask); st != http.StatusBadRequest {
			t.Fatalf("claude, not opened → %d %v", st, o)
		}
		putSetting(t, h, key, "claude", http.StatusOK)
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
		putSetting(t, h, key, "codex", http.StatusOK)
		if st, o := svcDo(t, h, http.MethodPost, SvcPassRenewPath, a, map[string]string{"cred": pa}); st != http.StatusForbidden {
			t.Fatalf("renewing a claude-only pass after closing claude → %d %v; want 403", st, o)
		}
	})
}
