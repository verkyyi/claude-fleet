package server

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate/corestore"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/credproxy"
)

// The central proxy as a narrow caller of the core (CRED-GATEWAY.md §5.4,
// ⑤a): scope proxy, no subjects, its four callbacks through the same four
// gates as /v1/gw/ — signed by the proxy's own signer (shared/credproxy), so
// the two halves of the format are held to each other here.

// proxyPost posts body to a callback as w, signed by credproxy.CoreSigner
// (sign false: the bearer alone), and answers the status and the JSON.
func (r *rig) proxyPost(t *testing.T, w who, path string, body any, sign bool) (int, map[string]any) {
	t.Helper()
	b, _ := json.Marshal(body)
	hr, _ := http.NewRequest(http.MethodPost, r.ts.URL+path, bytes.NewReader(b))
	hr.Header.Set("Authorization", "Bearer "+w.key)
	if sign {
		s := &credproxy.CoreSigner{Caller: w.id, Audience: coreID, Key: w.priv, Now: r.clk.now}
		tok, err := s.Sign(http.MethodPost, path, b)
		if err != nil {
			t.Fatal(err)
		}
		hr.Header.Set(credgate.ClaimsHeader, tok)
	}
	resp, err := http.DefaultClient.Do(hr)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	var m map[string]any
	_ = json.NewDecoder(resp.Body).Decode(&m)
	return resp.StatusCode, m
}

var proxyPaths = []string{ProxyResolvePath, ProxyRebindPath, ProxyFallbackPath, ProxyUsagePath}

// TestProxySignerInterop: the proxy's HubResolver, given a CoreSigner, is
// answered by the core — the shared module's claims verify with the core's
// VerifyClaims — and the same resolver without one is refused.
func TestProxySignerInterop(t *testing.T) {
	r := newRig(t)
	proxy := r.caller(t, "proxy", []string{credgate.ScopeProxy}, nil, nil)
	signed := &credproxy.HubResolver{URL: r.ts.URL, Token: proxy.key,
		Signer: &credproxy.CoreSigner{Caller: proxy.id, Audience: coreID, Key: proxy.priv, Now: r.clk.now}}
	res, err := signed.Resolve(context.Background(), "fcp-h1.not-a-pass", credgate.Codex)
	if err != nil || res.Valid {
		t.Fatalf("a signed resolve: %+v %v", res, err)
	}
	bare := &credproxy.HubResolver{URL: r.ts.URL, Token: proxy.key}
	if _, err := bare.Resolve(context.Background(), "fcp-h1.not-a-pass", credgate.Codex); err == nil || !strings.Contains(err.Error(), "401") {
		t.Fatalf("an unsigned resolve to a core: %v", err)
	}
}

