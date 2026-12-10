package api

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"net/http"
	"sync"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credvault"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// The review of #5894 (round 2; docs/dev/CRED-GATEWAY.md §5.8): the M1 clock
// is the database's — a restart keeps it, replicas share it; the ack path
// translates nothing before the handler and runs one pass at a time; a gated
// write is translated only once past its route's authentication; svcDispatch
// stops a tick only when the core gives no answer; a live pass is held at
// the core once its document has been refused past the window.

// TestCredRefusedClockSurvivesRestart (M-a): a refusal, then a new Server on
// the same database — the window runs from the first refusal, not from the
// restart: fail-closed fires at the original deadline.
func TestCredRefusedClockSurvivesRestart(t *testing.T) {
	h, _, _, _, _ := sessHarness(t)
	front := &coreFront{}
	remoteCoreFront(t, h, front)
	const window = 900 * time.Millisecond
	h.srv.CredRefusedWindow = window
	front.refuse.Store(credgate.PolicyModeKey)
	ctx := context.Background()
	t0 := time.Now()
	if err := h.srv.credDocsEnsure(ctx, "gh:1005", "mac-d"); err != nil {
		t.Fatalf("within the window: %v", err)
	}
	time.Sleep(500 * time.Millisecond)
	// the hub restarts: a new process, the same database
	b := &Server{Store: h.srv.Store, CredRemote: h.srv.CredRemote, CredRefusedWindow: window}
	if err := b.CredRemoteInit(); err != nil {
		t.Fatal(err)
	}
	if err := b.credDocsEnsure(ctx, "gh:1005", "mac-d"); err != nil {
		t.Fatalf("after the restart, still within the first refusal's window: %v", err)
	}
	time.Sleep(time.Until(t0.Add(window + 150*time.Millisecond)))
	var stale *credStaleRefused
	if err := b.credDocsEnsure(ctx, "gh:1005", "mac-d"); !errors.As(err, &stale) {
		t.Fatalf("at the first refusal's deadline (%s after the restart, less than a window): %v", time.Since(t0)-500*time.Millisecond, err)
	}
	// the core takes it: the record goes, for the next restart too
	front.refuse.Store("")
	if _, err := b.pushPass(ctx); err != nil {
		t.Fatal(err)
	}
	if all, _ := h.srv.Store.CredRefusedAll(); len(all) != 0 {
		t.Fatalf("taken, still recorded: %v", all)
	}
	c := &Server{Store: h.srv.Store, CredRemote: h.srv.CredRemote, CredRefusedWindow: window}
	if err := c.credDocsEnsure(ctx, "gh:1005", "mac-d"); err != nil {
		t.Fatalf("a restart after the core took it: %v", err)
	}
}

// TestCredRefusedClockSharedByReplicas (M-a): two replicas on one database.
// The second meets the refusal later than the first; its window still runs
// from the first's (the earliest time wins). The core taking the document on
// one replica clears it for the other.
func TestCredRefusedClockSharedByReplicas(t *testing.T) {
	h, _, _, _, _ := sessHarness(t)
	front := &coreFront{}
	remoteCoreFront(t, h, front)
	const window = 900 * time.Millisecond
	h.srv.CredRefusedWindow = window
	other := secondReplica(t, h)
	other.CredRefusedWindow = window
	front.refuse.Store(credgate.PolicyModeKey)
	ctx := context.Background()
	t0 := time.Now()
	if err := h.srv.credDocsEnsure(ctx, "gh:1005", "mac-d"); err != nil {
		t.Fatalf("within the window: %v", err)
	}
	time.Sleep(500 * time.Millisecond)
	if err := other.credDocsEnsure(ctx, "gh:2000", "mac-d"); err != nil {
		t.Fatalf("the other replica, within the first refusal's window: %v", err)
	}
	time.Sleep(time.Until(t0.Add(window + 150*time.Millisecond)))
	var stale *credStaleRefused
	if err := other.credDocsEnsure(ctx, "gh:2000", "mac-d"); !errors.As(err, &stale) {
		t.Fatalf("the other replica at the first refusal's deadline: %v", err)
	}
	if err := h.srv.credDocsEnsure(ctx, "gh:1005", "mac-d"); !errors.As(err, &stale) {
		t.Fatalf("the first replica past its window: %v", err)
	}
	// the other replica's pass sees the core take it: the first answers too
	front.refuse.Store("")
	if _, err := other.pushPass(ctx); err != nil {
		t.Fatal(err)
	}
	moveVersion(t, h.srv.Store, 1)
	if err := h.srv.credDocsEnsure(ctx, "gh:1005", "mac-d"); err != nil {
		t.Fatalf("the core took it on the other replica: %v", err)
	}
}

