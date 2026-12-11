package api

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"encoding/base64"
	"errors"
	"log"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate/corestore"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate/server"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credvault"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/control"
)

// The sixth review of #5881 (M1, L2-L9; docs/dev/CRED-GATEWAY.md §5.8): a
// shared document the core refuses is bounded — past the window the calls
// judged by it fail closed, loudly — and a writer outside the gate is told;
// a refusal's window runs from the core's answer; the memory of what the core
// holds is dropped when a pass finds it lost; a pass's core calls have their
// own clocks; the gate reads the database; the leader asks the core before it
// dispatches; a hosted turn is put back unspent when the core cannot be asked.

// capturedLog collects the log lines written while it is installed.
type capturedLog struct {
	mu  sync.Mutex
	buf bytes.Buffer
}

func (c *capturedLog) Write(p []byte) (int, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.buf.Write(p)
}

func (c *capturedLog) count(sub string) int {
	c.mu.Lock()
	defer c.mu.Unlock()
	return strings.Count(c.buf.String(), sub)
}

func captureLogLines(t *testing.T) *capturedLog {
	c := &capturedLog{}
	prev := log.Writer()
	log.SetOutput(c)
	t.Cleanup(func() { log.SetOutput(prev) })
	return c
}

// longPoolPause is a pool pause whose key the core itself refuses: more than
// the 512 bytes a document key may be (credgate/server: badArgs). A real core,
// no front: the refusal is the core's own.
var longPoolPause = credgate.PoolPausedPrefix + strings.Repeat("a", 520)

// TestCredRefusedSharedFailsClosed (M1): a real core refuses a shared
// document (a pool pause, read by every call). Within the window, calls go on
// judged by what the core holds; /healthz counts it and says how long; every
// pusher pass repeats the WARNING. Past the window, issue, renew, preflight
// and lease fail closed — 503 credgate_unavailable, refused_stale — and once
// the document goes (or the core takes it) they answer again.
func TestCredRefusedSharedFailsClosed(t *testing.T) {
	h, node, _, fleet, _ := sessHarness(t)
	remoteCore(t, h)
	h.srv.CredRefusedWindow = 600 * time.Millisecond
	logs := captureLogLines(t)
	if err := h.srv.Store.SetFleetSetting(longPoolPause, "on", time.Now()); err != nil {
		t.Fatal(err)
	}
	assertion := func() string { return signWorkerAssertion(assertClaims(fleet, time.Now()), HashToken(node)) }
	issue := func() (int, map[string]any) {
		return sessDo(t, h, http.MethodPost, "/v1/fleet/session-cred", node, assertion(), map[string]any{"providers": []string{"claude"}})
	}
	st, out := issue()
	cred, _ := out["cred"].(string)
	if st != 200 || cred == "" {
		t.Fatalf("issue within the window: %d %v", st, out)
	}
	if hz := healthz(t, h); hz["credgate_push_refused"] != "1" || hz["credgate_push_refused_oldest_s"] == "" {
		t.Fatalf("/healthz does not say the refusal and its age: %v", hz)
	}
	// the pusher's passes: one WARNING each while anything is refused
	for i := 0; i < 2; i++ {
		if _, err := h.srv.pushPass(context.Background()); err != nil {
			t.Fatal(err)
		}
		h.srv.credRefusedWarn(time.Now())
	}
	if n := logs.count("WARNING credgate push: the core refuses 1 document(s): policy " + longPoolPause); n != 2 {
		t.Fatalf("%d WARNINGs over two passes; want one a pass", n)
	}
	time.Sleep(700 * time.Millisecond)
	st, out = issue()
	if st != http.StatusServiceUnavailable || out["error"] != credgate.UnavailableReason || !strings.Contains(out["message"].(string), CredRefusedStale) {
		t.Fatalf("issue past the window: %d %v; want 503 %s", st, out, CredRefusedStale)
	}
	if st, out := sessDo(t, h, http.MethodPost, "/v1/fleet/session-cred/renew", node, "", map[string]any{"cred": cred}); st != http.StatusServiceUnavailable {
		t.Fatalf("renew past the window: %d %v", st, out)
	}
	if st, out := sessDo(t, h, http.MethodGet, "/v1/fleet/session-cred/target?provider=claude", node, "", nil); st != http.StatusServiceUnavailable {
		t.Fatalf("preflight past the window: %d %v", st, out)
	}
	// the lease's own ensure (this rig's core has no vault for the handler's
	// road to reach it: the core's lease is asked directly)
	var stale *credStaleRefused
	if _, err := h.srv.cred().LeaseForMachine(context.Background(), credgate.Claims{Act: credgate.ActLease, Sub: "gh:1005", Machine: "mac-d"}, nil); !errors.As(err, &stale) {
		t.Fatalf("lease past the window: %v", err)
	}
	// the document goes: the next pass sees nothing refused, calls answer
	if err := h.srv.Store.SetFleetSetting(longPoolPause, "", time.Now()); err != nil {
		t.Fatal(err)
	}
	if _, err := h.srv.pushPass(context.Background()); err != nil {
		t.Fatal(err)
	}
	if st, out := issue(); st != 200 {
		t.Fatalf("issue once nothing is refused: %d %v", st, out)
	}
	if hz := healthz(t, h); hz["credgate_push_refused"] != "0" || hz["credgate_push_refused_oldest_s"] != "0" {
		t.Fatalf("/healthz after: %v", hz)
	}
}