// TestProxyCallbackGates: each callback refuses a missing key, a key without
// the proxy scope, no claims, claims replayed, claims of another callback or
// body, another audience or issuer — and passes a narrow proxy key signed.
func TestProxyCallbackGates(t *testing.T) {
	r := newRig(t)
	proxy := r.caller(t, "proxy", []string{credgate.ScopeProxy}, nil, nil)
	lease := r.caller(t, "lease-only", []string{credgate.ScopeLease}, credgate.FullRangeSubjects, nil)
	body := []byte(`{"cred":"fcp-h1.x","provider":"codex"}`)
	send := func(path, key, tok string, b []byte) (int, string) {
		hr, _ := http.NewRequest(http.MethodPost, r.ts.URL+path, bytes.NewReader(b))
		if key != "" {
			hr.Header.Set("Authorization", "Bearer "+key)
		}
		if tok != "" {
			hr.Header.Set(credgate.ClaimsHeader, tok)
		}
		resp, err := http.DefaultClient.Do(hr)
		if err != nil {
			t.Fatal(err)
		}
		defer resp.Body.Close()
		var m map[string]any
		_ = json.NewDecoder(resp.Body).Decode(&m)
		code, _ := m["code"].(string)
		return resp.StatusCode, code
	}
	signer := func(w who, aud string) *credproxy.CoreSigner {
		return &credproxy.CoreSigner{Caller: w.id, Audience: aud, Key: w.priv, Now: r.clk.now}
	}
	for _, p := range proxyPaths {
		tok, _ := signer(proxy, coreID).Sign(http.MethodPost, p, body)
		other := ProxyUsagePath
		if p == ProxyUsagePath {
			other = ProxyResolvePath
		}
		lifted, _ := signer(proxy, coreID).Sign(http.MethodPost, other, body)
		aud, _ := signer(proxy, "another-core").Sign(http.MethodPost, p, body)
		ltok, _ := signer(lease, coreID).Sign(http.MethodPost, p, body)
		forged := proxy
		forged.id = "lease-only"
		iss, _ := signer(forged, coreID).Sign(http.MethodPost, p, body)
		for _, c := range []struct {
			name   string
			key    string
			tok    string
			body   []byte
			status int
			code   string
		}{
			{"no key", "", tok, body, 401, credgate.KeyMissing},
			{"a key without the proxy scope", lease.key, ltok, body, 403, "scope"},
			{"no claims", proxy.key, "", body, 401, credgate.ClaimsMissing},
			{"another callback's claims", proxy.key, lifted, body, 401, credgate.ClaimsBody},
			{"another body", proxy.key, tok, []byte(`{"cred":"fcp-h1.y","provider":"codex"}`), 401, credgate.ClaimsBody},
			{"another audience", proxy.key, aud, body, 401, credgate.ClaimsAudience},
			{"another issuer", proxy.key, iss, body, 401, credgate.ClaimsIssuer},
		} {
			if st, code := send(p, c.key, c.tok, c.body); st != c.status || code != c.code {
				t.Errorf("%s · %s: %d %s; want %d %s", p, c.name, st, code, c.status, c.code)
			}
		}
		// past the gates (a gate's refusal carries its code; the handler's
		// own «no» on this made-up pass does not)
		if st, code := send(p, proxy.key, tok, body); (st == 401 || st == 403) && code != "" {
			t.Errorf("%s: a narrow proxy key, signed: %d %s", p, st, code)
		}
		if st, code := send(p, proxy.key, tok, body); st != 401 || code != credgate.ClaimsReplay {
			t.Errorf("%s · replay: %d %s", p, st, code)
		}
	}
	// and nothing on /v1/gw/: the proxy's key reaches no Core method
	for _, p := range r.srv.Patterns() {
		if !strings.HasPrefix(p, "/v1/gw/") {
			continue
		}
		if st, m := r.do(t, proxy, req{path: p}); st != http.StatusForbidden || (m["code"] != "scope" && m["code"] != FullRangeOnly) {
			t.Errorf("%s from the proxy's key: %d %v", p, st, m)
		}
	}
}