// TestCredLivePassHeldPastWindow (M1's live passes, H1 of #5896's review):
// a pass minted before the window ran out resolves through the proxy until
// the window passes; then the pusher holds it at the core — resolve answers
// credgate_stale, renew a retryable 503, and nothing is revoked. Once the
// core takes the document the SAME pass resolves again, no new mint. A hold
// the hub stops asserting expires by itself.
func TestCredLivePassHeldPastWindow(t *testing.T) {
	h, _, _ := svcEnvRig(t)
	core := remoteCoreVault(t, h, func(v *credvault.Vault) {
		exp := time.Now().Add(365 * 24 * time.Hour)
		if err := v.Put("gh:1005", credvault.Claude, "own", credvault.Secret{SetupToken: "sk-ant-oat01-core-own", ExpiresAt: &exp}); err != nil {
			t.Fatal(err)
		}
	})
	h.srv.CredProxyToken = cpToken
	h.srv.CredRefusedWindow = 500 * time.Millisecond
	h.srv.credHolds.floor = time.Millisecond // the hold's TTL: 2 × the window
	logs := captureLogLines(t)
	if err := h.srv.Store.SetFleetSetting(longPoolPause, "on", time.Now()); err != nil {
		t.Fatal(err)
	}
	deadline := time.Now().Add(10 * time.Minute)
	pass, _, err := h.srv.runnerPass(store.RunnerTask{ID: 1, Principal: "gh:1005", Agent: "claude", DeadlineAt: &deadline}, time.Now())
	if err != nil {
		t.Fatalf("a mint within the window: %v", err)
	}
	resolve := func() map[string]any {
		t.Helper()
		var ro map[string]any
		if code := cpPost(t, h, map[string]any{"cred": pass, "provider": "claude"}, &ro); code != http.StatusOK {
			t.Fatalf("resolve: %d %v", code, ro)
		}
		return ro
	}
	h.srv.credHoldPass(context.Background(), time.Now()) // within the window: nothing held
	if ro := resolve(); ro["valid"] != true {
		t.Fatalf("the live pass within the window: %v", ro)
	}
	time.Sleep(600 * time.Millisecond)
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() { defer close(done); h.srv.RunCredPush(ctx) }()
	stop := func() { cancel(); <-done }
	defer func() {
		if ctx.Err() == nil {
			stop()
		}
	}()
	for end := time.Now().Add(5 * time.Second); ; time.Sleep(50 * time.Millisecond) {
		ro := resolve()
		if ro["valid"] != true {
			if ro["error"] != credgate.CredgateStale {
				t.Fatalf("held pass: %v; want error %s", ro, credgate.CredgateStale)
			}
			break
		}
		if time.Now().After(end) {
			t.Fatalf("the live pass still resolves past the window: %v", ro)
		}
	}
	var refusal *credgate.Refusal
	if _, err := h.srv.CredRemote.RenewPass(credgate.Claims{}, pass, time.Now()); !errors.As(err, &refusal) ||
		refusal.Status != http.StatusServiceUnavailable || refusal.Code != credgate.CredgateStale {
		t.Fatalf("renew of a held pass: %v; want 503 %s", err, credgate.CredgateStale)
	}
	if live, err := core.SessionCreds(true, time.Now(), 10); err != nil || len(live) == 0 {
		t.Fatalf("held, not revoked: %d live pass(es) at the core, %v", len(live), err)
	}
	if n := logs.count("the passes judged by it are held"); n != 1 {
		t.Fatalf("%d hold lines; want one (asserted again quietly)", n)
	}
	// the refused document goes (the pause is lifted): the core holds what
	// the hub has, the pass resolves again — the same pass
	if err := h.srv.Store.SetFleetSetting(longPoolPause, "", time.Now()); err != nil {
		t.Fatal(err)
	}
	for end := time.Now().Add(5 * time.Second); ; time.Sleep(50 * time.Millisecond) {
		if ro := resolve(); ro["valid"] == true {
			break
		}
		if time.Now().After(end) {
			t.Fatalf("the hold was not lifted once the core takes the documents\n%s", logs.buf.String())
		}
	}
	// a hold the hub stops asserting expires by itself (2 × the window)
	stop()
	if err := h.srv.Store.SetFleetSetting(longPoolPause, "on", time.Now()); err != nil {
		t.Fatal(err)
	}
	if _, err := h.srv.pushPass(context.Background()); err != nil {
		t.Fatal(err)
	}
	time.Sleep(600 * time.Millisecond)
	if _, err := h.srv.pushPass(context.Background()); err != nil {
		t.Fatal(err)
	}
	h.srv.credHoldPass(context.Background(), time.Now())
	if ro := resolve(); ro["error"] != credgate.CredgateStale {
		t.Fatalf("held again: %v", ro)
	}
	time.Sleep(h.srv.credHoldTTL() + 200*time.Millisecond)
	if ro := resolve(); ro["valid"] != true {
		t.Fatalf("a hold nobody asserted for %s: %v; want it expired", h.srv.credHoldTTL(), ro)
	}
}

