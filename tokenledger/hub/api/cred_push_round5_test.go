package api

import (
	"context"
	"errors"
	"net/http"
	"strconv"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/control"
)

// The fifth review of #5881 (F1-F6): an ensure confirms with the core what
// it relies on, never this replica's memory; a document the core refuses
// fails a call only when it is that call's own; an admin write is undone only
// for a refused document it changed; a slow translation is not the core down.

// moveVersion moves the documents' version with a write no call here reads
// (another person's pause), so the next ensure takes its slow path.
func moveVersion(t *testing.T, st *store.Store, i int) {
	t.Helper()
	v := ""
	if i%2 == 0 {
		v = "on"
	}
	if err := st.SetFleetSetting(credgate.OwnPausedKey("gh:2000", "claude", "theirs"), v, time.Now()); err != nil {
		t.Fatal(err)
	}
}

// TestCredEnsureSharedKeyRefused (F2): the core refuses a document every
// call reads (the trial allowlist). Other people's issues and renews still
// go through — judged by what the core holds — the refusal is counted on
// /healthz, the same body is not pushed again call after call, and nobody's
// own documents are taken for refused.
func TestCredEnsureSharedKeyRefused(t *testing.T) {
	h, node, _, fleet, _ := sessHarness(t)
	front := &coreFront{}
	remoteCoreFront(t, h, front)
	front.refuse.Store(TrialCredAllowKey)
	if err := h.srv.Store.SetFleetSetting(TrialCredAllowKey, `"*"`, time.Now()); err != nil {
		t.Fatal(err)
	}
	issued := sessIssue(t, h, node, fleet, map[string]any{"providers": []string{"claude"}})
	cred, _ := issued["cred"].(string)
	if cred == "" {
		t.Fatalf("issue while a shared key is refused: %v", issued)
	}
	first := front.refusedN.Load()
	if first == 0 {
		t.Fatal("the drill did not refuse the key")
	}
	assertion := func() string { return signWorkerAssertion(assertClaims(fleet, time.Now()), HashToken(node)) }
	for i := 0; i < 5; i++ {
		moveVersion(t, h.srv.Store, i)
		if st, out := sessDo(t, h, http.MethodPost, "/v1/fleet/session-cred", node, assertion(), map[string]any{"providers": []string{"claude"}}); st != 200 {
			t.Fatalf("issue %d while a shared key is refused: %d %v", i, st, out)
		}
		if st, out := sessDo(t, h, http.MethodPost, "/v1/fleet/session-cred/renew", node, "", map[string]any{"cred": cred}); st != 200 {
			t.Fatalf("renew %d while a shared key is refused: %d %v", i, st, out)
		}
	}
	if n := front.refusedN.Load(); n != first {
		t.Fatalf("the refused body was pushed again by the calls: %d → %d refusals", first, n)
	}
	if hz := healthz(t, h); hz["credgate_push_refused"] == "0" || hz["credgate_push"] != "behind" {
		t.Fatalf("/healthz does not count the refused key: %v", hz)
	}
	if h.srv.credRefusedFor("gh:1005") {
		t.Fatal("a shared key's refusal is taken for this person's own")
	}
	if h.srv.credCoreDown() {
		t.Fatal("a refused key is the core down")
	}
}