// TestCredRefusedScope (M1): the narrowest calls a refused shared document
// fails past the window — the mode: every call; an organization's budget:
// that organization's members only.
func TestCredRefusedScope(t *testing.T) {
	t.Run("mode", func(t *testing.T) {
		h, _, _, _, _ := sessHarness(t)
		front := &coreFront{}
		remoteCoreFront(t, h, front)
		h.srv.CredRefusedWindow = 300 * time.Millisecond
		front.refuse.Store(credgate.PolicyModeKey)
		ctx := context.Background()
		if err := h.srv.credDocsEnsure(ctx, "gh:1005", "mac-d"); err != nil {
			t.Fatalf("within the window: %v", err)
		}
		time.Sleep(400 * time.Millisecond)
		for _, who := range []string{"gh:1005", "gh:2000", "svc:livepage"} {
			var stale *credStaleRefused
			if err := h.srv.credDocsEnsure(ctx, who, "mac-d"); !errors.As(err, &stale) || !errors.Is(err, credgate.ErrUnavailable) {
				t.Fatalf("%s past the window with the mode refused: %v", who, err)
			}
		}
		front.refuse.Store("")
		if _, err := h.srv.pushPass(ctx); err != nil {
			t.Fatal(err)
		}
		if err := h.srv.credDocsEnsure(ctx, "gh:1005", "mac-d"); err != nil {
			t.Fatalf("the core takes the mode again: %v", err)
		}
	})
	t.Run("org budget", func(t *testing.T) {
		h, _, _, _, _ := sessHarness(t)
		front := &coreFront{}
		remoteCoreFront(t, h, front)
		h.srv.CredRefusedWindow = 300 * time.Millisecond
		now := time.Now()
		onList(t, h, "gh:1005", "frank")
		if code, out := h.post(t, OrgsPath, map[string]any{"org_id": "acme"}); code != 200 {
			t.Fatal(code, out)
		}
		if code, out := h.post(t, OrgMembersPath, map[string]any{"principal": "gh:1005", "org_id": "acme"}); code != 200 {
			t.Fatal(code, out)
		}
		front.refuse.Store("org:acme")
		if err := h.srv.Store.SetFleetSetting(OrgBudgetPrefix+"acme", "5h=1k", now); err != nil {
			t.Fatal(err)
		}
		ctx := context.Background()
		if err := h.srv.credDocsEnsure(ctx, "gh:1005", "mac-d"); err != nil {
			t.Fatalf("a member within the window: %v", err)
		}
		time.Sleep(400 * time.Millisecond)
		var stale *credStaleRefused
		if err := h.srv.credDocsEnsure(ctx, "gh:1005", "mac-d"); !errors.As(err, &stale) {
			t.Fatalf("a member past the window: %v", err)
		}
		if err := h.srv.credDocsEnsure(ctx, "gh:2000", "mac-d"); err != nil {
			t.Fatalf("someone outside the organization is refused for its budget: %v", err)
		}
	})
}

