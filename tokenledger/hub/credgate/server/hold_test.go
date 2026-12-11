package server

import (
	"context"
	"errors"
	"net/http"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/credproxy"
)

// The hold at the core after #5896's second review (CRED-GATEWAY.md §5.8
// 「#5896 第二轮核对留下的」): the central proxy's own callbacks — resolve,
// rebind, the Bedrock fallback — and the hub's calls of the same answer a held
// pass credgate_stale (L3); a pass that runs out during a hold is held, not a
// hard 403, and renews once the hold goes (L2); a lift never undoes a newer
// assertion (L4); an empty body is the core's 400 args (L5).

// holdRig is a core with a hub, the central proxy, a pass for gh:1 on m1 and
// the Bedrock fallback on.
func holdRig(t *testing.T) (r *rig, rem *credgate.Remote, proxy who, pass string) {
	t.Helper()
	r = newRig(t)
	hub := r.caller(t, "hub", credgate.AllScopes, credgate.FullRangeSubjects, nil)
	proxy = r.caller(t, "proxy", []string{credgate.ScopeProxy}, nil, nil)
	rem = r.remote(t, hub)
	now := r.clk.now()
	push(t, rem, credgate.PolicyModeKey, map[string]bool{"strict": false}, 1)
	push(t, rem, "m:m1", credgate.MachinePolicy{Machine: "m1", Endpoints: []string{"ep1"}}, 1)
	push(t, rem, credgate.PolicyPersonNS+"gh:1", map[string]any{}, 1)
	if _, err := rem.PushPolicy(context.Background(), "fleet.fallback.bedrock", []byte("on"), now.UnixMicro()); err != nil {
		t.Fatal(err)
	}
	if err := rem.Put("gh:1", credgate.Codex, "a-own", credgate.Secret{RefreshToken: "rt-a", AccountID: "id-a"}); err != nil {
		t.Fatal(err)
	}
	if err := rem.Put(credgate.PoolPrincipal, credgate.Claude, "bedrock1", credgate.Secret{AWSAccessKeyID: "AKID", AWSSecretAccessKey: "sk"}); err != nil {
		t.Fatal(err)
	}
	_, pass, err := rem.MintPass(credgate.Claims{Sub: "gh:1", WorkerID: "f/a", Machine: "m1", Endpoint: "ep1"},
		credgate.MintRequest{Providers: []string{credgate.Codex, credgate.Claude}, TTL: time.Hour}, now)
	if err != nil {
		t.Fatal(err)
	}
	return r, rem, proxy, pass
}

func hold(t *testing.T, rem *credgate.Remote, hk string, scope credgate.PassScope, ttl time.Duration) bool {
	t.Helper()
	held, err := rem.HoldStale(context.Background(), hk, scope, ttl)
	if err != nil {
		t.Fatal(err)
	}
	return held
}

// TestHoldProxyCallbacks (L3, and the central proxy at the core directly):
// with a hold set, the proxy's resolve answers credgate_stale, its rebind
// marks nothing and answers the same, its fallback is refused with it; the
// hub's Resolve / Rebind / BedrockFallback calls too. Lifted, all three work.
func TestHoldProxyCallbacks(t *testing.T) {
	r, rem, proxy, pass := holdRig(t)
	ctx := context.Background()
	_, res := r.proxyPost(t, proxy, ProxyResolvePath, map[string]any{"cred": pass, "provider": credgate.Codex}, true)
	if res["valid"] != true {
		t.Fatalf("resolve before the hold: %v", res)
	}
	acct, cid := res["account"], res["credential_id"]
	hold(t, rem, "budget p:gh:1", credgate.PassScope{Principals: []string{"gh:1"}}, time.Hour)

	st, res := r.proxyPost(t, proxy, ProxyResolvePath, map[string]any{"cred": pass, "provider": credgate.Codex}, true)
	if st != 200 || res["valid"] != false || res["error"] != credgate.CredgateStale || res["retryable"] != true {
		t.Fatalf("proxy resolve of a held pass: %d %v; want error %s", st, res, credgate.CredgateStale)
	}
	st, rb := r.proxyPost(t, proxy, ProxyRebindPath, map[string]any{"cred": pass, "provider": credgate.Codex,
		"owner": "gh:1", "account": acct, "credential_id": cid}, true)
	if st != 200 || rb["valid"] != false || rb["error"] != credgate.CredgateStale || rb["access_token"] != nil {
		t.Fatalf("proxy rebind of a held pass: %d %v; want error %s", st, rb, credgate.CredgateStale)
	}
	if r.srv.limits.Limited(credgate.Codex, "gh:1", cid.(string), r.clk.now()) {
		t.Fatal("a held pass's rebind marked its account at its limit")
	}
	st, fb := r.proxyPost(t, proxy, ProxyFallbackPath, map[string]any{"cred": pass, "provider": credgate.Claude, "model": "claude-opus-5-5"}, true)
	if st != 200 || fb["ok"] != false || fb["access_key_id"] != nil || fb["reason"] == nil {
		t.Fatalf("proxy fallback of a held pass: %d %v; want refused", st, fb)
	}

	now := r.clk.now()
	if out, err := rem.Resolve(ctx, credproxy.ResolveRequest{Cred: pass, Provider: credgate.Codex}, now); err != nil || out.Valid || out.Error != credgate.CredgateStale {
		t.Fatalf("hub Resolve of a held pass: %+v %v", out, err)
	}
	if out, err := rem.Rebind(ctx, credgate.RebindRequest{Cred: pass, Provider: credgate.Codex, Owner: "gh:1", Account: acct.(string), CredentialID: cid.(string)}, now); err != nil || out.Valid || out.Error != credgate.CredgateStale {
		t.Fatalf("hub Rebind of a held pass: %+v %v", out, err)
	}
	if out, err := rem.BedrockFallback(credgate.BedrockCaller{Pass: pass}, nil, "claude-opus-5-5", now); err != nil || out.OK {
		t.Fatalf("hub BedrockFallback of a held pass: %+v %v", out, err)
	}

	hold(t, rem, "budget p:gh:1", credgate.PassScope{}, 0)
	if _, res := r.proxyPost(t, proxy, ProxyResolvePath, map[string]any{"cred": pass, "provider": credgate.Codex}, true); res["valid"] != true {
		t.Fatalf("resolve once lifted: %v", res)
	}
	if _, fb := r.proxyPost(t, proxy, ProxyFallbackPath, map[string]any{"cred": pass, "provider": credgate.Claude, "model": "claude-opus-5-5"}, true); fb["ok"] != true {
		t.Fatalf("fallback once lifted: %v", fb)
	}
}