// unauthPost is a POST with no credential at all.
func unauthPost(t *testing.T, h *harness, path, body string) int {
	t.Helper()
	req, _ := http.NewRequest(http.MethodPost, h.http.URL+path, bytes.NewReader([]byte(body)))
	req.Header.Set("Content-Type", "application/json")
	res, err := h.http.Client().Do(req)
	if err != nil {
		t.Fatal(err)
	}
	res.Body.Close()
	return res.StatusCode
}

// TestCredGateUnauthTranslatesNothing (M-c): a POST with no credential to an
// ack path or a gated path is refused before anything is translated; an
// admin's gated write is translated (its before) and pushed.
func TestCredGateUnauthTranslatesNothing(t *testing.T) {
	h, _, _ := policyRig(t)
	front := &coreFront{}
	remoteCoreFront(t, h, front)
	if _, err := h.srv.pushPass(context.Background()); err != nil {
		t.Fatal(err)
	}
	n0 := h.srv.credPushed.translations.Load()
	for _, path := range []string{OrgMembersPath, OrgBudgetPath, OrgsPath, PoolsPath, PoolMovePath, "/v1/fleet/settings", CredPolicyPath, MachinePolicyPath} {
		if code := unauthPost(t, h, path, `{"org_id":"acme","principal":"gh:1","budget":"5h=1k"}`); code < 400 {
			t.Fatalf("an unauthenticated POST %s: %d", path, code)
		}
	}
	if n := h.srv.credPushed.translations.Load(); n != n0 {
		t.Fatalf("unauthenticated POSTs cost %d translation(s); want none", n-n0)
	}
	if code, out := h.post(t, "/v1/fleet/settings", map[string]any{"key": PersonBudgetPrefix + pBob, "value": "5h=1k"}); code != 200 {
		t.Fatalf("an admin's settings write: %d %v", code, out)
	}
	if n := h.srv.credPushed.translations.Load(); n < n0+2 {
		t.Fatalf("an admin's gated write: %d translation(s); want its before and its pass", n-n0)
	}
}

// TestCredAckWritesOnePass (M-c): concurrent ack writes against a slow core
// share passes — never more than one in the air — and every write answers.
func TestCredAckWritesOnePass(t *testing.T) {
	h, _, _ := policyRig(t)
	onList(t, h, pBob, "bob")
	if code, out := h.post(t, OrgsPath, map[string]any{"org_id": "acme"}); code != 200 {
		t.Fatal(code, out)
	}
	if code, out := h.post(t, OrgMembersPath, map[string]any{"principal": pBob, "org_id": "acme"}); code != 200 {
		t.Fatal(code, out)
	}
	front := &coreFront{}
	remoteCoreFront(t, h, front)
	if _, err := h.srv.pushPass(context.Background()); err != nil {
		t.Fatal(err)
	}
	front.delay.Store(int64(20 * time.Millisecond))
	const n = 12
	var wg sync.WaitGroup
	codes := make([]int, n)
	for i := 0; i < n; i++ {
		wg.Add(1)
		go func(i int) {
			defer wg.Done()
			codes[i], _ = h.post(t, OrgBudgetPath, map[string]any{"org_id": "acme", "budget": fmt.Sprintf("5h=%dk", i+1)})
		}(i)
	}
	wg.Wait()
	for i, c := range codes {
		if c != 200 && c != http.StatusAccepted {
			t.Fatalf("write %d: %d", i, c)
		}
	}
	if most := h.srv.credAcks.most.Load(); most != 1 {
		t.Fatalf("%d ack passes in the air at once; want 1", most)
	}
}