// TestCredAckWriteRefused (M1): an organization's budget — a writer outside
// the gate — tightened while the core refuses that document: the write
// stands and answers 202 with credgate_warning, never a plain 200; with the
// core taking it, 200.
func TestCredAckWriteRefused(t *testing.T) {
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
	front.refuse.Store("org:acme")
	code, out := h.post(t, OrgBudgetPath, map[string]any{"org_id": "acme", "budget": "5h=1k"})
	if code != http.StatusAccepted || out[CredgateWarning] == nil {
		t.Fatalf("a budget the core refuses: %d %v; want 202 with %s", code, out, CredgateWarning)
	}
	if settings, _ := h.srv.Store.FleetSettings(); settings[OrgBudgetPrefix+"acme"] == "" {
		t.Fatal("the write was undone")
	}
	front.refuse.Store("")
	if code, out := h.post(t, OrgBudgetPath, map[string]any{"org_id": "acme", "budget": "5h=2k"}); code != 200 || out[CredgateWarning] != nil {
		t.Fatalf("a budget the core takes: %d %v", code, out)
	}
}

// TestCredRefusalWindowExpires (L3): a call that skips a body refused lately
// neither renews the window nor rewrites the reason; once credRefusedTTL has
// passed since the core's own answer the next ensure pushes it again.
func TestCredRefusalWindowExpires(t *testing.T) {
	h, _, _, _, _ := sessHarness(t)
	front := &coreFront{}
	remoteCoreFront(t, h, front)
	front.refuse.Store("p:gh:1005")
	if err := h.srv.Store.SetFleetSetting(PersonBudgetPrefix+"gh:1005", "5h=1k", time.Now()); err != nil {
		t.Fatal(err)
	}
	ctx := context.Background()
	if err := h.srv.credDocsEnsure(ctx, "gh:1005", "mac-d"); err == nil {
		t.Fatal("own budget refused: the call went through")
	}
	hk := "budget p:gh:1005"
	e := &h.srv.credEnsured
	e.mu.Lock()
	first := e.refused[hk]
	e.mu.Unlock()
	pushes := front.refusedN.Load()
	for i := 0; i < 3; i++ {
		moveVersion(t, h.srv.Store, i)
		if err := h.srv.credDocsEnsure(ctx, "gh:1005", "mac-d"); err == nil {
			t.Fatal("own budget refused: the call went through")
		}
	}
	e.mu.Lock()
	now := e.refused[hk]
	e.mu.Unlock()
	if !now.at.Equal(first.at) || now.why != first.why {
		t.Fatalf("a skip renewed the window or rewrote the reason: %+v → %+v", first, now)
	}
	if n := front.refusedN.Load(); n != pushes {
		t.Fatalf("pushed again within the window: %d → %d", pushes, n)
	}
	// the window ran out (as if credRefusedTTL passed)
	e.mu.Lock()
	r := e.refused[hk]
	r.at = r.at.Add(-credRefusedTTL - time.Second)
	e.refused[hk] = r
	e.mu.Unlock()
	moveVersion(t, h.srv.Store, 9)
	_ = h.srv.credDocsEnsure(ctx, "gh:1005", "mac-d")
	if n := front.refusedN.Load(); n != pushes+1 {
		t.Fatalf("the ensure after the window did not try again: %d → %d", pushes, n)
	}
}

// TestCredPushCoreLost (L2): a core that comes back empty — or a pass that
// fails — drops this replica's memory of what the core holds: the next ensure
// asks the core again instead of taking its fast path.
func TestCredPushCoreLost(t *testing.T) {
	h, _, _, _, _ := sessHarness(t)
	remoteCore(t, h)
	ctx := context.Background()
	if _, err := h.srv.pushPass(ctx); err != nil {
		t.Fatal(err)
	}
	if err := h.srv.credDocsEnsure(ctx, "gh:1005", "mac-d"); err != nil {
		t.Fatal(err)
	}
	seq, _ := h.srv.Store.CredDocsSeq()
	if !h.srv.credPushed.fullAt(seq, nil) {
		t.Fatal("no whole pass recorded")
	}
	// the core restarts empty, at the same address
	empty, _ := remoteCore(t, h)
	if _, err := h.srv.pushPass(ctx); err != nil {
		t.Fatal(err)
	}
	h.srv.credEnsured.mu.Lock()
	kept := len(h.srv.credEnsured.done)
	h.srv.credEnsured.mu.Unlock()
	if kept != 0 {
		t.Fatalf("a pass that found the core empty kept %d key sets' memory", kept)
	}
	if d, _ := empty.CredgatePolicy(credgate.PolicyModeKey); d == nil {
		t.Fatal("the pass did not refill the empty core")
	}
	// a failed pass forgets too
	if err := h.srv.credDocsEnsure(ctx, "gh:1005", "mac-d"); err != nil {
		t.Fatal(err)
	}
	h.srv.CredRemote = deadRemote(t)
	if _, err := h.srv.pushPass(ctx); err == nil {
		t.Fatal("a pass with no core went through")
	}
	h.srv.credEnsured.mu.Lock()
	kept = len(h.srv.credEnsured.done)
	h.srv.credEnsured.mu.Unlock()
	if kept != 0 || h.srv.credPushed.fullAt(seq, nil) {
		t.Fatal("a failed pass kept the memory")
	}
}