// TestProxyKeyAndOnePass (§5.4 «代理的 key 加一张会话通行证能拿到什么»):
// the proxy's key with person A's pass answers for A's session — resolve,
// rebind and fallback answer A's principal and session only, a usage report
// is filed to A (naming B or B's session is refused); with no valid pass it
// reaches nothing at all. The exceptions §5.4 says as they are: the fallback
// hands out the pool's AWS key pair; a rebind naming an account the session
// is not bound to is refused before anything is marked (⑤b).
func TestProxyKeyAndOnePass(t *testing.T) {
	r := newRig(t)
	hub := r.caller(t, "hub", credgate.AllScopes, credgate.FullRangeSubjects, nil)
	proxy := r.caller(t, "proxy", []string{credgate.ScopeProxy}, nil, nil)
	rem := r.remote(t, hub)
	ctx := context.Background()
	now := r.clk.now()
	push(t, rem, credgate.PolicyModeKey, map[string]bool{"strict": false}, 1)
	push(t, rem, "m:m1", credgate.MachinePolicy{Machine: "m1", Endpoints: []string{"ep1"}}, 1)
	if _, err := rem.PushPolicy(ctx, "fleet.fallback.bedrock", []byte("on"), now.UnixMicro()); err != nil {
		t.Fatal(err)
	}
	for _, p := range []struct{ owner, provider, account string }{
		{"gh:1", credgate.Codex, "a-own"}, {"gh:1", credgate.Codex, "a-two"}, {"gh:2", credgate.Codex, "b-own"},
	} {
		if err := rem.Put(p.owner, p.provider, p.account, credgate.Secret{RefreshToken: "rt-" + p.account, AccountID: "id-" + p.account}); err != nil {
			t.Fatal(err)
		}
	}
	if err := rem.Put(credgate.PoolPrincipal, credgate.Claude, "bedrock1", credgate.Secret{AWSAccessKeyID: "AKID", AWSSecretAccessKey: "sk"}); err != nil {
		t.Fatal(err)
	}
	mint := func(sub, worker string) string {
		_, tok, err := rem.MintPass(credgate.Claims{Sub: sub, WorkerID: worker, Machine: "m1", Endpoint: "ep1"},
			credgate.MintRequest{Providers: []string{credgate.Codex, credgate.Claude}, TTL: time.Hour}, now)
		if err != nil {
			t.Fatal(err)
		}
		return tok
	}
	passA := mint("gh:1", "f/a")
	passB := mint("gh:2", "f/b")

	st, res := r.proxyPost(t, proxy, ProxyResolvePath, map[string]any{"cred": passA, "provider": credgate.Codex}, true)
	aAcct, aID := res["account"], res["credential_id"]
	if st != 200 || res["valid"] != true || res["principal"] != "gh:1" || res["worker_id"] != "f/a" ||
		(aAcct != "a-own" && aAcct != "a-two") || aID == nil || aID == "" {
		t.Fatalf("resolve with A's pass: %d %v", st, res)
	}
	_, resB := r.proxyPost(t, proxy, ProxyResolvePath, map[string]any{"cred": passB, "provider": credgate.Codex}, true)
	bID := resB["credential_id"]
	if resB["account"] != "b-own" || bID == nil || bID == "" {
		t.Fatalf("resolve with B's pass: %v", resB)
	}
	// a 429 on A's own bound account, its credential id given: the limit is
	// marked and A's session moves to A's other account (the Mark path)
	other := "a-two"
	if aAcct == "a-two" {
		other = "a-own"
	}
	st, rb := r.proxyPost(t, proxy, ProxyRebindPath, map[string]any{"cred": passA, "provider": credgate.Codex,
		"owner": "gh:1", "account": aAcct, "credential_id": aID}, true)
	if st != 200 || rb["valid"] != true || rb["principal"] != "gh:1" || rb["worker_id"] != "f/a" || rb["account"] != other || rb["rebind_from"] != aAcct {
		t.Fatalf("rebind with A's pass on A's account: %d %v", st, rb)
	}
	// a 429 «on B's account», B's credential id given: refused before
	// anything is marked (⑤b 第 4 条) — A's session does not move, B's
	// account is never handed out and never marked at its limit
	st, rb = r.proxyPost(t, proxy, ProxyRebindPath, map[string]any{"cred": passA, "provider": credgate.Codex,
		"owner": "gh:2", "account": "b-own", "credential_id": bID}, true)
	if st != http.StatusConflict || rb["error"] != RebindNotBound || rb["access_token"] != nil {
		t.Fatalf("rebind with A's pass naming B's account: %d %v; want 409 %s", st, rb, RebindNotBound)
	}
	if r.srv.limits.Limited(credgate.Codex, "gh:2", bID.(string), r.clk.now()) {
		t.Fatal("B's account was marked at its limit by A's pass")
	}
	// the Bedrock fallback: refused while the core has no document for A
	// (⑤b), then granted, and to A's session
	if st, fb := r.proxyPost(t, proxy, ProxyFallbackPath, map[string]any{"cred": passA, "provider": credgate.Claude, "model": "claude-opus-5-5"}, true); st != 200 || fb["ok"] != false || fb["reason"] != FallbackNoPerson {
		t.Fatalf("fallback for a person with no pushed document: %d %v", st, fb)
	}
	push(t, rem, credgate.PolicyPersonNS+"gh:1", map[string]any{}, 1)
	st, fb := r.proxyPost(t, proxy, ProxyFallbackPath, map[string]any{"cred": passA, "provider": credgate.Claude, "model": "claude-opus-5-5"}, true)
	if st != 200 || fb["ok"] != true || fb["principal"] != "gh:1" || fb["worker_id"] != "f/a" || fb["access_key_id"] != "AKID" {
		t.Fatalf("fallback with A's pass: %d %v", st, fb)
	}
	for name, c := range map[string]map[string]any{
		"naming B":           {"cred": passA, "provider": credgate.Codex, "principal": "gh:2", "in": 1, "out": 1},
		"naming B's session": {"cred": passA, "provider": credgate.Codex, "worker_id": "f/b", "in": 1, "out": 1},
	} {
		if st, m := r.proxyPost(t, proxy, ProxyUsagePath, c, true); st != http.StatusForbidden {
			t.Errorf("usage with A's pass %s: %d %v", name, st, m)
		}
	}
	if st, m := r.proxyPost(t, proxy, ProxyUsagePath, map[string]any{"cred": passA, "provider": credgate.Codex, "owner": "gh:1", "account": aAcct, "in": 7, "out": 3}, true); st != 200 || m["principal"] != "gh:1" {
		t.Fatalf("usage with A's pass: %d %v", st, m)
	}
	rows, err := rem.Ledger(ctx, 0, 100)
	if err != nil {
		t.Fatal(err)
	}
	for _, row := range rows {
		if row.Principal != "gh:1" || row.WorkerID != "f/a" {
			t.Fatalf("a usage row the proxy filed is not A's session: %+v", row)
		}
	}
	// no valid pass: nothing
	for _, cred := range []string{"", "fcp-h1.forged", passA + "x"} {
		if st, m := r.proxyPost(t, proxy, ProxyResolvePath, map[string]any{"cred": cred, "provider": credgate.Codex}, true); m["valid"] == true || m["access_token"] != nil {
			t.Errorf("resolve with %q: %d %v", cred, st, m)
		}
		if st, m := r.proxyPost(t, proxy, ProxyRebindPath, map[string]any{"cred": cred, "provider": credgate.Codex, "owner": "gh:2", "account": "b-own"}, true); m["valid"] == true || m["access_token"] != nil {
			t.Errorf("rebind with %q: %d %v", cred, st, m)
		}
		if st, m := r.proxyPost(t, proxy, ProxyFallbackPath, map[string]any{"cred": cred, "provider": credgate.Claude}, true); m["ok"] == true || m["access_key_id"] != nil {
			t.Errorf("fallback with %q: %d %v", cred, st, m)
		}
		if st, _ := r.proxyPost(t, proxy, ProxyUsagePath, map[string]any{"cred": cred, "provider": credgate.Codex, "in": 1}, true); st == 200 {
			t.Errorf("usage with %q: %d", cred, st)
		}
	}
	if rows2, _ := rem.Ledger(ctx, 0, 100); len(rows2) != len(rows) {
		t.Fatalf("a report with no valid pass was filed: %d rows, then %d", len(rows), len(rows2))
	}
}

