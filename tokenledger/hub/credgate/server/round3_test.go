package server

import (
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"reflect"
	"regexp"
	"strings"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// The ③c review's third round (CRED-GATEWAY.md §7 ④): the core's server and
// the hub's client only.

// TestFallbackVerifiesToken: /v1/gw/select/fallback judges the token the
// proxy sent, with the core's VerifyPass on the core's clock — a pass that
// does not cover Claude, a revoked person, a revoked machine, a service whose
// key is gone, or no token at all is refused, whatever claims the caller
// sends beside it.
func TestFallbackVerifiesToken(t *testing.T) {
	r := newRig(t)
	hub := r.caller(t, "hub", credgate.AllScopes, hubSubjects, nil)
	rem := r.remote(t, hub)
	ctx := context.Background()
	now := r.clk.now()
	if _, err := rem.PushPolicy(ctx, "fleet.fallback.bedrock", []byte("on"), now.UnixMicro()); err != nil {
		t.Fatal(err)
	}
	if err := rem.Put(credgate.PoolPrincipal, credgate.Claude, "bedrock1", credgate.Secret{AWSAccessKeyID: "AKID", AWSSecretAccessKey: "sk"}); err != nil {
		t.Fatal(err)
	}
	mint := func(sub, machine string, providers ...string) (credgate.PassClaims, string) {
		t.Helper()
		pc, tok, err := rem.MintPass(credgate.Claims{Sub: sub, WorkerID: "f/" + sub, Machine: machine},
			credgate.MintRequest{Providers: providers, TTL: time.Hour}, now)
		if err != nil {
			t.Fatal(err)
		}
		return pc, tok
	}
	fallback := func(pc credgate.PassClaims, tok string) credgateFallback {
		t.Helper()
		fb, err := rem.BedrockFallback(credgate.BedrockCaller{On: true, CapUSD: 1e9, Pass: tok}, &pc, "claude-opus-5-5", now)
		if err != nil {
			t.Fatal(err)
		}
		return credgateFallback{fb.OK, fb.Reason}
	}
	good, goodTok := mint("gh:1", "m1", credgate.Claude)
	// no pushed document for the person: refused (⑤b) — the core cannot
	// tell a trial from a member
	if fb := fallback(good, goodTok); fb.ok || fb.reason != FallbackNoPerson {
		t.Fatalf("a person with no pushed document: %+v; want refused %q", fb, FallbackNoPerson)
	}
	for _, p := range []string{"gh:1", "gh:2", "gh:3", "gh:4", "svc:search"} {
		push(t, rem, credgate.PolicyPersonNS+p, map[string]any{}, 1)
	}
	if fb := fallback(good, goodTok); !fb.ok {
		t.Fatalf("a good pass: %+v", fb)
	}
	codexOnly, codexTok := mint("gh:2", "m1", credgate.Codex)
	if fb := fallback(codexOnly, codexTok); fb.ok || !strings.Contains(fb.reason, "does not cover claude") {
		t.Fatalf("a pass without claude: %+v", fb)
	}
	// claims of a good pass beside a token that is not it: the token decides
	if fb := fallback(good, codexTok); fb.ok {
		t.Fatalf("another pass's claims beside a codex token: %+v", fb)
	}
	if fb := fallback(good, ""); fb.ok || !strings.Contains(fb.reason, "no session pass") {
		t.Fatalf("no token: %+v", fb)
	}
	// a person revoked, a machine revoked: the row is fine, the verdict is not
	p3, t3 := mint("gh:3", "box-c", credgate.Claude)
	p4, t4 := mint("gh:4", "box-d", credgate.Claude)
	if err := rem.Revoke("", "gh:3", "drill", now); err != nil {
		t.Fatal(err)
	}
	if err := rem.Revoke("box-d", "", "drill", now); err != nil {
		t.Fatal(err)
	}
	rem.ForgetPass("")
	for name, c := range map[string]struct {
		pc  credgate.PassClaims
		tok string
	}{"a revoked person": {p3, t3}, "a revoked machine": {p4, t4}} {
		if fb := fallback(c.pc, c.tok); fb.ok {
			t.Errorf("%s: %+v", name, fb)
		}
	}
	// a service's own pass: Codex only, so the provider refuses it first —
	// its key going is VerifyPass's (TestSelfPass), the same call
	push(t, rem, credgate.PolicyModeKey, map[string]bool{"strict": false}, 1)
	if err := rem.Put("pool", credgate.Codex, "acct1", credgate.Secret{RefreshToken: "rt-1", AccountID: "a1"}); err != nil {
		t.Fatal(err)
	}
	svc := r.caller(t, "search", []string{credgate.ScopePassSelf}, nil, []string{"*"})
	spc, stok, err := r.remote(t, svc).MintPass(credgate.Claims{Sub: "c:search"}, credgate.MintRequest{Providers: []string{credgate.Codex}}, now)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := r.st.RevokeCredgateCallerKey(svc.pfx, now); err != nil {
		t.Fatal(err)
	}
	rem.ForgetPass("")
	if fb := fallback(spc, stok); fb.ok {
		t.Fatalf("a service's pass after its key went: %+v", fb)
	}
	if v, _ := rem.VerifyPass(stok, "", "", true, now); v.Valid {
		t.Fatalf("the same verify says the service's pass holds: %+v", v)
	}
}

type credgateFallback struct {
	ok     bool
	reason string
}

// TestVaultOffAnswered: a core with no vault answers Locked and the three
// leases with a fixed vault_off — never a panic net/http swallows.
func TestVaultOffAnswered(t *testing.T) {
	r := newRig(t)
	st, err := store.Open(filepath.Join(t.TempDir(), "off.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { st.Close() })
	if err := st.EnsureNodes(); err != nil {
		t.Fatal(err)
	}
	hub := r.caller(t, "hub", credgate.AllScopes, hubSubjects, nil)
	// the same caller on the vault-less core's own store
	c, _ := r.st.CredgateCaller("hub")
	if err := st.PutCredgateCaller(*c, r.clk.now()); err != nil {
		t.Fatal(err)
	}
	key, _, err := credgate.MintCallerKey(st, "hub", nil, r.clk.now())
	if err != nil {
		t.Fatal(err)
	}
	hub.key = key
	off := httptest.NewServer(New(Config{ID: coreID, Store: st, SessionKey: make([]byte, 32), Logf: r.log.logf, Now: r.clk.now}))
	t.Cleanup(off.Close)
	rem, err := credgate.NewRemote(credgate.RemoteConfig{URL: off.URL, Key: hub.key, CallerID: hub.id, SignKey: hub.priv,
		Audience: coreID, Now: r.clk.now, Logf: r.log.logf, Retries: -1})
	if err != nil {
		t.Fatal(err)
	}
	ctx := context.Background()
	core := reflect.TypeOf((*credgate.Core)(nil)).Elem()
	// zero arguments for a Core method, its results' pointers
	zero := func(name string) ([]any, []any) {
		m, _ := core.MethodByName(name)
		var args, outs []any
		for i := 0; i < m.Type.NumIn(); i++ {
			if pt := m.Type.In(i); pt != reflect.TypeOf((*context.Context)(nil)).Elem() && pt != reflect.TypeOf(credgate.Claims{}) {
				args = append(args, reflect.Zero(pt).Interface())
			}
		}
		for i := 0; i < m.Type.NumOut(); i++ {
			if ot := m.Type.Out(i); ot != reflect.TypeOf((*error)(nil)).Elem() {
				outs = append(outs, reflect.New(ot).Interface())
			}
		}
		return args, outs
	}
	for name := range vaultRoutes {
		if _, ok := core.MethodByName(name); !ok {
			t.Fatalf("vaultRoutes names %s, no Core method", name)
		}
		args, outs := zero(name)
		var rf *credgate.Refusal
		err := rem.Call(ctx, name, nil, args, outs)
		if !errors.As(err, &rf) || rf.Status != http.StatusServiceUnavailable || rf.Code != VaultOff || errors.Is(err, credgate.ErrUnavailable) {
			t.Errorf("%s on a vault-less core: %v", name, err)
		}
	}
	// vaultRoutes is whole (⑤b): no route of a vault-less core drops the
	// connection or panics on the nil vault. A route may answer 500 internal
	// (a panic, logged) only where the same zero arguments panic on a core
	// WITH a vault too — the arguments' fault, not the vault's
	withVault := r.remote(t, r.caller(t, "hub2", credgate.AllScopes, hubSubjects, nil))
	cl := &credgate.Claims{Sub: "gh:1"}
	for _, rt := range credgate.Routes() {
		if _, ok := core.MethodByName(rt.Name); !ok {
			continue // a route of the remote's own (push, events, ledger)
		}
		args, outs := zero(rt.Name)
		if rt.Name == credgate.GWRevokeEndpoint {
			args = []any{"ep", "by", "why"} // its wire form: an endpoint, no now
		}
		err := rem.Call(ctx, rt.Name, cl, args, outs)
		if !errors.Is(err, credgate.ErrUnavailable) {
			continue
		}
		args2, outs2 := zero(rt.Name)
		if rt.Name == credgate.GWRevokeEndpoint {
			args2 = []any{"ep", "by", "why"}
		}
		err2 := withVault.Call(ctx, rt.Name, cl, args2, outs2)
		if !strings.Contains(err.Error(), "answered 500") || err2 == nil || err2.Error() != err.Error() {
			t.Errorf("%s on a vault-less core: %v (with a vault: %v)", rt.Name, err, err2)
		}
	}

	if ls := rem.Locked(); ls == nil {
		t.Error("a vault-less core read as unlocked")
	}
}

// TestLockedReasonNarrow (⑤b: the KMS's words never cross): every caller —
// the full range and a narrow one alike — reads the fixed word and a
// reference; the KMS's own text is on the core's log line of that reference.
func TestLockedReasonNarrow(t *testing.T) {
	r := newRig(t)
	full := r.remote(t, r.caller(t, "hub", credgate.AllScopes, hubSubjects, nil))
	narrow := r.remote(t, r.caller(t, "search", []string{credgate.ScopePassSelf}, []string{"svc:search"}, nil))
	narrowLocked := func() *credgate.LockState {
		var ls *credgate.LockState
		// a pass:self caller speaks as itself (the gate wants its subject)
		if err := narrow.Call(context.Background(), "Locked", &credgate.Claims{Sub: "svc:search"}, nil, []any{&ls}); err != nil {
			t.Fatal(err)
		}
		return ls
	}
	if ls := narrowLocked(); ls != nil {
		t.Fatalf("unlocked: %+v", ls)
	}
	const kms = "kms: AccessDenied for key arn:example:secret-detail"
	r.vault.SetLocked(kms, r.clk.now())
	refOf := regexp.MustCompile(`^` + regexp.QuoteMeta(LockedWord) + ` \(ref ([0-9a-f]{8})\)$`)
	fl := full.Locked()
	if fl == nil || !refOf.MatchString(fl.Reason) {
		t.Fatalf("the full range: %+v; want %q and a reference", fl, LockedWord)
	}
	nl := narrowLocked()
	if nl == nil || nl.Reason != fl.Reason {
		t.Fatalf("a narrow caller: %+v; want the full range's %q", nl, fl.Reason)
	}
	ref := refOf.FindStringSubmatch(fl.Reason)[1]
	if !strings.Contains(r.log.String(), "credgate: ref="+ref+" the vault is locked: "+kms) {
		t.Fatalf("the core's log has no line for ref %s with the KMS text:\n%s", ref, r.log.String())
	}
}

// TestThreeOfFourSubjects: each way of holding three of the full range's four
// subject patterns is narrow — refused full_range_only off the short list and
// on the proxy's callbacks — and the four together pass.
func TestThreeOfFourSubjects(t *testing.T) {
	r := newRig(t)
	resolve, _ := credgate.RouteOf("Resolve")
	for i, drop := range credgate.FullRangeSubjects {
		var subs []string
		for _, s := range credgate.FullRangeSubjects {
			if s != drop {
				subs = append(subs, s)
			}
		}
		w := r.caller(t, "three-"+string(rune('a'+i)), credgate.AllScopes, subs, nil)
		if st, m := r.do(t, w, req{path: resolve.Path}); st != http.StatusForbidden || m["code"] != FullRangeOnly {
			t.Errorf("without %s: %d %v", drop, st, m)
		}
		hr, _ := http.NewRequest(http.MethodPost, r.ts.URL+ProxyResolvePath, strings.NewReader(`{}`))
		hr.Header.Set("Authorization", "Bearer "+w.key)
		resp, err := http.DefaultClient.Do(hr)
		if err != nil {
			t.Fatal(err)
		}
		resp.Body.Close()
		if resp.StatusCode != http.StatusUnauthorized {
			t.Errorf("without %s on the proxy callback: %d", drop, resp.StatusCode)
		}
	}
	full := r.caller(t, "four", credgate.AllScopes, credgate.FullRangeSubjects, nil)
	if st, m := r.do(t, full, req{path: resolve.Path}); st == http.StatusForbidden {
		t.Fatalf("the full range: %d %v", st, m)
	}
}

// TestMintWithoutSelf: a narrow caller holding pass:mint but not pass:self
// reaches /v1/gw/passes (its scope opens the route) and is refused there —
// a narrow caller mints only its own pass, and only with pass:self.
func TestMintWithoutSelf(t *testing.T) {
	r := newRig(t)
	w := r.caller(t, "minter", []string{credgate.ScopePassMint}, []string{"p:gh:1"}, nil)
	_, _, err := r.remote(t, w).MintPass(credgate.Claims{Sub: "gh:1"}, credgate.MintRequest{Providers: []string{credgate.Codex}}, r.clk.now())
	var rf *credgate.Refusal
	if !errors.As(err, &rf) || rf.Status != http.StatusForbidden || rf.Code != FullRangeOnly {
		t.Fatalf("pass:mint without pass:self, short of the full range: %v", err)
	}
	if rows, _ := r.st.SessionCreds(false, r.clk.now(), 10); len(rows) != 0 {
		t.Fatalf("a pass was written: %+v", rows)
	}
}
