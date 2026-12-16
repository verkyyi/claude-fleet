package server

import (
	"strings"
	"testing"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/credproxy"
)

// TestAffinityVerdictIsNotStorage: a continuation whose reference the core
// never recorded is refused with the verdict itself (unknown_reference), not
// as "the credential gateway core's storage failed" — the store's affinity
// verdicts are sentinels, so the scrubbed storage passes them through as is.
func TestAffinityVerdictIsNotStorage(t *testing.T) {
	r, _, proxy, pass := holdRig(t)
	ref := credproxy.CodexReference("id", "fco_never_recorded")
	st, res := r.proxyPost(t, proxy, ProxyResolvePath, map[string]any{"cred": pass, "provider": credgate.Codex,
		"codex": map[string]any{"references": []string{ref}}}, true)
	if st != 200 || res["valid"] != false || res["error"] != credproxy.CodexContinuationUnavailable {
		t.Fatalf("resolve of an unrecorded continuation: %d %v", st, res)
	}
	reason, _ := res["reason"].(string)
	if reason != "unknown_reference" || strings.Contains(reason, credgate.StorageWord) {
		t.Fatalf("reason %q; want unknown_reference, not the storage word", reason)
	}
}
