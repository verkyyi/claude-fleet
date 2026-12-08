package api

import (
	"net/http"
	"testing"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credvault"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// TestCredentialPutIgnoresRemoteEmbedded: with no credential gateway URL, a
// credentials put whose secret carries a "remote" object is stored as before
// ③c — the field is ignored (it was an unknown field), never a 400; the
// stored secret holds no remote part.
func TestCredentialPutIgnoresRemoteEmbedded(t *testing.T) {
	r := newCPRig(t)
	body := map[string]any{"action": "put", "principal_id": store.PoolPrincipal, "provider": credvault.Codex,
		"account": "withremote", "secret": map[string]any{"refresh_token": "rt-plain", "account_id": "aid-x",
			"remote": map[string]any{"url": "http://core.example", "owner": "pool", "account": "a", "key": "fgk_x"}}}
	if code, out := r.h.post(t, "/v1/fleet/credentials", body); code != http.StatusOK {
		t.Fatalf("put with a remote field: %d %v", code, out)
	}
	c, err := r.h.srv.Store.Credential(store.PoolPrincipal, credvault.Codex, "withremote")
	if err != nil || c == nil {
		t.Fatalf("not stored: %v", err)
	}
	var s credvault.Secret
	if err := r.h.srv.Vault.Sealer.Open(c.SecretSealed, &s, c.PrincipalID, c.Provider, c.Account, "secret"); err != nil {
		t.Fatal(err)
	}
	if s.Remote != nil || s.RefreshToken != "rt-plain" {
		t.Fatalf("stored %+v", s)
	}
}
