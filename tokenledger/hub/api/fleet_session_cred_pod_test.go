package api

import (
	"fmt"
	"net/http"
	"strings"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/fleetid"
)

// A pass for an agent started outside any session (bare `codex`) on a
// person's own pod: the pod's node token alone, held to the pod and its
// person (fleet_session_cred_pod.go).

// podBareRig is sessHarness plus frank's pod u-bare5961 (his active login
// there, the pod's row standing for him) and the pod's node token.
func podBareRig(t *testing.T) (*harness, string, string) {
	t.Helper()
	h, tok5, _, _, _ := sessHarness(t)
	now := time.Now()
	p, err := h.srv.Store.Principal("gh:1005")
	if err != nil {
		t.Fatal(err)
	}
	const pod = "u-bare5961"
	if err := h.srv.Store.AdoptAccount(p, pod, now); err != nil {
		t.Fatal(err)
	}
	podTok := enrollAs(t, h, "frank-"+pod, pod, p.Login)
	addClusterPod(t, h, pod, "gh:1005", store.PodLive)
	return h, podTok, tok5
}

func addClusterPod(t *testing.T, h *harness, pod, principal, state string) {
	t.Helper()
	ts := time.Now().UTC().Format(time.RFC3339)
	if _, err := h.srv.Store.DB().Exec(`INSERT INTO fleet_cluster_pods (pod, cluster, principal_id, state, created_at, updated_at)
		VALUES (?, 'test-cluster', ?, ?, ?, ?)`, pod, principal, state, ts, ts); err != nil {
		t.Fatal(err)
	}
}

func podBareIssue(t *testing.T, h *harness, tok string, body any) (int, map[string]any) {
	t.Helper()
	return sessDo(t, h, http.MethodPost, "/v1/fleet/session-cred/pod", tok, "", body)
}

// Bare codex on an eligible pod gets a pass — no worker assertion — naming the
// pod's owner (the central proxy meters to the pass's principal), Codex only,
// filed under the pod's own worker; verify answers for it, the issuing node
// renews it (an expired pass is re-minted transparently) and revokes it.
func TestPodBarePassIssued(t *testing.T) {
	h, podTok, _ := podBareRig(t)
	st, out := podBareIssue(t, h, podTok, map[string]any{"providers": []string{"codex"}, "kind": "fcp-h2"})
	if st != 200 {
		t.Fatalf("issue: %d %v", st, out)
	}
	cred, _ := out["cred"].(string)
	wid := podBareWorkerID(HashToken(podTok))
	if _, _, err := fleetid.ParseWorkerID(wid); err != nil {
		t.Fatalf("worker id %q does not parse: %v", wid, err)
	}
	if !strings.HasPrefix(cred, "fcp-h1.") || out["principal_id"] != "gh:1005" || out["machine"] != "u-bare5961" ||
		out["worker_id"] != wid || fmt.Sprint(out["providers"]) != "[codex]" {
		t.Fatalf("issue = %v; want a codex pass for gh:1005 on u-bare5961 under %s", out, wid)
	}
	// usage is the owner's: the verifiers (the central proxy) read principal gh:1005
	v := sessVerify(t, h, map[string]any{"cred": cred, "principal": "gh:1005", "provider": "codex"})
	if v["valid"] != true || v["principal"] != "gh:1005" || v["worker_id"] != wid {
		t.Fatalf("verify = %v; want a valid codex pass for gh:1005", v)
	}
	if v := sessVerify(t, h, map[string]any{"cred": cred, "provider": "claude"}); v["valid"] == true {
		t.Fatalf("a bare pass is good for claude: %v", v)
	}
	// no provider list: Codex
	if st, out := podBareIssue(t, h, podTok, nil); st != 200 || fmt.Sprint(out["providers"]) != "[codex]" {
		t.Fatalf("default issue: %d %v", st, out)
	}
	// the pod's proxy renews it as a session's (mid-run expiry)
	if st, rn := sessDo(t, h, http.MethodPost, "/v1/fleet/session-cred/renew", podTok, "", map[string]any{"cred": cred}); st != 200 || rn["id"] != out["id"] {
		t.Fatalf("renew: %d %v", st, rn)
	}
	// and the run's end revokes it
	id, _ := sessIssueID(t, h, podTok)
	if st, rv := sessDo(t, h, http.MethodDelete, "/v1/fleet/session-cred/"+id, podTok, "", nil); st != 200 || rv["revoked"] != true {
		t.Fatalf("revoke: %d %v", st, rv)
	}
	issued := 0
	for _, a := range sessAudits(t, h) {
		if a.key == podBareWorkerKey && strings.HasPrefix(a.outcome, "issued sc_") && strings.Contains(a.outcome, "outside a session") {
			issued++
			if a.actor != "node:frank@u-bare5961" || a.worker != wid {
				t.Fatalf("audit row %+v; want node:frank@u-bare5961 / %s", a, wid)
			}
		}
	}
	if issued != 3 {
		t.Fatalf("audited issues: %d, want 3", issued)
	}
}

