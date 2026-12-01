package api

import (
	"net/http"
	"strings"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credvault"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// A switch's preflight on a central-route machine (claude-fleet#5715
// follow-up): would a Codex session started now get a pass and an account?
// ok only when it would; nothing is written either way.
func TestSessionCredTargetSaysWhatAStartWouldGet(t *testing.T) {
	h, tok5, _, _, _ := sessHarness(t)
	get := func(token, provider string) (int, map[string]any) {
		return sessDo(t, h, http.MethodGet, "/v1/fleet/session-cred/target?provider="+provider, token, "", nil)
	}
	if st, _ := get("", "codex"); st != http.StatusUnauthorized {
		t.Fatalf("no node token: HTTP %d, want 401", st)
	}
	if st, _ := get(tok5, "gemini"); st != http.StatusBadRequest {
		t.Fatalf("an unknown provider: HTTP %d, want 400", st)
	}
	// no Codex subscription anywhere this person may use: refuse, and say so
	st, out := get(tok5, "codex")
	if st != 200 || out["verdict"] != "refuse" || !strings.Contains(out["reason"].(string), "no codex subscription") {
		t.Fatalf("no Codex account: HTTP %d %v, want refuse naming it", st, out)
	}
	// the pool has one: ok, for this login's person
	if err := h.srv.Vault.Put(store.PoolPrincipal, credvault.Codex, "poolcx", credvault.Secret{RefreshToken: "rt-cx", AccountID: "aid-pool"}); err != nil {
		t.Fatal(err)
	}
	st, out = get(tok5, "codex")
	if st != 200 || out["verdict"] != "ok" || out["principal"] != "gh:1005" || out["accounts"] != float64(1) {
		t.Fatalf("a pool Codex account: HTTP %d %v, want ok for gh:1005 with 1 account", st, out)
	}
	// nothing was written: no pass, no binding
	if creds, err := h.srv.Store.SessionCreds(false, time.Now(), 100); err != nil || len(creds) != 0 {
		t.Fatalf("the preflight left %d pass(es) (err %v), want none", len(creds), err)
	}
}
