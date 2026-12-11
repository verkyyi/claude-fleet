package api

import (
	"context"
	"errors"
	"net/http"
	"strconv"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate/corestore"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// The switchover gate's last four of §5.8 «推送滞后» (L1, L4, L10, L11 of
// #5896's second review).

// bumpRoads are the two ways the hub tells the core what it read: a whole
// pass and one call's ensure.
var bumpRoads = map[string]func(t *testing.T, s *Server){
	"pass": func(t *testing.T, s *Server) {
		t.Helper()
		if refused, err := s.pushPass(context.Background()); err != nil || len(refused) > 0 {
			t.Fatalf("pass: %v %v", refused, err)
		}
	},
	"ensure": func(t *testing.T, s *Server) {
		t.Helper()
		if err := s.credDocsEnsure(context.Background(), "gh:1005"); err != nil {
			t.Fatalf("ensure: %v", err)
		}
	},
}

// TestCredBumpLatePushLoses (L1): the hub's documents go A → B → A. The core
// holds A at an old version; another replica read B and its push is still in
// the air. The hub reads A again: the core holding the same text is no longer
// enough — the pass sets the table's floor to its read, the ensure raises
// the version to the one before its read (gw.BumpBudget), so B's push,
// landing late, is refused as stale and the core keeps A. Before, the core
// kept A at the old version and the late B won until the next pass.
func TestCredBumpLatePushLoses(t *testing.T) {
	for road, tell := range bumpRoads {
		t.Run(road, func(t *testing.T) {
			h, _, _, _, _ := sessHarness(t)
			front := &coreFront{}
			core := remoteCoreFront(t, h, front)
			s := h.srv
			ctx := context.Background()
			set := func(v string) {
				t.Helper()
				if err := s.Store.SetFleetSetting(PersonBudgetPrefix+"gh:1005", v, time.Now()); err != nil {
					t.Fatal(err)
				}
			}
			const key = "p:gh:1005"
			set("5h=1k")
			bumpRoads["pass"](t, s)
			a, _ := core.CredgateBudget(key)
			if a == nil {
				t.Fatal("the core has no budget " + key)
			}
			set("5h=2k") // another replica reads B here; its push is late
			docs, err := s.CredPushDocs(time.Now())
			if err != nil {
				t.Fatal(err)
			}
			late, lateV := docs.Budgets[key], seqNow(t, s.Store)
			if late == "" || late == a.Body {
				t.Fatalf("B is not another body: %q", late)
			}
			set("5h=1k") // back to A
			tell(t, s)
			if d, _ := core.CredgateBudget(key); d == nil || d.Body != a.Body {
				t.Fatalf("after the hub read A again the core holds %+v, want A", d)
			}
			raisedOrFloored(t, road, core, "credgate_budgets", key, lateV)
			if _, err := s.CredRemote.PushBudget(ctx, key, []byte(late), lateV); !errors.Is(err, corestore.ErrStaleDoc) {
				t.Fatalf("the late push of B: %v, want stale", err)
			}
			if d, _ := core.CredgateBudget(key); d == nil || d.Body != a.Body {
				t.Fatalf("the late push of B replaced A: %+v", d)
			}
		})
	}
}

// TestCredBumpLateDropLoses (L1): the hub's document goes away and comes
// back (a person pausing their own subscription and resuming). Another
// replica's drop, read while it was gone, lands after the hub read it back:
// refused as stale, the document stays on the core.
func TestCredBumpLateDropLoses(t *testing.T) {
	for road, tell := range bumpRoads {
		t.Run(road, func(t *testing.T) {
			h, _, _, _, _ := sessHarness(t)
			front := &coreFront{}
			core := remoteCoreFront(t, h, front)
			s := h.srv
			key := credgate.OwnPausedKey("gh:1005", "claude", "mine")
			set := func(v string) {
				t.Helper()
				if err := s.Store.SetFleetSetting(key, v, time.Now()); err != nil {
					t.Fatal(err)
				}
			}
			set("on")
			bumpRoads["pass"](t, s)
			if d, _ := core.CredgatePolicy(key); d == nil {
				t.Fatal("the core has no " + key)
			}
			set("") // another replica reads it gone here; its drop is late
			lateV := seqNow(t, s.Store)
			set("on")
			tell(t, s)
			if d, _ := core.CredgatePolicy(key); d == nil {
				t.Fatal("after the hub read it back the core holds nothing")
			}
			raisedOrFloored(t, road, core, "credgate_policies", key, lateV)
			if _, err := s.CredRemote.DropPolicy(context.Background(), key, lateV); !errors.Is(err, corestore.ErrStaleDoc) {
				t.Fatalf("the late drop: %v, want stale", err)
			}
			if d, _ := core.CredgatePolicy(key); d == nil {
				t.Fatal("the late drop took the document off the core")
			}
		})
	}
}

// TestCredBumpOldCore (L1): a core older than the floor / bump routes
// answers them 404 — the hub logs it once, does not ask again for a while,
// and trusts the same text at an older version as before (the pass and the
// ensure go through; nothing pushed again).
func TestCredBumpOldCore(t *testing.T) {
	h, _, _, _, _ := sessHarness(t)
	front := &coreFront{}
	core := remoteCoreFront(t, h, front)
	front.oldBump.Store(true)
	logs := captureLogLines(t)
	s := h.srv
	const key = "p:gh:1005"
	bumpRoads["pass"](t, s)
	before, _ := core.CredgateBudget(key)
	for i := 0; i < 3; i++ {
		if err := s.Store.SetFleetSetting(credgate.OwnPausedKey("gh:2000", "claude", "x"), []string{"on", ""}[i%2], time.Now()); err != nil {
			t.Fatal(err)
		}
		bumpRoads["ensure"](t, s) // before the pass: the slow path, its own bumps
		bumpRoads["pass"](t, s)
	}
	// L-d of #5916's review: the 404 is remembered — one call, not one per
	// pass and per slow ensure
	if n := front.bumps.Load() + front.floors.Load(); n != 1 {
		t.Fatalf("asked the old core %d floors / bumps over three rounds, want 1 (remembered)", n)
	}
	if d, _ := core.CredgateBudget(key); d == nil || before == nil || d.Version != before.Version {
		t.Fatalf("an old core's document moved: %+v → %+v", before, d)
	}
	if n := logs.count("the core has no floor / bump route"); n != 1 {
		t.Fatalf("the old core logged %d times, want once", n)
	}
}

// raisedOrFloored: the pass sets the table's floor above lateV (one call
// for every key); the ensure raises its own key's version above it.
func raisedOrFloored(t *testing.T, road string, core *store.Store, table, key string, lateV int64) {
	t.Helper()
	if road == "pass" {
		if f, err := core.CredgateDocFloor(table); err != nil || f <= lateV {
			t.Fatalf("%s floor %d (%v), want above %d", table, f, err, lateV)
		}
		return
	}
	var d *corestore.Doc
	if table == "credgate_budgets" {
		d, _ = core.CredgateBudget(key)
	} else {
		d, _ = core.CredgatePolicy(key)
	}
	// raised to the version before the ensure's read (M-F3): the late
	// write, read there, is no newer than what the core holds
	if d == nil || d.Version < lateV {
		t.Fatalf("the ensure left %s at %+v, want it raised to %d or later", key, d, lateV)
	}
}

func seqNow(t *testing.T, st *store.Store) int64 {
	t.Helper()
	v, err := st.CredDocsSeq()
	if err != nil {
		t.Fatal(err)
	}
	return v
}

// TestCredFastPathOthersRefused (L4): a whole pass whose core refused one
// person's own document still carried everyone else's. Before, any refusal
// kept every ensure off the fast path — each key set's first call after
// every version move translated and asked the core. Now an ensure none of
// whose own documents was refused answers from the pass (no call to the
// core); the person whose document was refused takes the slow path and is
// answered as before (credOwnRefused).
func TestCredFastPathOthersRefused(t *testing.T) {
	h, _, _, _, _ := sessHarness(t)
	front := &coreFront{}
	remoteCoreFront(t, h, front)
	s := h.srv
	ctx := context.Background()
	theirs := credgate.OwnPausedKey("gh:2000", "claude", "theirs")
	if err := s.Store.SetFleetSetting(theirs, "on", time.Now()); err != nil {
		t.Fatal(err)
	}
	front.refuse.Store(theirs)
	refused, err := s.pushPass(ctx)
	if err != nil || len(refused) != 1 || refused["policy "+theirs] == "" {
		t.Fatalf("the pass: %v %v, want %s refused", refused, err, theirs)
	}
	seq := seqNow(t, s.Store)
	if s.credPushed.fullAt(seq, nil) {
		t.Fatal("a pass with a refusal counted as carrying every key")
	}
	calls := front.calls.Load()
	if err := s.credDocsEnsure(ctx, "gh:1005", "mac-d"); err != nil {
		t.Fatalf("an ensure none of whose documents was refused: %v", err)
	}
	if n := front.calls.Load() - calls; n != 0 {
		t.Fatalf("an ensure none of whose documents was refused called the core %d times: the fast path missed", n)
	}
	err = s.credDocsEnsure(ctx, "gh:2000")
	var own *credOwnRefused
	if !errors.As(err, &own) {
		t.Fatalf("the ensure of the person whose document was refused: %v, want credOwnRefused", err)
	}
	// the document goes: the next pass carries everything again
	front.refuse.Store("")
	if refused, err := s.pushPass(ctx); err != nil || len(refused) != 0 {
		t.Fatalf("the pass after: %v %v", refused, err)
	}
	if !s.credPushed.fullAt(seqNow(t, s.Store), nil) {
		t.Fatal("a pass with nothing refused did not carry every key")
	}
}

// TestCredRenewDuringRename (L10): while a machine is renamed its endpoint
// is in two m: documents — the old name's, first by key, not yet rewritten
// (here: one at a version no pass may replace yet). A person whose machine
// allowlist names only the new name renews: the renewal's claims name the
// machine the node is now, as an issue's do, so the core judges by the new
// document. Before, they named none and the core took the old name's —
// «this machine is off» — until a pass rewrote it. Embedded claims are as
// before (no machine).
func TestCredRenewDuringRename(t *testing.T) {
	h, node, _, fleet, _ := sessHarness(t)
	remoteCore(t, h)
	ctx := context.Background()
	if err := h.srv.Store.SetFleetSetting(machineAllowKey("gh:1005"), `["mac-d"]`, time.Now()); err != nil {
		t.Fatal(err)
	}
	issued := sessIssue(t, h, node, fleet, map[string]any{"providers": []string{"claude"}})
	cred, _ := issued["cred"].(string)
	if cred == "" {
		t.Fatalf("issue: %v", issued)
	}
	eps, err := h.srv.Store.ListEndpoints("")
	if err != nil {
		t.Fatal(err)
	}
	var ep *store.Endpoint
	for i := range eps {
		if h.srv.policyMachine(eps[i].ID) == "mac-d" {
			ep = &eps[i]
		}
	}
	if ep == nil {
		t.Fatal("no endpoint joined as mac-d")
	}
	host, user := h.srv.nodeIdentity(ep)
	if cl := h.srv.nodePassClaims(ep, host, user, time.Now()); cl.Machine != "mac-d" || cl.Endpoint != ep.ID {
		t.Fatalf("a renewal's claims: %+v, want the machine mac-d", cl)
	}
	old := credgate.MachinePolicy{Machine: "mac-a-old", Endpoints: []string{ep.ID}}
	if _, err := h.srv.CredRemote.PushPolicy(ctx, credgate.PolicyMachineNS+"mac-a-old", []byte(jsonText(old)), time.Now().Add(30*time.Minute).UnixMicro()); err != nil {
		t.Fatal(err)
	}
	if st, out := sessDo(t, h, http.MethodPost, "/v1/fleet/session-cred/renew", node, "", map[string]any{"cred": cred}); st != 200 {
		t.Fatalf("a renewal while the old name's document still lists the endpoint: %d %v", st, out)
	}
	h.srv.CredRemote = nil
	if cl := h.srv.nodePassClaims(ep, host, user, time.Now()); cl.Machine != "" || cl.Sub != "" || cl.Endpoint != ep.ID {
		t.Fatalf("embedded claims: %+v, want the endpoint alone", cl)
	}
}

// TestCredForgetHungCore (L11): the core hangs on ForgetPass. A write that
// revokes or narrows — here the machine policy through the gate, and a
// ForgetPass of its own — answers within about credForgetWait, not after
// every attempt of the call (~30 s before). The call the core missed is
// recorded in the shared table and asked again until the core takes it;
// another replica's record (or one from before a restart) is asked by this
// replica's retry too, and one older than the core's verify cache is
// dropped unasked.
func TestCredForgetHungCore(t *testing.T) {
	h, _, _, _, _ := sessHarness(t)
	front := &coreFront{}
	remoteCoreFront(t, h, front)
	s := h.srv
	if err := s.CredRemoteInit(); err != nil {
		t.Fatal(err)
	}
	prevCall, prevEvery := credForgetCallTimeout, credForgetRetryEvery
	credForgetCallTimeout, credForgetRetryEvery = 400*time.Millisecond, 100*time.Millisecond
	t.Cleanup(func() { credForgetCallTimeout, credForgetRetryEvery = prevCall, prevEvery })
	logs := captureLogLines(t)
	due := func() map[string]time.Time {
		t.Helper()
		m, err := s.Store.CredForgetDue(time.Time{})
		if err != nil {
			t.Fatal(err)
		}
		return m
	}
	front.forgetHang.Store(true)
	t0 := time.Now()
	s.cred().ForgetPass("")
	if d := time.Since(t0); d > credForgetWait+300*time.Millisecond {
		t.Fatalf("ForgetPass against a hung core held its caller %s", d)
	}
	if _, ok := due()[""]; !ok {
		t.Fatal("the ForgetPass was not recorded before it was sent (a process killed now would lose it)")
	}
	t0 = time.Now()
	if code, out := h.post(t, MachinePolicyPath, map[string]any{"principal": "gh:1005", "allow": []string{"mac-d"}}); code != http.StatusOK {
		t.Fatalf("machine policy: %d %v", code, out)
	}
	if d := time.Since(t0); d > 2*credForgetWait+time.Second {
		t.Fatalf("a revoking write against a hung core's ForgetPass took %s", d)
	}
	for end := time.Now().Add(3 * time.Second); ; time.Sleep(20 * time.Millisecond) {
		if _, ok := due()[""]; ok {
			break
		}
		if time.Now().After(end) {
			t.Fatal("the ForgetPass the core missed was not recorded")
		}
	}
	if logs.count("did not take the ForgetPass of every pass") == 0 {
		t.Fatal("no WARNING for the missed ForgetPass")
	}
	front.forgetHang.Store(false)
	for end := time.Now().Add(3 * time.Second); ; time.Sleep(20 * time.Millisecond) {
		if len(due()) == 0 && front.forgets.Load() > 0 {
			break
		}
		if time.Now().After(end) {
			t.Fatalf("the missed ForgetPass was not asked again once the core answered: record %v, %d taken", due(), front.forgets.Load())
		}
	}
	if logs.count("took the ForgetPass of every pass it had missed") == 0 {
		t.Fatal("no line for the ForgetPass taken late")
	}

	// another replica's record, and one past the core's verify cache
	if err := s.Store.CredForgetMark("fcp_other", time.Now()); err != nil {
		t.Fatal(err)
	}
	if err := s.Store.CredForgetMark("fcp_old", time.Now().Add(-2*credForgetKeep)); err != nil {
		t.Fatal(err)
	}
	n := front.forgets.Load()
	if more := s.credForgetRetry(); more {
		t.Fatal("still pending after the core took it")
	}
	if got := front.forgets.Load() - n; got != 1 {
		t.Fatalf("%d ForgetPass calls for another replica's record and an old one, want 1", got)
	}
	if m := due(); len(m) != 0 {
		t.Fatalf("records left: %v", m)
	}
	// a record past credForgetKeep by this host's clock but not past twice
	// that (another host's clock behind this one's): not sent, not deleted
	// (L-1)
	if err := s.Store.CredForgetMark("fcp_skew", time.Now().Add(-3*credForgetKeep/2)); err != nil {
		t.Fatal(err)
	}
	n = front.forgets.Load()
	s.credForgetRetry()
	if got := front.forgets.Load() - n; got != 0 {
		t.Fatalf("%d ForgetPass calls for a record past the keep", got)
	}
	if m := due(); len(m) != 1 {
		t.Fatalf("records: %v, want the one inside twice the keep left", m)
	}
}

// TestCredBumpLateInsideTheRoad (L1): the late write lands while the hub is
// on its way — after it read what the core holds and before it made that
// final. In the pass: between its look and the floor — the look after the
// floor finds it and puts A back. In the ensure: before its bump — the core
// answers that it no longer holds that text (BumpOther) and the ensure
// pushes A.
func TestCredBumpLateInsideTheRoad(t *testing.T) {
	for road, step := range map[string]string{"pass": "/budgets/floor", "ensure": "/budgets/bump"} {
		t.Run(road, func(t *testing.T) {
			h, _, _, _, _ := sessHarness(t)
			front := &coreFront{}
			core := remoteCoreFront(t, h, front)
			s := h.srv
			const key = "p:gh:1005"
			set := func(v string) {
				t.Helper()
				if err := s.Store.SetFleetSetting(PersonBudgetPrefix+"gh:1005", v, time.Now()); err != nil {
					t.Fatal(err)
				}
			}
			set("5h=1k")
			bumpRoads["pass"](t, s)
			a, _ := core.CredgateBudget(key)
			set("5h=2k")
			docs, err := s.CredPushDocs(time.Now())
			if err != nil {
				t.Fatal(err)
			}
			late, lateV := docs.Budgets[key], seqNow(t, s.Store)
			set("5h=1k")
			var landed atomic.Bool
			front.before.Store(func(path string) {
				if strings.HasSuffix(path, step) && landed.CompareAndSwap(false, true) {
					// another replica's push, read at lateV, lands now
					if _, err := core.PutCredgateBudget(corestore.Doc{Key: key, Body: late, Version: lateV, UpdatedAt: time.Now()}); err != nil {
						t.Errorf("the late push: %v", err)
					}
				}
			})
			bumpRoads[road](t, s)
			if !landed.Load() {
				t.Fatalf("the hub never called %s", step)
			}
			if d, _ := core.CredgateBudget(key); d == nil || d.Body != a.Body {
				t.Fatalf("a late push that landed on the way stayed: %+v", d)
			}
		})
	}
}

// TestCredgateBumpFloorRoutes (L1): the core's two new kinds of route, as
// the hub calls them. A bump answers BumpRaised (the same text: raised, or
// already at the version or above), BumpNewer (another text above the
// version), BumpOther (another text at the version or below, none, a
// tombstone); more than 512 or a version past the
// core's clock is the core's 400 args. A floor never goes down, refuses
// pushes and drops below it (stale) and takes them at it or above; a floor
// past the clock is refused.
func TestCredgateBumpFloorRoutes(t *testing.T) {
	h, _, _, _, _ := sessHarness(t)
	core, _ := remoteCore(t, h)
	r := h.srv.CredRemote
	ctx := context.Background()
	base := time.Now().UnixMicro()
	put := func(k, body string, v int64) {
		t.Helper()
		if _, err := r.PushBudget(ctx, k, []byte(body), v); err != nil {
			t.Fatal(err)
		}
	}
	put("b-old", `{"a":1}`, base)
	put("b-new", `{"a":1}`, base+10)
	put("b-newer", `{"a":2}`, base+10)
	put("b-at", `{"a":2}`, base+5)
	put("b-other", `{"a":2}`, base)
	put("b-gone", `{"a":1}`, base)
	if _, err := r.DropBudget(ctx, "b-gone", base+1); err != nil {
		t.Fatal(err)
	}
	sha := docSHA(`{"a":1}`)
	got, err := r.BudgetBump(ctx, []credgate.DocBump{
		{Key: "b-old", SHA: sha, Version: base + 5},
		{Key: "b-new", SHA: sha, Version: base + 5},
		{Key: "b-newer", SHA: sha, Version: base + 5},
		{Key: "b-at", SHA: sha, Version: base + 5},
		{Key: "b-other", SHA: sha, Version: base + 5},
		{Key: "b-gone", SHA: sha, Version: base + 5},
		{Key: "b-none", SHA: sha, Version: base + 5},
	})
	if err != nil {
		t.Fatal(err)
	}
	// the same text at or above the version is as raised; another text is
	// newer only above it — at it, it is a write no newer than the hub's
	// read (M-F3), and the hub pushes
	want := map[string]int{"b-old": credgate.BumpRaised, "b-new": credgate.BumpRaised, "b-newer": credgate.BumpNewer, "b-at": credgate.BumpOther, "b-other": credgate.BumpOther, "b-gone": credgate.BumpOther, "b-none": credgate.BumpOther}
	for k, w := range want {
		if got[k] != w {
			t.Errorf("bump %s: %d, want %d", k, got[k], w)
		}
	}
	if d, _ := core.CredgateBudget("b-old"); d == nil || d.Version != base+5 || d.Body != `{"a":1}` {
		t.Errorf("raised: %+v", d)
	}
	many := make([]credgate.DocBump, credgate.StampsMaxKeys+1)
	for i := range many {
		many[i] = credgate.DocBump{Key: "k" + strconv.Itoa(i), SHA: sha, Version: base}
	}
	for name, bad := range map[string][]credgate.DocBump{
		"too many":   many,
		"past clock": {{Key: "b-old", SHA: sha, Version: time.Now().Add(2 * time.Hour).UnixMicro()}},
		"no sha":     {{Key: "b-old", Version: base + 6}},
	} {
		if _, err := r.BudgetBump(ctx, bad); !credKeyRefused(err) {
			t.Errorf("bump %s: %v, want the core's 400 args", name, err)
		}
	}

	if f, err := r.BudgetFloor(ctx, base+20); err != nil || f != base+20 {
		t.Fatalf("floor: %d %v", f, err)
	}
	if f, err := r.BudgetFloor(ctx, base+15); err != nil || f != base+20 {
		t.Fatalf("a lower floor: %d %v, want it kept at %d", f, err, base+20)
	}
	if _, err := r.PushBudget(ctx, "b-fresh", []byte(`{"a":3}`), base+19); !errors.Is(err, corestore.ErrStaleDoc) {
		t.Errorf("a push below the floor (a new key): %v, want stale", err)
	}
	if _, err := r.PushBudget(ctx, "b-old", []byte(`{"a":3}`), base+19); !errors.Is(err, corestore.ErrStaleDoc) {
		t.Errorf("a push below the floor: %v, want stale", err)
	}
	if _, err := r.DropBudget(ctx, "b-old", base+19); !errors.Is(err, corestore.ErrStaleDoc) {
		t.Errorf("a drop below the floor: %v, want stale", err)
	}
	if _, err := r.PushBudget(ctx, "b-old", []byte(`{"a":3}`), base+20); err != nil {
		t.Errorf("a push at the floor: %v", err)
	}
	if f, _ := core.CredgateDocFloor("credgate_policies"); f != 0 {
		t.Errorf("the policies' floor moved with the budgets': %d", f)
	}
	if _, err := r.BudgetFloor(ctx, time.Now().Add(2*time.Hour).UnixMicro()); !credKeyRefused(err) {
		t.Errorf("a floor past the clock: %v, want the core's 400 args", err)
	}
}

// TestCredBumpSlowCoreNotDown (L1, #5916 review M1): many documents the core
// holds with the same text at an older version, and a core that hangs on
// the bump and floor routes. The pass is not «the core did not answer» (no
// failure counted, no backoff), an ensure and an issue are not 503: on any
// trouble the floor / bump is skipped and the document trusted as before.
func TestCredBumpSlowCoreNotDown(t *testing.T) {
	h, node, _, fleet, _ := sessHarness(t)
	front := &coreFront{}
	remoteCoreFront(t, h, front)
	s := h.srv
	for i := 0; i < 600; i++ {
		if err := s.Store.SetFleetSetting(credgate.OwnPausedKey("gh:9000", "claude", "a"+strconv.Itoa(i)), "on", time.Now()); err != nil {
			t.Fatal(err)
		}
	}
	bumpRoads["pass"](t, s)
	front.bumpHang.Store(true)
	move := func() {
		t.Helper()
		if err := s.Store.SetFleetSetting(credgate.OwnPausedKey("gh:9001", "claude", "x"), time.Now().String(), time.Now()); err != nil {
			t.Fatal(err)
		}
	}
	move() // every document now holds the same text at an older version
	t0 := time.Now()
	floors0 := front.floors.Load()
	if refused, err := s.pushPass(context.Background()); err != nil || len(refused) > 0 {
		t.Fatalf("a pass against a core hung on the floor: %v %v, want it through", refused, err)
	}
	// each half's floor waits out its own call, nothing more (L-D)
	if d := time.Since(t0); d > 2*credPushTimeout+3*time.Second {
		t.Fatalf("the pass took %s against a core hung on the floor", d.Round(time.Millisecond))
	}
	if front.floors.Load() == floors0 {
		t.Fatal("the pass never asked for the floor — the check below would say nothing")
	}
	if !s.credPushed.needsFloor("policy", seqNow(t, s.Store)) {
		t.Fatal("a floor that hung counted as set")
	}
	move()
	t0 = time.Now()
	if err := s.credDocsEnsure(context.Background(), "gh:1005", "mac-d"); err != nil {
		t.Fatalf("an ensure against a core hung on the bump: %v", err)
	}
	if d := time.Since(t0); d > credEnsureTimeout {
		t.Fatalf("the ensure took %s", d)
	}
	move()
	issued := sessIssue(t, h, node, fleet, map[string]any{"providers": []string{"claude"}})
	if cred, _ := issued["cred"].(string); cred == "" {
		t.Fatalf("an issue against a core hung on the bump: %v", issued)
	}
	if st := s.CredPushState(time.Now()); st.Failures != 0 {
		t.Fatalf("hung bumps / floors counted as failures: %+v", st)
	}
}

// TestCredForgetEmergencyWaits (L11, #5916 review M2): an ordinary revoking
// write waits at most credForgetWait for the core's ForgetPass; the
// emergency stop waits for the core's answer (bounded by the call's clock).
// Embedded both are the core's own ForgetPass.
func TestCredForgetEmergencyWaits(t *testing.T) {
	h, _, _, _, _ := sessHarness(t)
	front := &coreFront{}
	remoteCoreFront(t, h, front)
	s := h.srv
	var landed atomic.Int64
	front.before.Store(func(path string) {
		if strings.HasSuffix(path, "/passes/forget") {
			time.Sleep(credForgetWait + 500*time.Millisecond) // a slow core, not a hung one
			landed.Add(1)
		}
	})
	t0 := time.Now()
	s.cred().ForgetPass("")
	if d := time.Since(t0); d > credForgetWait+300*time.Millisecond || landed.Load() != 0 {
		t.Fatalf("an ordinary ForgetPass: %s, %d landed — want back at about %s, before the core answered", d, landed.Load(), credForgetWait)
	}
	for end := time.Now().Add(3 * time.Second); landed.Load() == 0; time.Sleep(20 * time.Millisecond) {
		if time.Now().After(end) {
			t.Fatal("the slow ForgetPass never landed")
		}
	}
	n := landed.Load()
	s.credForgetSure("")
	if landed.Load() != n+1 {
		t.Fatal("the emergency stop's ForgetPass answered before the core took it")
	}
}
