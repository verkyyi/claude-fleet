package api

import (
	"context"
	"net/http"
	"testing"
	"time"
)

// TestRemoteRenewInspect (BREAK-IT credgate-remote-renew, the P1 acceptance
// run): with a remote core the issuing node renews its session's pass and
// inspects it exactly as embedded — the hub names the person it judged the
// login to be (the claims' sub), the core holds it to the pass's row. A login
// that is no longer that person, and another node, are still refused.
func TestRemoteRenewInspect(t *testing.T) {
	h, node, foreign, fleet, _ := sessHarness(t)
	remoteCore(t, h)
	if err := h.srv.PushCredDocs(context.Background()); err != nil {
		t.Fatal(err)
	}
	issued := sessIssue(t, h, node, fleet, map[string]any{"providers": []string{"claude", "codex"}})
	cred := issued["cred"].(string)
	wid := assertClaims(fleet, time.Now()).WorkerID
	inspect := map[string]any{"original": cred, "effective": cred, "worker_id": wid, "provider": "codex"}

	st, out := sessDo(t, h, http.MethodPost, "/v1/fleet/session-cred/renew", node, "", map[string]any{"cred": cred})
	if st != http.StatusOK || out["cred"] == nil || out["principal_id"] != "gh:1005" {
		t.Fatalf("remote renew by the issuing node: %d %v", st, out)
	}
	if st, out := sessDo(t, h, http.MethodPost, "/v1/fleet/session-cred/inspect", node, "", inspect); st != http.StatusOK || out["worker_id"] != wid {
		t.Fatalf("remote inspect by the issuing node: %d %v", st, out)
	}
	if st, _ := sessDo(t, h, http.MethodPost, "/v1/fleet/session-cred/renew", foreign, "", map[string]any{"cred": cred}); st == http.StatusOK {
		t.Fatal("another node renewed the pass")
	}
	if st, _ := sessDo(t, h, http.MethodPost, "/v1/fleet/session-cred/inspect", foreign, "", inspect); st == http.StatusOK {
		t.Fatal("another node inspected the pass")
	}

	// the login is no longer that person: refused, as embedded
	if err := h.srv.Store.RequestAccountRemoval("gh:1005", "mac-d", time.Now()); err != nil {
		t.Fatal(err)
	}
	if _, err := h.srv.Store.CloseAccountMachineGone("gh:1005", "mac-d", func(string) string { return "test" }, time.Now()); err != nil {
		t.Fatal(err)
	}
	if st, out := sessDo(t, h, http.MethodPost, "/v1/fleet/session-cred/renew", node, "", map[string]any{"cred": cred}); st != http.StatusForbidden || out["error"] != "no_principal" {
		t.Fatalf("remote renew for a login that is nobody now: %d %v", st, out)
	}
	if st, _ := sessDo(t, h, http.MethodPost, "/v1/fleet/session-cred/inspect", node, "", inspect); st == http.StatusOK {
		t.Fatal("remote inspect for a login that is nobody now")
	}
}

// TestRemoteInspectCoreDown (#5881 review): /inspect with the core gone says
// so — 503 credgate_unavailable — never 403 «unverified».
func TestRemoteInspectCoreDown(t *testing.T) {
	h, node, _, fleet, _ := sessHarness(t)
	_, srv := remoteCore(t, h)
	issued := sessIssue(t, h, node, fleet, map[string]any{"providers": []string{"codex"}})
	cred := issued["cred"].(string)
	wid := assertClaims(fleet, time.Now()).WorkerID
	srv.Close()
	st, out := sessDo(t, h, http.MethodPost, "/v1/fleet/session-cred/inspect", node, "",
		map[string]any{"original": cred, "effective": cred, "worker_id": wid, "provider": "codex"})
	if st != http.StatusServiceUnavailable || out["error"] != "credgate_unavailable" {
		t.Fatalf("remote inspect with the core gone: %d %v", st, out)
	}
}
