package api

import (
	"fmt"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/shared/credproxy"
)

// TestCredProxyResolveFullCodexRoute (XK5S, 2026-12-17): the hub's embedded
// resolve route takes a full Codex route — credproxy.MaxCodexReferences
// references, recorded and resolved through the proxy's own HubResolver —
// once its 64 KiB read truncated the body into a JSON error.
func TestCredProxyResolveFullCodexRoute(t *testing.T) {
	r := newCPRig(t)
	codexSelectionQuota(t, r, "poolcx", time.Now(), 10, 10, 4*time.Hour, 6*24*time.Hour)
	pass, _ := r.issue(t, fidA)
	hr := &credproxy.HubResolver{URL: r.h.http.URL, Token: cpToken}
	first, err := hr.ResolveCodex(t.Context(), pass, credproxy.CodexRoute{Independent: true})
	if err != nil || !first.Valid {
		t.Fatalf("an independent resolve: %+v %v", first, err)
	}
	refs := make([]string, credproxy.MaxCodexReferences)
	for i := range refs {
		refs[i] = credproxy.CodexReference("id", fmt.Sprintf("resp_%06d", i))
	}
	if err := hr.RecordCodexAffinity(t.Context(), pass, first, refs); err != nil {
		t.Fatalf("recording %d references: %v", len(refs), err)
	}
	got, err := hr.ResolveCodex(t.Context(), pass, credproxy.CodexRoute{References: refs})
	if err != nil || !got.Valid || got.Account != first.Account {
		t.Fatalf("resolving %d references: %+v %v", len(refs), got, err)
	}
}