// TestCredEnsureOwnKeyRefused (F2): the core refusing this person's own
// budget fails their issue (503) — once pushed, not again for the same body
// — and the service whose own document is refused is not started over and
// over: the dispatcher holds its runs until the core takes it.
func TestCredEnsureOwnKeyRefused(t *testing.T) {
	t.Run("person", func(t *testing.T) {
		h, node, _, fleet, _ := sessHarness(t)
		front := &coreFront{}
		remoteCoreFront(t, h, front)
		front.refuse.Store("p:gh:1005")
		if err := h.srv.Store.SetFleetSetting(PersonBudgetPrefix+"gh:1005", "5h=1k", time.Now()); err != nil {
			t.Fatal(err)
		}
		assertion := func() string { return signWorkerAssertion(assertClaims(fleet, time.Now()), HashToken(node)) }
		st, out := sessDo(t, h, http.MethodPost, "/v1/fleet/session-cred", node, assertion(), map[string]any{"providers": []string{"claude"}})
		if st != http.StatusServiceUnavailable || out["error"] != credgate.UnavailableReason {
			t.Fatalf("issue with the person's own budget refused: %d %v; want 503", st, out)
		}
		if !h.srv.credRefusedFor("gh:1005") || h.srv.credRefusedFor("gh:2000") {
			t.Fatal("the refusal is not this person's alone")
		}
		first := front.refusedN.Load()
		moveVersion(t, h.srv.Store, 0)
		if st, _ := sessDo(t, h, http.MethodPost, "/v1/fleet/session-cred", node, assertion(), map[string]any{"providers": []string{"claude"}}); st != http.StatusServiceUnavailable {
			t.Fatalf("second issue: %d", st)
		}
		if n := front.refusedN.Load(); n != first {
			t.Fatalf("the refused body was pushed again: %d → %d", first, n)
		}
		// the core takes it again: the pusher's next pass puts it there, and
		// the next call sees it on the core (a refusal is remembered for at
		// most credRefusedTTL, and never past the core holding the body)
		front.refuse.Store("")
		if err := h.srv.PushCredDocs(context.Background()); err != nil {
			t.Fatal(err)
		}
		moveVersion(t, h.srv.Store, 1)
		if st, out := sessDo(t, h, http.MethodPost, "/v1/fleet/session-cred", node, assertion(), map[string]any{"providers": []string{"claude"}}); st != 200 {
			t.Fatalf("issue once the core takes it: %d %v", st, out)
		}
		if h.srv.credRefusedFor("gh:1005") {
			t.Fatal("the refusal outlived the body the core took")
		}
	})
	t.Run("service", func(t *testing.T) {
		h, ops, tok := svcEnvRig(t)
		remoteCoreVaultSrv(t, h, svcCoreAccount(t))
		h.srv.credEnsured.refuse("budget svc:livepage", "x", "a drill", time.Now())
		ref := svcSubmit(t, h, tok, svcReq("space:ws:1", "e1"))["run_id"].(string)
		h.srv.svcDispatch(context.Background(), time.Now())
		ops.quiet(300 * time.Millisecond)
		run, _ := h.srv.Store.SvcRun(store.ParseSvcRunRef(ref))
		if run.State != store.SvcRunQueued || run.Attempt > 0 {
			t.Fatalf("a service whose own document is refused was started: %s attempt %d", run.State, run.Attempt)
		}
		h.srv.credEnsured.took("budget svc:livepage", time.Now())
		h.srv.svcDispatch(context.Background(), time.Now())
		if tk := ops.expect(control.ClusterCreateSvcRun); tk.Attempt != 1 {
			t.Fatalf("once the core takes it: attempt %d", tk.Attempt)
		}
	})
}

