package api

import (
	"errors"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// TestRemoteHubPassSaid (③c review round 2): with a remote core, a pass whose
// row the hub writes is refused out loud — the task runner's turn fails with
// the reason, a service run's spec answers 503 credgate_remote and is not
// spent — never an empty token handed out as a pass.
func TestRemoteHubPassSaid(t *testing.T) {
	h, ops, tok := svcEnvRig(t)
	ref, tk := svcStarted(t, h, ops, tok, "space:ws:1", "e1")
	remoteCore(t, h)
	pass, id, err := h.srv.runnerPass(store.RunnerTask{ID: 1, Principal: "gh:1005", Agent: "claude"}, time.Now())
	if !errors.Is(err, ErrRemoteHubPass) || pass != "" || id != "" {
		t.Fatalf("runner pass with a remote core: %q %q %v", pass, id, err)
	}
	spec := NodeSvcRunsPath + "/" + ref + "/spec?attempt=1"
	st, out := svcDo(t, h, http.MethodGet, spec, tk.Token, nil)
	if st != http.StatusServiceUnavailable || out["error"] != CredgateRemoteOff {
		t.Fatalf("a service run's spec with a remote core: %d %v", st, out)
	}
	if out["pass"] != nil {
		t.Fatal("a pass went out")
	}
	// not spent: the core gone, the same spec still answers
	h.srv.CredRemote = nil
	h.http.Close()
	h.http = httptest.NewServer(h.srv.Handler())
	if st, out := svcDo(t, h, http.MethodGet, spec, tk.Token, nil); st != http.StatusOK || out["pass"] == "" {
		t.Fatalf("the spec after the core is gone: %d %v", st, out)
	}
}