// deadRemote is a remote core no one answers at.
func deadRemote(t *testing.T) *credgate.Remote {
	t.Helper()
	srv := httptest.NewServer(http.NotFoundHandler())
	url := srv.URL
	srv.Close()
	_, priv, _ := ed25519.GenerateKey(nil)
	rem, err := credgate.NewRemote(credgate.RemoteConfig{URL: url, Key: "fgk_00000000_" + strings.Repeat("x", 40), CallerID: "hub", SignKey: priv,
		Audience: "credgate-test", Retries: -1, Timeout: time.Second})
	if err != nil {
		t.Fatal(err)
	}
	return rem
}

// TestCredPushWireOwnClock (L5): a pass whose own context has almost nothing
// left when it reaches the core still gives each core call its own
// credPushTimeout — a slow core answering within it is not the core down.
func TestCredPushWireOwnClock(t *testing.T) {
	h, _, _ := policyRig(t)
	front := &coreFront{}
	remoteCoreFront(t, h, front)
	if err := h.srv.CredRemoteInit(); err != nil {
		t.Fatal(err)
	}
	front.delay.Store(int64(300 * time.Millisecond))
	ctx, cancel := context.WithTimeout(context.Background(), 200*time.Millisecond)
	defer cancel()
	refused, err := h.srv.pushPass(ctx)
	var cd *credDown
	if errors.As(err, &cd) {
		t.Fatalf("a pass whose context ran out during the core calls says the core is down: %v", err)
	}
	if err != nil || len(refused) > 0 {
		t.Fatalf("pass: %v %v", refused, err)
	}
}

// TestCredGateBeforeFromDB (L7): another replica writes a document the core
// refuses; within this replica's 2 s settings cache an admin writes another
// key through the gate. The write is not charged with the other replica's
// change: it answers 200 and nothing of the other's is undone.
func TestCredGateBeforeFromDB(t *testing.T) {
	h, _, _ := policyRig(t)
	front := &coreFront{}
	remoteCoreFront(t, h, front)
	b := secondReplica(t, h)
	if _, err := h.srv.Store.FleetSettings(); err != nil { // this replica's cache, warm
		t.Fatal(err)
	}
	front.refuse.Store(TrialCredAllowKey)
	if err := b.Store.SetFleetSetting(TrialCredAllowKey, `[]`, time.Now()); err != nil {
		t.Fatal(err)
	}
	key := PersonBudgetPrefix + "gh:9999"
	if code, out := h.post(t, "/v1/fleet/settings", map[string]any{"key": key, "value": "5h=1k"}); code != http.StatusOK {
		t.Fatalf("a write within 2 s of another replica's: %d %v", code, out)
	}
	settings, _ := h.srv.Store.FleetSettingsNow()
	if settings[key] == "" || settings[TrialCredAllowKey] != `[]` {
		t.Fatalf("undone: %q, the other replica's %q", settings[key], settings[TrialCredAllowKey])
	}
}