// TestCredAckPaths202 (M1, M-c): each write outside the gate — an
// organization, its members, a pool — that changes a document the core then
// refuses answers 202 with credgate_warning, the write standing; a pool move
// (a credential's row, no document) and a write the core takes answer 200.
func TestCredAckPaths202(t *testing.T) {
	h, _, _ := policyRig(t)
	onList(t, h, pBob, "bob")
	ok := func(path string, body any) {
		t.Helper()
		if code, out := h.post(t, path, body); code != 200 {
			t.Fatalf("POST %s %v: %d %v", path, body, code, out)
		}
	}
	ok(OrgsPath, map[string]any{"org_id": "acme", "name": "Acme"})
	ok(PoolsPath, map[string]any{"pool_id": "acme-pro", "owner_kind": "org", "owner_id": "acme"})
	front := &coreFront{}
	remoteCoreVaultFront(t, h, func(v *credvault.Vault) {
		exp := time.Now().Add(365 * 24 * time.Hour)
		for _, a := range []string{"gmail", "icloud", "legacy"} {
			if err := v.Put(store.PoolPrincipal, credvault.Claude, a, credvault.Secret{SetupToken: "sk-ant-oat01-" + a, ExpiresAt: &exp}); err != nil {
				t.Fatal(err)
			}
		}
	}, front)
	if _, err := h.srv.pushPass(context.Background()); err != nil {
		t.Fatal(err)
	}
	accepted := func(path string, body any) {
		t.Helper()
		code, out := h.post(t, path, body)
		if code != http.StatusAccepted || out[CredgateWarning] == nil {
			t.Fatalf("POST %s %v with the core refusing: %d %v; want 202 with %s", path, body, code, out, CredgateWarning)
		}
		front.refuseAll.Store(false)
		if _, err := h.srv.pushPass(context.Background()); err != nil {
			t.Fatal(err)
		}
		front.refuseAll.Store(true)
	}
	front.refuseAll.Store(true)
	accepted(OrgMembersPath, map[string]any{"principal": pBob, "org_id": "acme"})
	// a pool move rewrites a credential's row, no pushed document: the pass
	// finds nothing new refused and the answer stays 200 (§5.8)
	if code, out := h.post(t, PoolMovePath, map[string]any{"provider": "claude", "account": "legacy", "pool_id": "acme-pro"}); code != 200 || out[CredgateWarning] != nil {
		t.Fatalf("a pool move: %d %v", code, out)
	}
	accepted(PoolsPath, map[string]any{"pool_id": "acme-pro", "enabled": false})
	accepted(OrgsPath, map[string]any{"org_id": "acme", "name": "Acme", "allow_platform_pool": false})
	front.refuseAll.Store(false)
	if code, out := h.post(t, OrgBudgetPath, map[string]any{"org_id": "acme", "budget": "5h=2k"}); code != 200 || out[CredgateWarning] != nil {
		t.Fatalf("a write the core takes: %d %v", code, out)
	}
}

// TestCredEnsureSlowIsNotDown (L-1): an ensure whose own clock runs out (a
// slow core, a slow translation) is not the core giving no answer — the
// service dispatcher skips that service and goes on; a core that does not
// answer at all is (credDown), and stops the tick.
func TestCredEnsureSlowIsNotDown(t *testing.T) {
	h, _, _, _, _ := sessHarness(t)
	front := &coreFront{}
	remoteCoreFront(t, h, front)
	front.delay.Store(int64(3 * time.Second)) // past the 2 s wait, inside the flight's 5 s
	err := h.srv.credDocsEnsure(context.Background(), "svc:livepage", svcRunMachine)
	var down *credDown
	if err == nil || errors.As(err, &down) {
		t.Fatalf("a slow ensure: %v; want an error that is not credDown", err)
	}
	front.delay.Store(0)
	h.srv.CredRemote = deadRemote(t)
	h.srv.credForgetSeen()
	moveVersion(t, h.srv.Store, 3)
	if err := h.srv.credDocsEnsure(context.Background(), "svc:other", svcRunMachine); !errors.As(err, &down) {
		t.Fatalf("no core: %v; want credDown", err)
	}
}
