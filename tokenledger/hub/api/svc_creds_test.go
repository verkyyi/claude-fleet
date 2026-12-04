package api

import (
	"net/http"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credvault"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// Lending the Codex pool to another hub (svc_creds.go, claude-fleet#5846).

func TestSvcCredentialsLendsCodexPoolOnly(t *testing.T) {
	h := newCPRig(t).h
	if err := h.srv.Vault.Put(store.PoolPrincipal, credvault.Claude, "poolcl", credvault.Secret{RefreshToken: "rt-cl"}); err != nil {
		t.Fatal(err)
	}
	// a token without creds:lease borrows nothing
	other := svcStandingSetup(t, h, "xiaoerge", "pass:issue")
	if st, _ := svcDo(t, h, http.MethodPost, SvcCredentialsPath, other, nil); st != http.StatusForbidden {
		t.Fatalf("without creds:lease: %d", st)
	}

	tok := svcSetup(t, h, "internal-hub", "creds:lease")
	// no allowlist: a service may use nothing — the row comes back withdrawn
	st, out := svcDo(t, h, http.MethodPost, SvcCredentialsPath, tok, nil)
	if st != http.StatusOK || len(out["credentials"].([]any)) != 0 || len(out["withdrawn"].([]any)) != 1 {
		t.Fatalf("no allowlist: %d %v", st, out)
	}

	if err := h.srv.Store.SetFleetSetting(credUserKey("svc:internal-hub"), `"*"`, time.Now()); err != nil {
		t.Fatal(err)
	}
	if err := h.srv.Store.SetFleetSetting(PoolPausedPrefix+"poolcx", "on", time.Now()); err != nil {
		t.Fatal(err)
	}
	st, out = svcDo(t, h, http.MethodPost, SvcCredentialsPath, tok, map[string]any{"accounts": []string{"poolcx"}})
	creds := out["credentials"].([]any)
	if st != http.StatusOK || len(creds) != 1 {
		t.Fatalf("lend: %d %v", st, out)
	}
	c := creds[0].(map[string]any)
	acc, _ := c["access"].(map[string]any)
	if c["paused"] != true || c["provider"] != credvault.Codex || c["account"] != "poolcx" || acc == nil || acc["access_token"] == "" {
		t.Fatalf("lent %v", c)
	}
	if _, has := acc["refresh_token"]; has {
		t.Fatal("a refresh token was lent")
	}
	// the claude pool row is never lent
	st, out = svcDo(t, h, http.MethodPost, SvcCredentialsPath, tok, map[string]any{"accounts": []string{"poolcl"}})
	if st != http.StatusOK || len(out["credentials"].([]any)) != 0 {
		t.Fatalf("claude lent: %v", out)
	}
	rows, err := h.srv.Store.CredAuditLog("svc:internal-hub", 10)
	if err != nil || len(rows) == 0 || rows[0].Action != store.CredIssue {
		t.Fatalf("audit %+v %v", rows, err)
	}

	// a refusal reported by the borrower drops the cached access
	fp := credvault.AccessFingerprint(acc["access_token"].(string))
	if st, _ := svcDo(t, h, http.MethodPost, SvcCredentialsPath, tok, map[string]any{
		"upstream_rejected": []map[string]string{{"provider": credvault.Codex, "account": "poolcx", "fingerprint": fp, "error": "token_revoked"}},
	}); st != http.StatusOK {
		t.Fatalf("reject: %d", st)
	}
	log, _ := h.srv.Store.CredAuditLog("", 50)
	seen := false
	for _, a := range log {
		seen = seen || a.Action == store.CredUpstreamRejected && a.Account == "poolcx"
	}
	if !seen {
		t.Fatal("the borrower's refusal was not recorded")
	}
}