// remoteCoreVaultFront is remoteCoreVault behind front.
func remoteCoreVaultFront(t *testing.T, h *harness, seed func(v *credvault.Vault), front *coreFront) *store.Store {
	t.Helper()
	st, err := store.Open(filepath.Join(t.TempDir(), "core.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { st.Close() })
	if err := st.EnsureNodes(); err != nil {
		t.Fatal(err)
	}
	pub, priv, _ := ed25519.GenerateKey(nil)
	now := time.Now()
	if err := st.PutCredgateCaller(corestore.Caller{ID: "hub", PublicKey: base64.StdEncoding.EncodeToString(pub),
		Scopes: credgate.AllScopes, Subjects: credgate.FullRangeSubjects, Enabled: true}, now); err != nil {
		t.Fatal(err)
	}
	key, _, err := credgate.MintCallerKey(st, "hub", nil, now)
	if err != nil {
		t.Fatal(err)
	}
	sealer, _ := credvault.NewSealer(e2eSealKey)
	vault := &credvault.Vault{Store: st, Sealer: sealer, Refresher: &stubRefresher{}}
	if seed != nil {
		seed(vault)
	}
	core := httptest.NewServer(front.wrap(server.New(server.Config{ID: "credgate-test", Store: st, Vault: vault,
		SessionKey: h.srv.SessionCredKey, Logf: t.Logf})))
	t.Cleanup(core.Close)
	rem, err := credgate.NewRemote(credgate.RemoteConfig{URL: core.URL, Key: key, CallerID: "hub", SignKey: priv, Audience: "credgate-test",
		Retries: -1, Timeout: 2 * time.Second, Logf: t.Logf})
	if err != nil {
		t.Fatal(err)
	}
	rehandle(t, h, func() { h.srv.CredRemote = rem })
	return st
}

// TestSvcDispatchLearnsOtherReplicaRefusal (L8): the core refuses a
// service's own budget; the replica that met it is not the dispatcher. The
// leader asks the core before it starts a run — one push, its run stays
// queued, the next tick pushes nothing again — and starts it once the core
// takes the document.
func TestSvcDispatchLearnsOtherReplicaRefusal(t *testing.T) {
	h, ops, tok := svcEnvRig(t)
	front := &coreFront{}
	remoteCoreVaultFront(t, h, svcCoreAccount(t), front)
	if err := h.srv.Store.SetFleetSetting(SvcBudgetPrefix+"livepage", "day=1m", time.Now()); err != nil {
		t.Fatal(err)
	}
	front.refuse.Store("svc:livepage")
	other := secondReplica(t, h)
	if err := other.credDocsEnsure(context.Background(), "svc:livepage", svcRunMachine); err == nil {
		t.Fatal("the other replica's ensure went through with the service's budget refused")
	}
	seen := front.refusedN.Load()
	ref := svcSubmit(t, h, tok, svcReq("space:ws:1", "e1"))["run_id"].(string)
	h.srv.svcDispatch(context.Background(), time.Now())
	ops.quiet(300 * time.Millisecond)
	run, _ := h.srv.Store.SvcRun(store.ParseSvcRunRef(ref))
	if run.State != store.SvcRunQueued || run.Attempt > 0 {
		t.Fatalf("the leader started a run whose own document the core refuses: %s attempt %d", run.State, run.Attempt)
	}
	if n := front.refusedN.Load(); n != seen+1 {
		t.Fatalf("the leader's ask: %d → %d refusals; want one push", seen, n)
	}
	h.srv.svcDispatch(context.Background(), time.Now())
	if n := front.refusedN.Load(); n != seen+1 {
		t.Fatalf("the next tick pushed the refused body again: %d", n)
	}
	front.refuse.Store("")
	h.srv.credEnsured.mu.Lock()
	for hk, r := range h.srv.credEnsured.refused {
		r.at = r.at.Add(-credRefusedTTL - time.Second)
		h.srv.credEnsured.refused[hk] = r
	}
	h.srv.credEnsured.mu.Unlock()
	h.srv.svcDispatch(context.Background(), time.Now())
	if tk := ops.expect(control.ClusterCreateSvcRun); tk.Attempt != 1 {
		t.Fatalf("once the core takes it: attempt %d", tk.Attempt)
	}
}

// TestRunnerTurnReturnedWhenCoreRefuses (L9, L-2): the task runner's own
// machine document refused by the core — every hosted turn's pass would be
// refused — puts a claimed turn back in the queue unspent instead of ending
// it infra_error. Under a runner's real rhythm (a poll every few seconds) a
// returned turn is held back from the claims for its back-off, so the polls
// in between neither return nor spend it; it is returned again once the hold
// runs out, and ends infra_error only runnerReturnsSpan after its first
// return.
func TestRunnerTurnReturnedWhenCoreRefuses(t *testing.T) {
	h, tok := runnerRig(t)
	runnerSet(t, h, TaskRunnerKey, "on", TaskRunnerPrefix+pAlice, "on")
	id := runnerNewTask(t, h, pAlice, "k", "hello")
	tid := store.ParseRunnerTaskRef(id)
	front := &coreFront{}
	remoteCoreFront(t, h, front)
	front.refuse.Store(credgate.PolicyMachineNS + taskRunnerMachine)
	queuedOK := func(when string) {
		t.Helper()
		if row := runnerRowOf(t, h, pAlice, id); row.State != "queued" {
			t.Fatalf("%s: %+v", when, row)
		}
		if tt, err := h.srv.Store.RunnerTask(tid); err != nil || tt.Attempt != 0 {
			t.Fatalf("%s: a returned turn spent an attempt: %d %v", when, tt.Attempt, err)
		}
	}
	returns := func() int {
		h.srv.runnerReturns.mu.Lock()
		defer h.srv.runnerReturns.mu.Unlock()
		return h.srv.runnerReturns.m[tid].n
	}
	// shift moves the book d into the past: d of the runner's time went by
	shift := func(d time.Duration) {
		h.srv.runnerReturns.mu.Lock()
		r := h.srv.runnerReturns.m[tid]
		r.first, r.until = r.first.Add(-d), r.until.Add(-d)
		h.srv.runnerReturns.m[tid] = r
		h.srv.runnerReturns.mu.Unlock()
	}
	if got := runnerClaim(t, h, tok, "r1", 1); len(got) != 0 {
		t.Fatalf("a turn with no pass handed out: %v", got)
	}
	queuedOK("the first return")
	// polls during the hold: nothing claimed, nothing returned
	for i := 0; i < 10; i++ {
		if got := runnerClaim(t, h, tok, "r1", 1); len(got) != 0 {
			t.Fatalf("poll %d during the hold handed out %v", i, got)
		}
	}
	if n := returns(); n != 1 {
		t.Fatalf("polls during the hold returned it %d times; want 1", n)
	}
	queuedOK("polls during the hold")
	// a poll every 5 s for 14 minutes: returned only as each hold runs out
	// (5 s doubling to 2 min) — a handful, not one per poll
	polls := 0
	for el := 5 * time.Second; el < 14*time.Minute; el += 5 * time.Second {
		shift(5 * time.Second)
		runnerClaim(t, h, tok, "r1", 1)
		polls++
	}
	queuedOK("14 minutes of polls")
	if n := returns(); n < 3 || n > 15 || n >= polls/4 {
		t.Fatalf("%d polls returned it %d times; want only as each hold ran out", polls, n)
	}
	// past the span: it ends as before
	shift(2 * time.Minute)
	runnerClaim(t, h, tok, "r1", 1)
	if row := runnerRowOf(t, h, pAlice, id); row.State != "failed" {
		t.Fatalf("past %s: %+v; want failed (infra_error)", runnerReturnsSpan, row)
	}
}

// TestCredEnsureStampsOldCoreAndMany: the keyed stamps read on a core older
// than it (refused: every stamp read instead), and over StampsMaxKeys keys
// (read in batches of at most that many).
func TestCredEnsureStampsOldCoreAndMany(t *testing.T) {
	h, _, _, _, _ := sessHarness(t)
	front := &coreFront{}
	remoteCoreFront(t, h, front)
	ctx := context.Background()
	if _, err := h.srv.pushPass(ctx); err != nil {
		t.Fatal(err)
	}
	half := h.srv.credHalves(CredDocs{})[0]
	keys := make([]string, 0, 2*credgate.StampsMaxKeys+10)
	for i := 0; i < cap(keys); i++ {
		keys = append(keys, "m:x"+strconv.Itoa(i))
	}
	keys = append(keys, credgate.PolicyModeKey)
	before := front.stampsOf.Load()
	got, err := h.srv.ensureStamps(ctx, half, keys, false)
	if err != nil {
		t.Fatal(err)
	}
	if n := front.stampsOf.Load() - before; n != 3 {
		t.Fatalf("%d keys read in %d calls; want 3 of at most %d", len(keys), n, credgate.StampsMaxKeys)
	}
	if _, ok := got[credgate.PolicyModeKey]; !ok {
		t.Fatal("the mode's stamp is missing")
	}
	front.oldStamps.Store(true)
	got, err = h.srv.ensureStamps(ctx, half, []string{credgate.PolicyModeKey}, false)
	if err != nil {
		t.Fatalf("an older core: %v", err)
	}
	if _, ok := got[credgate.PolicyPersonTemplate]; !ok {
		t.Fatal("an older core's answer is not every stamp")
	}
}

// TestCredEnsureABAPushersRunning (F1 with the pushers running): paused,
// resumed, paused again — and a budget tightened, loosened, tightened — with
// both replicas' pushers running beside the calls: each issue on the other
// replica is judged by what was just written, and so are its lease and
// preflight.
func TestCredEnsureABAPushersRunning(t *testing.T) {
	h, node, _, fleet, _ := sessHarness(t)
	core, _ := remoteCore(t, h)
	a := h.srv
	if err := a.CredRemoteInit(); err != nil {
		t.Fatal(err)
	}
	b := secondReplica(t, h)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go a.RunCredPush(ctx)
	go b.RunCredPush(ctx)
	pause := credgate.OwnPausedKey("gh:1005", "claude", "mine")
	for i, v := range []string{"on", "", "on", "", "on"} {
		if err := a.Store.SetFleetSetting(pause, v, time.Now()); err != nil {
			t.Fatal(err)
		}
		if err := a.Store.SetFleetSetting(PersonBudgetPrefix+"gh:1005", []string{"5h=1k", "5h=100m"}[i%2], time.Now()); err != nil {
			t.Fatal(err)
		}
		if err := b.credDocsEnsure(context.Background(), "gh:1005", "mac-d"); err != nil {
			t.Fatal(err)
		}
		d, _ := core.CredgatePolicy(pause)
		if (v == "on") != (d != nil && d.Body == "on") {
			t.Fatalf("step %d: paused=%v, the core holds %+v", i, v == "on", d)
		}
		docs, _ := a.CredPushDocs(time.Now())
		if bd, _ := core.CredgateBudget("p:gh:1005"); bd == nil || bd.Body != docs.Budgets["p:gh:1005"] {
			t.Fatalf("step %d: the core's budget is not the one just written", i)
		}
		// the same through the handlers: issue, preflight, lease
		a := signWorkerAssertion(assertClaims(fleet, time.Now()), HashToken(node))
		if st, out := sessDo(t, h, http.MethodPost, "/v1/fleet/session-cred", node, a, map[string]any{"providers": []string{"claude"}}); st == http.StatusServiceUnavailable {
			t.Fatalf("step %d: issue %d %v", i, st, out)
		}
		if st, out := sessDo(t, h, http.MethodGet, "/v1/fleet/session-cred/target?provider=claude", node, "", nil); st == http.StatusServiceUnavailable {
			t.Fatalf("step %d: preflight %d %v", i, st, out)
		}
		if err := b.credDocsEnsure(context.Background(), "gh:1005", "mac-d"); err != nil { // the lease's ensure
			t.Fatalf("step %d: lease's ensure: %v", i, err)
		}
	}
}

// TestCredRefusedEmbeddedNothing: embedded, none of the sixth round's
// bookkeeping exists — the window is never read, no refusal is aged, the
// gate is not in the chain, /healthz says nothing of the pusher.
func TestCredRefusedEmbeddedNothing(t *testing.T) {
	h, _, _ := policyRig(t)
	if err := h.srv.credDocsEnsure(context.Background(), "gh:1005", "mac-d"); err != nil {
		t.Fatal(err)
	}
	if code, out := h.post(t, OrgsPath, map[string]any{"org_id": "acme"}); code != 200 || out[CredgateWarning] != nil {
		t.Fatalf("embedded org write: %d %v", code, out)
	}
	hz := healthz(t, h)
	for k := range hz {
		if strings.HasPrefix(k, "credgate_push") {
			t.Fatalf("embedded /healthz says %s", k)
		}
	}
	// the hold and the dispatcher's timeouts (M1, R5) are remote only:
	// embedded makes no table, reads no record, starts nothing
	h.srv.credHoldAfterPass(context.Background(), true, true, time.Now())
	if _, err := h.srv.Store.CredRefusedAll(); err == nil {
		t.Fatal("embedded has the refusal table")
	}
	h.srv.credHolds.mu.Lock()
	if h.srv.credHolds.held != nil || h.srv.credHolds.running {
		t.Fatal("embedded asserted a hold")
	}
	h.srv.credHolds.mu.Unlock()
	if h.srv.svcTurn.Load() != 0 {
		t.Fatal("embedded turned the dispatch order")
	}
	h.srv.credEnsured.mu.Lock()
	defer h.srv.credEnsured.mu.Unlock()
	if h.srv.credEnsured.since != nil || h.srv.credEnsured.sem != nil || h.srv.credEnsured.db != nil ||
		h.srv.credEnsured.passRefused != nil || !h.srv.credEnsured.allAt.IsZero() || h.srv.credEnsured.lift != nil {
		t.Fatal("embedded touched the remote bookkeeping")
	}
}