func sessIssueID(t *testing.T, h *harness, tok string) (string, string) {
	t.Helper()
	st, out := podBareIssue(t, h, tok, nil)
	if st != 200 {
		t.Fatalf("issue: %d %v", st, out)
	}
	id, _ := out["id"].(string)
	cred, _ := out["cred"].(string)
	return id, cred
}

// Refused, with one sentence and an audit row, and no pass recorded: a
// machine that is not a person's own pod (a shared Mac), the login of nobody,
// a pod held by another person, a pod gone, Claude, the switch off — and a
// call with no node token at all.
func TestPodBarePassRefused(t *testing.T) {
	h, podTok, macTok := podBareRig(t)
	countPasses := func() int {
		var n int
		if err := h.srv.Store.DB().QueryRow(`SELECT COUNT(*) FROM fleet_session_creds`).Scan(&n); err != nil {
			t.Fatal(err)
		}
		return n
	}
	want := func(name string, st int, out map[string]any, code int, reason string) {
		t.Helper()
		if st != code || out["error"] != reason || out["cred"] != nil || fmt.Sprint(out["message"]) == "" {
			t.Fatalf("%s: %d %v; want %d %s with a sentence", name, st, out, code, reason)
		}
	}
	if st, out := podBareIssue(t, h, "", nil); st != 401 || out["cred"] != nil {
		t.Fatalf("no token: %d %v", st, out)
	}
	// a shared Mac: its login is a person, but the machine is no pod
	st, out := podBareIssue(t, h, macTok, nil)
	want("shared machine", st, out, 403, podBareNotPod)
	// Claude: never by hand here
	st, out = podBareIssue(t, h, podTok, map[string]any{"providers": []string{"claude"}})
	want("claude", st, out, 403, podBareNoAgent)
	// another person's pod: the row names someone else
	if _, err := h.srv.Store.DB().Exec(`UPDATE fleet_cluster_pods SET principal_id = 'gh:9999' WHERE pod = 'u-bare5961'`); err != nil {
		t.Fatal(err)
	}
	st, out = podBareIssue(t, h, podTok, nil)
	want("another person's pod", st, out, 403, podBareNotHeld)
	// the pod on its way down
	if _, err := h.srv.Store.DB().Exec(`UPDATE fleet_cluster_pods SET principal_id = 'gh:1005', state = ? WHERE pod = 'u-bare5961'`, store.PodDestroying); err != nil {
		t.Fatal(err)
	}
	st, out = podBareIssue(t, h, podTok, nil)
	want("pod destroying", st, out, 403, podBareNotHeld)
	// a pod the hub never made
	if _, err := h.srv.Store.DB().Exec(`DELETE FROM fleet_cluster_pods WHERE pod = 'u-bare5961'`); err != nil {
		t.Fatal(err)
	}
	st, out = podBareIssue(t, h, podTok, nil)
	want("no pod row", st, out, 403, podBareNotHeld)
	addClusterPod(t, h, "u-bare5961", "gh:1005", store.PodLive)
	// a login on the pod that is nobody's
	p, err := h.srv.Store.Principal("gh:1005")
	if err != nil {
		t.Fatal(err)
	}
	strayTok := enrollAs(t, h, "stray-u-bare5961", "u-bare5961", "stranger")
	st, out = podBareIssue(t, h, strayTok, nil)
	want("nobody's login", st, out, 403, LeaseNoPrincipal)
	// the operator's switch
	setHubSetting(t, h.srv, PodBarePassKey, "off")
	st, out = podBareIssue(t, h, podTok, nil)
	want("switch off", st, out, 403, podBareOff)
	if n := countPasses(); n != 0 {
		t.Fatalf("%d passes recorded by refusals; want 0", n)
	}
	refused := 0
	for _, a := range sessAudits(t, h) {
		if a.key == podBareWorkerKey && strings.HasPrefix(a.outcome, "refused:") {
			refused++
		}
	}
	if refused != 7 {
		t.Fatalf("audited refusals: %d, want 7", refused)
	}
	// back on: the owner's own login is issued again
	setHubSetting(t, h.srv, PodBarePassKey, "on")
	if st, out := podBareIssue(t, h, podTok, nil); st != 200 || out["principal_id"] != p.ID {
		t.Fatalf("switch back on: %d %v", st, out)
	}
}