// TestHoldPassExpiresDuringHold (L2): a pass that runs out while held is
// answered credgate_stale (resolve) and 503 credgate_stale (renew) — never the
// non-retryable 403 of an expired pass — and once the hold goes it renews and
// the new pass resolves. Past the renew grace it is the pass's own answer.
func TestHoldPassExpiresDuringHold(t *testing.T) {
	r, rem, proxy, pass := holdRig(t)
	hold(t, rem, "policy "+credgate.PolicyModeKey, credgate.PassScope{All: true}, credgate.StaleHoldMax)
	r.clk.add(time.Hour + time.Minute) // the pass ran out during the hold
	st, res := r.proxyPost(t, proxy, ProxyResolvePath, map[string]any{"cred": pass, "provider": credgate.Codex}, true)
	if st != 200 || res["error"] != credgate.CredgateStale {
		t.Fatalf("resolve of a pass that ran out while held: %d %v; want %s", st, res, credgate.CredgateStale)
	}
	var ref *credgate.Refusal
	if _, err := rem.RenewPass(credgate.Claims{Sub: "gh:1", Endpoint: "ep1"}, pass, r.clk.now()); !errors.As(err, &ref) ||
		ref.Status != http.StatusServiceUnavailable || ref.Code != credgate.CredgateStale {
		t.Fatalf("renew of a pass that ran out while held: %v; want 503 %s", err, credgate.CredgateStale)
	}
	hold(t, rem, "policy "+credgate.PolicyModeKey, credgate.PassScope{}, 0)
	rn, err := rem.RenewPass(credgate.Claims{Sub: "gh:1", Endpoint: "ep1"}, pass, r.clk.now())
	if err != nil || rn.Token == "" {
		t.Fatalf("renew once the hold went: %v", err)
	}
	if _, res := r.proxyPost(t, proxy, ProxyResolvePath, map[string]any{"cred": rn.Token, "provider": credgate.Codex}, true); res["valid"] != true {
		t.Fatalf("the renewed pass: %v", res)
	}
	// past the renew grace a hold does not keep a pass: its own answer
	hold(t, rem, "policy "+credgate.PolicyModeKey, credgate.PassScope{All: true}, credgate.StaleHoldMax)
	r.clk.add(credgate.PassRenewGrace + 2*time.Hour)
	hold(t, rem, "policy "+credgate.PolicyModeKey, credgate.PassScope{All: true}, credgate.StaleHoldMax)
	if _, res := r.proxyPost(t, proxy, ProxyResolvePath, map[string]any{"cred": pass, "provider": credgate.Codex}, true); res["error"] == credgate.CredgateStale || res["valid"] == true {
		t.Fatalf("a pass past its renew grace under a hold: %v; want its own refusal", res)
	}
}

// TestHoldLiftNeverUndoesNewer (L4): a lift that saw the core take the
// document before the hold's latest assertion leaves it (and says so); one
// that saw it after lifts it.
func TestHoldLiftNeverUndoesNewer(t *testing.T) {
	r, rem, proxy, pass := holdRig(t)
	const hk = "budget p:gh:1"
	hold(t, rem, hk, credgate.PassScope{Principals: []string{"gh:1"}}, time.Hour)
	r.clk.add(10 * time.Second)
	if !hold(t, rem, hk, credgate.PassScope{}, -20*time.Second) { // saw it 20 s ago: before the assertion
		t.Fatal("a lift older than the assertion lifted it")
	}
	if _, res := r.proxyPost(t, proxy, ProxyResolvePath, map[string]any{"cred": pass, "provider": credgate.Codex}, true); res["error"] != credgate.CredgateStale {
		t.Fatalf("the hold after a stale lift: %v", res)
	}
	if hold(t, rem, hk, credgate.PassScope{}, -5*time.Second) { // saw it after the assertion
		t.Fatal("a lift newer than the assertion left it")
	}
	if _, res := r.proxyPost(t, proxy, ProxyResolvePath, map[string]any{"cred": pass, "provider": credgate.Codex}, true); res["valid"] != true {
		t.Fatalf("resolve once lifted: %v", res)
	}
}

// TestPutEmptyBodyIsArgs (L5): a document with an empty body is the core's
// 400 args — a verdict on that document — never an error that reads as a core
// that is not well.
func TestPutEmptyBodyIsArgs(t *testing.T) {
	_, rem, _, _ := holdRig(t)
	_, err := rem.PushPolicy(context.Background(), "fleet.x", []byte(""), time.Now().UnixMicro())
	var u *credgate.Unavailable
	if !errors.As(err, &u) || u.Status != http.StatusBadRequest || u.Code != "args" {
		t.Fatalf("an empty body: %v; want 400 args", err)
	}
}