// TestProxyRebindNotBound (⑤b 第 4 条): the core's rebind callback checks the
// session's binding before the shared Rebind marks anything — a session
// bound elsewhere, or not bound at all, is refused 409 rebind_not_bound and
// no account is marked; the bound account is marked and moved as before.
func TestProxyRebindNotBound(t *testing.T) {
	r := newRig(t)
	hub := r.caller(t, "hub", credgate.AllScopes, credgate.FullRangeSubjects, nil)
	proxy := r.caller(t, "proxy", []string{credgate.ScopeProxy}, nil, nil)
	rem := r.remote(t, hub)
	now := r.clk.now()
	push(t, rem, credgate.PolicyModeKey, map[string]bool{"strict": false}, 1)
	push(t, rem, "m:m1", credgate.MachinePolicy{Machine: "m1", Endpoints: []string{"ep1"}}, 1)
	for _, a := range []string{"a-one", "a-two"} {
		if err := rem.Put("gh:1", credgate.Codex, a, credgate.Secret{RefreshToken: "rt-" + a, AccountID: "id-" + a}); err != nil {
			t.Fatal(err)
		}
	}
	_, pass, err := rem.MintPass(credgate.Claims{Sub: "gh:1", WorkerID: "f/a", Machine: "m1", Endpoint: "ep1"},
		credgate.MintRequest{Providers: []string{credgate.Codex}, TTL: time.Hour}, now)
	if err != nil {
		t.Fatal(err)
	}
	idOf := func(acct string) string {
		row, err := r.st.Credential("gh:1", credgate.Codex, acct)
		if err != nil || row == nil {
			t.Fatal(acct, err)
		}
		return r.srv.Core(nil).CredentialID(*row)
	}
	rebind := func(acct string) (int, map[string]any) {
		return r.proxyPost(t, proxy, ProxyRebindPath, map[string]any{"cred": pass, "provider": credgate.Codex,
			"owner": "gh:1", "account": acct, "credential_id": idOf(acct)}, true)
	}
	// no binding yet: refused, nothing marked
	if st, m := rebind("a-one"); st != http.StatusConflict || m["error"] != RebindNotBound {
		t.Fatalf("a session with no binding: %d %v; want 409 %s", st, m, RebindNotBound)
	}
	if r.srv.limits.Limited(credgate.Codex, "gh:1", idOf("a-one"), now) {
		t.Fatal("an unbound account was marked")
	}
	_, res := r.proxyPost(t, proxy, ProxyResolvePath, map[string]any{"cred": pass, "provider": credgate.Codex}, true)
	bound, _ := res["account"].(string)
	other := "a-two"
	if bound == "a-two" {
		other = "a-one"
	}
	// the account it is not bound to: refused, nothing marked
	if st, m := rebind(other); st != http.StatusConflict || m["error"] != RebindNotBound {
		t.Fatalf("the other account: %d %v; want 409 %s", st, m, RebindNotBound)
	}
	if r.srv.limits.Limited(credgate.Codex, "gh:1", idOf(other), now) {
		t.Fatal("the account the session is not bound to was marked")
	}
	// the bound one: marked and moved
	st, m := rebind(bound)
	if st != http.StatusOK || m["account"] != other || m["rebind_from"] != bound {
		t.Fatalf("the bound account: %d %v", st, m)
	}
	if !r.srv.limits.Limited(credgate.Codex, "gh:1", idOf(bound), now) {
		t.Fatal("the bound account was not marked")
	}
}