// TestCredEnsureABA (F1): paused, resumed — the pause dropped on the core by
// a pass — paused again: the next ensure, on another replica that saw the
// first pause or on the same one, puts the pause back on the core before the
// call is judged.
func TestCredEnsureABA(t *testing.T) {
	pause := credgate.OwnPausedKey("gh:1005", "claude", "mine")
	for _, two := range []bool{true, false} {
		t.Run("two replicas="+strconv.FormatBool(two), func(t *testing.T) {
			h, node, _, fleet, _ := sessHarness(t)
			core, _ := remoteCore(t, h)
			a := h.srv
			if err := a.CredRemoteInit(); err != nil {
				t.Fatal(err)
			}
			b := a
			if two {
				b = secondReplica(t, h)
			}
			ctx := context.Background()
			set := func(v string) {
				t.Helper()
				if err := a.Store.SetFleetSetting(pause, v, time.Now()); err != nil {
					t.Fatal(err)
				}
			}
			issue := func() {
				t.Helper()
				if two {
					if err := b.credDocsEnsure(ctx, "gh:1005", "mac-d"); err != nil {
						t.Fatal(err)
					}
					return
				}
				sessIssue(t, h, node, fleet, map[string]any{"providers": []string{"claude"}})
			}
			set("on")
			issue()
			if d, _ := core.CredgatePolicy(pause); d == nil {
				t.Fatal("the first pause is not on the core")
			}
			set("")
			if err := a.PushCredDocs(ctx); err != nil {
				t.Fatal(err)
			}
			if d, _ := core.CredgatePolicy(pause); d != nil {
				t.Fatal("the resume did not drop the pause")
			}
			set("on")
			issue()
			if d, _ := core.CredgatePolicy(pause); d == nil || d.Body != "on" {
				t.Fatalf("paused again, the next call is judged without the pause: core %+v", d)
			}
		})
	}
}

// TestCredEnsureABABudget (F1): a budget tightened, loosened (pushed by a
// pass), tightened again to the same body: the next ensure puts the tight
// one back.
func TestCredEnsureABABudget(t *testing.T) {
	h, _, _, _, _ := sessHarness(t)
	core, _ := remoteCore(t, h)
	a := h.srv
	if err := a.CredRemoteInit(); err != nil {
		t.Fatal(err)
	}
	b := secondReplica(t, h)
	ctx := context.Background()
	set := func(v string) {
		t.Helper()
		if err := a.Store.SetFleetSetting(PersonBudgetPrefix+"gh:1005", v, time.Now()); err != nil {
			t.Fatal(err)
		}
	}
	set("5h=1k")
	if err := b.credDocsEnsure(ctx, "gh:1005", "mac-d"); err != nil {
		t.Fatal(err)
	}
	tight, _ := core.CredgateBudget("p:gh:1005")
	set("5h=100m")
	if err := a.PushCredDocs(ctx); err != nil {
		t.Fatal(err)
	}
	if d, _ := core.CredgateBudget("p:gh:1005"); d == nil || d.Body == tight.Body {
		t.Fatal("the loosening did not reach the core")
	}
	set("5h=1k")
	if err := b.credDocsEnsure(ctx, "gh:1005", "mac-d"); err != nil {
		t.Fatal(err)
	}
	if d, _ := core.CredgateBudget("p:gh:1005"); d == nil || d.Body != tight.Body {
		t.Fatalf("tightened again, the core still holds the loose budget: %+v", d)
	}
}

// TestCredPushGateUnrelatedRefused (F3): while the core refuses a document
// an admin write does not change, the write goes through; a write that
// changes the refused document is undone and answered 503.
func TestCredPushGateUnrelatedRefused(t *testing.T) {
	h, _, _ := policyRig(t)
	front := &coreFront{}
	remoteCoreFront(t, h, front)
	if code, out := h.post(t, "/v1/fleet/settings", map[string]any{"key": TrialCredAllowKey, "value": `"*"`}); code != http.StatusOK {
		t.Fatal(code, out)
	}
	front.refuse.Store(TrialCredAllowKey)
	if err := h.srv.Store.SetFleetSetting(TrialCredAllowKey, `[]`, time.Now()); err != nil { // the core now refuses it
		t.Fatal(err)
	}
	key := PersonBudgetPrefix + "gh:9999"
	if code, out := h.post(t, "/v1/fleet/settings", map[string]any{"key": key, "value": "5h=1k"}); code != http.StatusOK {
		t.Fatalf("an unrelated write while another document is refused: %d %v", code, out)
	}
	if settings, _ := h.srv.Store.FleetSettings(); settings[key] == "" {
		t.Fatalf("the unrelated write was undone: %q", settings[key])
	}
	// a third body (the core holds "*", the hub [] it refused)
	code, out := h.post(t, "/v1/fleet/settings", map[string]any{"key": TrialCredAllowKey, "value": `["00000000-0000-4000-8000-000000000000"]`})
	if code != http.StatusServiceUnavailable || out["error"] != CredgatePushFailed {
		t.Fatalf("a write of the refused document: %d %v; want 503", code, out)
	}
	if settings, _ := h.srv.Store.FleetSettings(); settings[TrialCredAllowKey] != `[]` {
		t.Fatalf("the refused write stayed: %q", settings[TrialCredAllowKey])
	}
}

