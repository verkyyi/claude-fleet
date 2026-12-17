package server

import (
	"context"
	"fmt"
	"testing"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/credproxy"
)

// TestProxyResolveFullCodexRoute (XK5S, 2026-12-17): a long Codex session
// carries up to credproxy.MaxCodexReferences continuation references in every
// resolve. The central proxy, signing as itself, records and resolves a full
// set at the core directly — once the 64 KiB callback bound answered it 413
// code body on every request, and the session was dead. The other callbacks
// keep their 64 KiB bound.
func TestProxyResolveFullCodexRoute(t *testing.T) {
	r, _, proxy, pass := holdRig(t)
	hr := &credproxy.HubResolver{URL: r.ts.URL, Token: proxy.key,
		Signer: &credproxy.CoreSigner{Caller: proxy.id, Audience: coreID, Key: proxy.priv, Now: r.clk.now}}
	ctx := context.Background()
	first, err := hr.ResolveCodex(ctx, pass, credproxy.CodexRoute{Independent: true})
	if err != nil || !first.Valid {
		t.Fatalf("an independent resolve: %+v %v", first, err)
	}
	refs := make([]string, credproxy.MaxCodexReferences)
	for i := range refs {
		refs[i] = credproxy.CodexReference("id", fmt.Sprintf("resp_%06d", i))
	}
	if err := hr.RecordCodexAffinity(ctx, pass, first, refs); err != nil {
		t.Fatalf("recording %d references: %v", len(refs), err)
	}
	got, err := hr.ResolveCodex(ctx, pass, credproxy.CodexRoute{References: refs})
	if err != nil || !got.Valid || got.Account != first.Account {
		t.Fatalf("resolving %d references: %+v %v", len(refs), got, err)
	}
	// rebind / fallback / usage keep the 64 KiB bound
	big := map[string]any{"cred": pass, "provider": credgate.Codex, "pad": string(make([]byte, ProxyBodyMax))}
	if st, res := r.proxyPost(t, proxy, ProxyUsagePath, big, true); st != 413 || res["code"] != "body" {
		t.Fatalf("an oversized usage callback: %d %v", st, res)
	}
	// and resolve still has a bound
	huge := map[string]any{"cred": pass, "provider": credgate.Codex, "pad": string(make([]byte, credproxy.ResolveBodyMax))}
	if st, res := r.proxyPost(t, proxy, ProxyResolvePath, huge, true); st != 413 || res["code"] != "body" {
		t.Fatalf("an oversized resolve: %d %v", st, res)
	}
}