// flakyDeps fails the next n pass-row reads (a transient database error).
type flakyDeps struct {
	storeDeps
	n *atomic.Int32
}

func (f flakyDeps) SessionCredByID(id string) (corestore.SessionCred, error) {
	if f.n.Add(-1) >= 0 {
		return corestore.SessionCred{}, errors.New("db: a transient error")
	}
	return f.storeDeps.SessionCredByID(id)
}

// TestProxyRebindVerifyFirst (⑤b review): a pass the rebind cannot verify
// is answered there — 200 valid:false with the reason, as Rebind answers it
// — and never handed on: a transient error on that first read cannot let a
// second verify mark an account the session is not bound to.
func TestProxyRebindVerifyFirst(t *testing.T) {
	r := newRig(t)
	hub := r.caller(t, "hub", credgate.AllScopes, credgate.FullRangeSubjects, nil)
	proxy := r.caller(t, "proxy", []string{credgate.ScopeProxy}, nil, nil)
	rem := r.remote(t, hub)
	now := r.clk.now()
	push(t, rem, credgate.PolicyModeKey, map[string]bool{"strict": false}, 1)
	push(t, rem, "m:m1", credgate.MachinePolicy{Machine: "m1", Endpoints: []string{"ep1"}}, 1)
	for _, a := range []string{"a-one", "a-two"} {
		if err := rem.Put("gh:1", credgate.Codex, a, credgate.Secret{RefreshToken: "rt-" + a, AccountID: "id-" + a}); err != nil {
			t.Fatal(err)
		}
	}
	_, pass, err := rem.MintPass(credgate.Claims{Sub: "gh:1", WorkerID: "f/a", Machine: "m1", Endpoint: "ep1"},
		credgate.MintRequest{Providers: []string{credgate.Codex}, TTL: time.Hour}, now)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := r.st.SetSessionBind(credgate.SessionBind{WorkerID: "f/a", Provider: credgate.Codex, Owner: "gh:1", Account: "a-one", SetBy: "test"}, now); err != nil {
		t.Fatal(err)
	}
	row, err := r.st.Credential("gh:1", credgate.Codex, "a-two")
	if err != nil || row == nil {
		t.Fatal(err)
	}
	two := r.srv.Core(nil).CredentialID(*row)
	fails := &atomic.Int32{}
	fails.Store(1)
	r.srv.deps = flakyDeps{storeDeps: r.srv.deps, n: fails}
	st, m := r.proxyPost(t, proxy, ProxyRebindPath, map[string]any{"cred": pass, "provider": credgate.Codex,
		"owner": "gh:1", "account": "a-two", "credential_id": two}, true)
	if st != http.StatusOK || m["valid"] != false {
		t.Fatalf("a pass the first read could not verify: %d %v; want 200 valid:false", st, m)
	}
	if r.srv.limits.Limited(credgate.Codex, "gh:1", two, now) {
		t.Fatal("an account the session is not bound to was marked after a transient error")
	}
	// the read works again: the unbound account is refused 409, still unmarked
	if st, m := r.proxyPost(t, proxy, ProxyRebindPath, map[string]any{"cred": pass, "provider": credgate.Codex,
		"owner": "gh:1", "account": "a-two", "credential_id": two}, true); st != http.StatusConflict || m["error"] != RebindNotBound {
		t.Fatalf("the unbound account: %d %v; want 409 %s", st, m, RebindNotBound)
	}
	if r.srv.limits.Limited(credgate.Codex, "gh:1", two, now) {
		t.Fatal("an unbound account was marked")
	}
}
