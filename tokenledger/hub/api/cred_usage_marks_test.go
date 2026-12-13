package api

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate/corestore"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate/server"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credvault"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/credproxy"
)

// TestCredgateUsageMarksStored (CRED-GATEWAY.md §7 ⑤b 第 3 条, BREAK-IT
// credgate-usage-mark-unstored): a remote core on this package's database —
// SQLite here, Postgres in the tokenledger-pg leg (CCQUOTA_DB_URL) — marks the
// account a pass was resolved to and the Bedrock account its fallback granted,
// and a usage report reads those marks once the session's binding no longer
// names the account: the session moved to another account, and the pass was
// revoked mid-request. Before the marks were spelled without NUL bytes, every
// mark failed on Postgres («usage mark … not written: invalid message format
// (SQLSTATE 08P01)») and every report that needed one answered 500.
func TestCredgateUsageMarksStored(t *testing.T) {
	st, err := store.Open(filepath.Join(t.TempDir(), "core.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { st.Close() })
	if err := st.EnsureNodes(); err != nil {
		t.Fatal(err)
	}
	now := time.Now()
	type who struct {
		id, key string
		priv    ed25519.PrivateKey
	}
	caller := func(id string, scopes, subjects []string) who {
		t.Helper()
		pub, priv, _ := ed25519.GenerateKey(nil)
		if err := st.PutCredgateCaller(corestore.Caller{ID: id, Name: id, PublicKey: base64.StdEncoding.EncodeToString(pub),
			Scopes: scopes, Subjects: subjects, Enabled: true}, now); err != nil {
			t.Fatal(err)
		}
		key, _, err := credgate.MintCallerKey(st, id, nil, now)
		if err != nil {
			t.Fatal(err)
		}
		return who{id: id, key: key, priv: priv}
	}
	hub := caller("hub", credgate.AllScopes, []string{"p:*", "svc:*", "m:*", "org:*"})
	proxy := caller("proxy", []string{credgate.ScopeProxy}, nil)
	sealer, err := credvault.NewSealer(make([]byte, 32))
	if err != nil {
		t.Fatal(err)
	}
	var mu sync.Mutex
	var logs []string
	logf := func(f string, a ...any) {
		mu.Lock()
		defer mu.Unlock()
		logs = append(logs, fmt.Sprintf(f, a...))
	}
	const coreID = "credgate-marks"
	_, sign, _ := ed25519.GenerateKey(nil)
	core := httptest.NewServer(server.New(server.Config{ID: coreID, Store: st, SessionKey: make([]byte, 32), SignKey: sign,
		Vault: &credvault.Vault{Store: st, Sealer: sealer, Refresher: &stubRefresher{}}, Logf: logf}))
	t.Cleanup(core.Close)
	rem, err := credgate.NewRemote(credgate.RemoteConfig{URL: core.URL, Key: hub.key, CallerID: hub.id, SignKey: hub.priv,
		Audience: coreID, Retries: -1, Timeout: 5 * time.Second, Logf: t.Logf})
	if err != nil {
		t.Fatal(err)
	}
	ctx := context.Background()
	push := func(key string, v any) {
		t.Helper()
		b, _ := json.Marshal(v)
		if s, ok := v.(string); ok {
			b = []byte(s)
		}
		if _, err := rem.PushPolicy(ctx, key, b, now.UnixMicro()); err != nil {
			t.Fatal(key, err)
		}
	}
	push(credgate.PolicyModeKey, map[string]bool{"strict": false})
	push("m:m1", credgate.MachinePolicy{Machine: "m1", Endpoints: []string{"ep1"}})
	push("p:gh:1", map[string]any{})
	push("fleet.fallback.bedrock", "on")
	// an account name with the separator and escapes in it: still one mark
	const acctWord = "a:own %3A+x"
	if err := rem.Put("gh:1", credgate.Codex, acctWord, credgate.Secret{RefreshToken: "rt-a", AccountID: "id-a"}); err != nil {
		t.Fatal(err)
	}
	if err := rem.Put(credgate.PoolPrincipal, credgate.Claude, "bedrock1", credgate.Secret{AWSAccessKeyID: "AKID", AWSSecretAccessKey: "sk"}); err != nil {
		t.Fatal(err)
	}
	post := func(path string, body any) (int, map[string]any) {
		t.Helper()
		b, _ := json.Marshal(body)
		hr, _ := http.NewRequest(http.MethodPost, core.URL+path, bytes.NewReader(b))
		hr.Header.Set("Authorization", "Bearer "+proxy.key)
		tok, err := (&credproxy.CoreSigner{Caller: proxy.id, Audience: coreID, Key: proxy.priv}).Sign(http.MethodPost, path, b)
		if err != nil {
			t.Fatal(err)
		}
		hr.Header.Set(credgate.ClaimsHeader, tok)
		resp, err := http.DefaultClient.Do(hr)
		if err != nil {
			t.Fatal(err)
		}
		defer resp.Body.Close()
		var m map[string]any
		_ = json.NewDecoder(resp.Body).Decode(&m)
		return resp.StatusCode, m
	}

	pc, pass, err := rem.MintPass(credgate.Claims{Sub: "gh:1", WorkerID: "f/a", Machine: "m1", Endpoint: "ep1"},
		credgate.MintRequest{Providers: []string{credgate.Codex, credgate.Claude}, TTL: time.Hour}, time.Now())
	if err != nil {
		t.Fatal(err)
	}
	code, m := post(server.ProxyResolvePath, map[string]any{"cred": pass, "provider": credgate.Codex})
	if code != http.StatusOK || m["valid"] != true || m["account"] != acctWord {
		t.Fatalf("resolve: %d %v", code, m)
	}
	code, m = post(server.ProxyFallbackPath, map[string]any{"cred": pass, "provider": credgate.Claude, "model": "claude-opus-5-5"})
	if code != http.StatusOK || m["ok"] != true || m["account"] != "bedrock1" {
		t.Fatalf("fallback: %d %v", code, m)
	}
	mu.Lock()
	for _, l := range logs {
		if strings.Contains(l, "usage mark") {
			t.Errorf("a mark was not written: %s", l)
		}
	}
	mu.Unlock()

	// the session moves to another account: the binding no longer names the
	// one the pass was resolved to — only the mark does
	if _, err := st.SetSessionBind(credgate.SessionBind{WorkerID: "f/a", Provider: credgate.Codex, Owner: "gh:1", Account: "a-moved", SetBy: "test"}, time.Now()); err != nil {
		t.Fatal(err)
	}
	report := map[string]any{"cred": pass, "provider": credgate.Codex, "owner": "gh:1", "account": acctWord, "in": 7, "out": 3}
	if code, m := post(server.ProxyUsagePath, report); code != http.StatusOK || m["principal"] != "gh:1" {
		t.Fatalf("a report on the resolved account after a move: %d %v; want 200 gh:1", code, m)
	}
	bedrock := map[string]any{"cred": pass, "provider": credgate.Claude, "owner": credgate.PoolPrincipal, "account": "bedrock1",
		"source": credgate.UsageSourceBedrock, "in": 5}
	if code, m := post(server.ProxyUsagePath, bedrock); code != http.StatusOK {
		t.Fatalf("a Bedrock report after the fallback: %d %v; want 200", code, m)
	}
	// revoked mid-request (a short-lived pass ended within seconds): still filed
	if _, _, err := rem.RevokePass(pc.ID, "", "m1", "the session ended", time.Now()); err != nil {
		t.Fatal(err)
	}
	if code, m := post(server.ProxyUsagePath, report); code != http.StatusOK || m["principal"] != "gh:1" {
		t.Fatalf("a report after a mid-request revocation: %d %v; want 200 gh:1", code, m)
	}
	if code, m := post(server.ProxyUsagePath, bedrock); code != http.StatusOK {
		t.Fatalf("a Bedrock report after a mid-request revocation: %d %v; want 200", code, m)
	}
	// a near miss of the escaped account is still not this pass's
	near := map[string]any{"cred": pass, "provider": credgate.Codex, "owner": "gh:1", "account": "a:own :+x", "in": 1}
	if code, m := post(server.ProxyUsagePath, near); code != http.StatusForbidden || m["error"] != server.UsageAccountNotBound {
		t.Fatalf("an account the pass never had: %d %v; want 403 %s", code, m, server.UsageAccountNotBound)
	}
}
