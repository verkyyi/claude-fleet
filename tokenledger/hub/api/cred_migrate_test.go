package api

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"encoding/base64"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate/corestore"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate/server"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credvault"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// credMove runs `ccquota credgate migrate`'s move between two stores and
// fails the test on a conflict or a failed check.
func credMove(t *testing.T, from, to *store.Store) *store.CredMoveReport {
	t.Helper()
	var out bytes.Buffer
	rep, err := store.CredMove(context.Background(), from, to, store.CredMoveOptions{Prune: true, Out: &out})
	if err != nil || !rep.OK() {
		t.Fatalf("move: %v %v\n%s", err, rep, out.String())
	}
	return rep
}

func credMoveRow(rep *store.CredMoveReport, table string) store.CredMoveTable {
	for _, x := range rep.Tables {
		if x.Table == table {
			return x
		}
	}
	return store.CredMoveTable{}
}

// TestCredMigrateRoundTrip (P2a): a hub with data moves to a real core and
// back. Embedded, the hub holds a source and a pass; moved into the core's
// own database (the vault and pass keys moved with them, the ciphertext
// as it is), the core opens the source and the hub — now remote — verifies
// the pass through it. While remote, the core signs a new pass, stores a
// new source and revokes the old pass; moved back, the hub — embedded again,
// with the same keys — verifies the core's pass, holds the revocation and
// leases the new source. Without the move back the core's pass is unknown to
// it (the P1 acceptance's «not issued by this hub» was the keys; this is the
// rows).
func TestCredMigrateRoundTrip(t *testing.T) {
	h, node, _, fleet, _ := sessHarness(t)
	_, sign, _ := ed25519.GenerateKey(nil)
	h.srv.RelaySignKey = sign // both pass keys move with the rows (fcp-h1's and fcp-h2's)
	hubVault := h.srv.Vault
	exp := time.Now().Add(24 * time.Hour)
	if err := hubVault.Put(store.PoolPrincipal, credvault.Claude, "a1", credvault.Secret{SetupToken: "sk-ant-oat01-moved", ExpiresAt: &exp}); err != nil {
		t.Fatal(err)
	}
	p0 := sessIssue(t, h, node, fleet, map[string]any{"providers": []string{"claude"}})["cred"].(string)

	// --- the core: its own database, the hub's rows moved in
	core, err := store.OpenMoveEnd(filepath.Join(t.TempDir(), "core.db"), store.MoveTarget)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { core.Close() })
	rep := credMove(t, h.srv.Store, core)
	if x := credMoveRow(rep, "fleet_credentials"); x.Insert != 1 {
		t.Fatalf("sources moved: %+v", x)
	}
	if x := credMoveRow(rep, "fleet_session_creds"); x.Insert != 1 {
		t.Fatalf("passes moved: %+v", x)
	}
	// the same vault key, now the core's (CRED-GATEWAY §5.8 step 2)
	coreVault := &credvault.Vault{Store: core, Sealer: hubVault.Sealer, Refresher: &stubRefresher{}}
	if a, err := coreVault.Lease(context.Background(), store.PoolPrincipal, credvault.Claude, "a1"); err != nil || a.AccessToken != "sk-ant-oat01-moved" {
		t.Fatalf("the core does not open the moved source: %+v %v", a, err)
	}
	pub, priv, _ := ed25519.GenerateKey(nil)
	now := time.Now()
	if err := core.PutCredgateCaller(corestore.Caller{ID: "hub", PublicKey: base64.StdEncoding.EncodeToString(pub),
		Scopes: credgate.AllScopes, Subjects: []string{"p:*", "svc:*", "m:*", "org:*"}, Enabled: true}, now); err != nil {
		t.Fatal(err)
	}
	key, _, err := credgate.MintCallerKey(core, "hub", nil, now)
	if err != nil {
		t.Fatal(err)
	}
	srv := httptest.NewServer(server.New(server.Config{ID: "credgate-test", Store: core, Vault: coreVault,
		SessionKey: h.srv.SessionCredKey, SignKey: sign, Logf: t.Logf}))
	t.Cleanup(srv.Close)
	rem, err := credgate.NewRemote(credgate.RemoteConfig{URL: srv.URL, Key: key, CallerID: "hub", SignKey: priv,
		Audience: "credgate-test", Retries: -1, Timeout: 2 * time.Second, Logf: t.Logf})
	if err != nil {
		t.Fatal(err)
	}
	switchTo := func(r *credgate.Remote, v *credvault.Vault) {
		h.http.Close()
		h.srv.CredRemote, h.srv.Vault = r, v
		h.http = httptest.NewServer(h.srv.Handler())
	}
	switchTo(rem, nil) // remote: the hub holds no vault
	if err := h.srv.PushCredDocs(context.Background()); err != nil {
		t.Fatal(err)
	}
	if out := sessVerify(t, h, map[string]any{"cred": p0}); out["valid"] != true {
		t.Fatalf("remote: the embedded pass does not verify at the core: %v", out)
	}

	// --- remote: the core signs, stores, revokes
	p1 := sessIssue(t, h, node, fleet, map[string]any{"providers": []string{"claude"}})["cred"].(string)
	if out := sessVerify(t, h, map[string]any{"cred": p1}); out["valid"] != true {
		t.Fatalf("remote pass: %v", out)
	}
	if err := coreVault.Put("gh:1005", credvault.Claude, "own", credvault.Secret{SetupToken: "sk-ant-oat01-remote", ExpiresAt: &exp}); err != nil {
		t.Fatal(err)
	}
	id0 := passID(h, p0)
	if ok, err := core.RevokeSessionCred(id0, "admin", "left", time.Now()); err != nil || !ok {
		t.Fatalf("revoke at the core: %v %v", ok, err)
	}

	// --- back to embedded without the move: the core's pass is unknown
	switchTo(nil, hubVault)
	if out := sessVerify(t, h, map[string]any{"cred": p1}); out["valid"] == true || !strings.Contains(out["reason"].(string), "unknown pass") {
		t.Fatalf("embedded, not moved back: %v", out)
	}

	// --- moved back
	rep = credMove(t, core, h.srv.Store)
	if x := credMoveRow(rep, "fleet_session_creds"); x.Insert != 1 || x.Update != 1 {
		t.Fatalf("passes moved back: %+v", x)
	}
	if out := sessVerify(t, h, map[string]any{"cred": p1}); out["valid"] != true {
		t.Fatalf("embedded: the core's pass does not verify after the move back: %v", out)
	}
	if out := sessVerify(t, h, map[string]any{"cred": p0}); out["valid"] == true || out["revoked"] != true {
		t.Fatalf("embedded: the core's revocation was lost: %v", out)
	}
	if a, err := hubVault.Lease(context.Background(), "gh:1005", credvault.Claude, "own"); err != nil || a.AccessToken != "sk-ant-oat01-remote" {
		t.Fatalf("embedded: the source stored while remote: %+v %v", a, err)
	}
	// a pass the embedded hub signs now still verifies (keys unchanged)
	p2 := sessIssue(t, h, node, fleet, map[string]any{"providers": []string{"claude"}})["cred"].(string)
	if out := sessVerify(t, h, map[string]any{"cred": p2}); out["valid"] != true {
		t.Fatalf("embedded pass after the round trip: %v", out)
	}

	// --- and remote again: the core takes the embedded period's rows, keeps
	// its own newer ones
	rep = credMove(t, h.srv.Store, core)
	if x := credMoveRow(rep, "fleet_session_creds"); x.Insert != 1 || x.Conflicts != 0 {
		t.Fatalf("passes moved in again: %+v", x)
	}
	switchTo(rem, nil)
	for _, p := range []string{p1, p2} {
		if out := sessVerify(t, h, map[string]any{"cred": p}); out["valid"] != true {
			t.Fatalf("remote again: %v", out)
		}
	}
}
