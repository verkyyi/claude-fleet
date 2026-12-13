package api

import (
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"strings"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credvault"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/credproxy"
)

// A standing pass opened to DeepSeek (fleet.svc.<name>.providers): Codex
// stays the default; a service opened to DeepSeek gets it only when it asks
// (or when DeepSeek is all it is opened to), through the central proxy's
// /v1/proxy/deepseek/ route, held to the service's ordinary credential
// allowlist ("*" covers the key, a named list must name it), and closed
// again at once — renewals too.

// newDSRig is a cpRig whose proxy sends DeepSeek to the same fake upstream,
// with a pool DeepSeek key in the vault.
func newDSRig(t *testing.T) *cpRig {
	t.Helper()
	r := newCPRigWith(t, func(c *credproxy.Config) { c.DeepSeekURL = c.AnthropicURL })
	if err := r.h.srv.Vault.Put(store.PoolPrincipal, credvault.DeepSeek, "ds-pool", credvault.Secret{APIKey: dsKey}); err != nil {
		t.Fatal(err)
	}
	return r
}

// dsCall is one request through the proxy's DeepSeek route.
func (r *cpRig) dsCall(t *testing.T, cred string) (int, string) {
	t.Helper()
	req, _ := http.NewRequest(http.MethodPost, r.proxy.URL+"/v1/proxy/deepseek/v1/messages", strings.NewReader(`{"model":"deepseek-chat","messages":[]}`))
	req.Header.Set("Authorization", "Bearer "+cred)
	res, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer res.Body.Close()
	b, _ := io.ReadAll(res.Body)
	return res.StatusCode, string(b)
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
		rows, _ := r.h.srv.Store.SvcUsageSince("svc:example", "", time.Now().Add(-time.Hour), time.Time{})
		var n int64
		for _, x := range rows {
			n += x.Tokens()
		}
		return n == 150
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
	putSetting(t, r.h, key, "codex,deepseek", http.StatusOK) // no extra rule at the setting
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