// TestCredPushSlowTranslation (F5): a pass that runs out of time before it
// reaches the core — its translation slow, its context gone — fails that
// pass and never says the core is down; the translation stops on its
// context; a pass's calls to the core get a clock of their own.
func TestCredPushSlowTranslation(t *testing.T) {
	h, _, _ := policyRig(t)
	remoteCore(t, h)
	if err := h.srv.CredRemoteInit(); err != nil {
		t.Fatal(err)
	}
	settings, _ := h.srv.Store.FleetSettingsNow()
	gone, cancel := context.WithCancel(context.Background())
	cancel()
	if _, err := h.srv.credPushDocsFrom(gone, settings); !errors.Is(err, context.Canceled) {
		t.Fatalf("the translation went on past its context: %v", err)
	}
	ctx, cancel2 := context.WithTimeout(context.Background(), time.Nanosecond)
	defer cancel2()
	time.Sleep(time.Millisecond)
	_, err := h.srv.pushPass(ctx)
	if err == nil {
		t.Fatal("a pass with no time left went through")
	}
	var cd *credDown
	if errors.As(err, &cd) {
		t.Fatalf("a pass that never reached the core says the core is down: %v", err)
	}
	h.srv.credPushed.outcome(nil, err, time.Now(), time.Now(), 0, 0)
	if h.srv.credCoreDown() {
		t.Fatal("a slow translation holds the service runs")
	}
	// a pass whose translation used up a short context still gives its core
	// calls their own credPushTimeout: started with 0 of its 30 s left past
	// the translation, it would have failed above; here the whole pass runs
	if _, err := h.srv.pushPass(context.Background()); err != nil {
		t.Fatalf("a pass: %v", err)
	}
}

// TestCredEnsureMachineRenamed (BREAK-IT credgate-machine-renamed): the core
// holds an older m: document that still lists this endpoint; the first
// ensure that puts this machine's own m: on the core takes the endpoint out
// of the other (dropped: no endpoint left there).
func TestCredEnsureMachineRenamed(t *testing.T) {
	h, node, _, fleet, _ := sessHarness(t)
	core, _ := remoteCore(t, h)
	eps, err := h.srv.Store.ListEndpoints("")
	if err != nil {
		t.Fatal(err)
	}
	ep := ""
	for _, e := range eps {
		if h.srv.policyMachine(e.ID) == "mac-d" {
			ep = e.ID
		}
	}
	if ep == "" {
		t.Fatal("no endpoint joined as mac-d")
	}
	old := credgate.MachinePolicy{Machine: "mac-old", Endpoints: []string{ep}}
	if _, err := h.srv.CredRemote.PushPolicy(context.Background(), credgate.PolicyMachineNS+"mac-old", []byte(jsonText(old)), 1); err != nil {
		t.Fatal(err)
	}
	sessIssue(t, h, node, fleet, map[string]any{"providers": []string{"claude"}})
	// the move runs after the call's flight answered, detached (L-3)
	for end := time.Now().Add(5 * time.Second); ; time.Sleep(20 * time.Millisecond) {
		d, _ := core.CredgatePolicy(credgate.PolicyMachineNS + "mac-old")
		if d == nil {
			break
		}
		if time.Now().After(end) {
			t.Fatalf("the old machine's document still lists the endpoint: %s", d.Body)
		}
	}
	if d, _ := core.CredgatePolicy(credgate.PolicyMachineNS + "mac-d"); d == nil {
		t.Fatal("this machine's document is not on the core")
	}
}
