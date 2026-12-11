package api

import (
	"context"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate/corestore"
)

// #5916's second review: M-F1, M-F2, M-F3 and the lows with them.

// TestCredCounterBackTighteningLands (M-F1): the hub's version counter goes
// back N — its database restored from a backup — while the core keeps the
// floor and the documents of the later passes. A tightening (a pause the
// core never held, a lower budget) reaches the core in one pass or one
// ensure: the hub learns the floor / the version the core holds and jumps
// its counter past it. Before, a pass moved one version a try and gave up
// («kept holding newer»), and an ensure read the floor's refusal as «the core
// holds a newer read» and let the call through on the old documents.
//
// Two ways there: «restore» (the counter 1000 back: the core's documents and
// floor are both ahead) and «floor» (a caller with policy:write set both
// tables' floors 1000 above the hub's counter; no document is ahead — only
// the floor says why a push is refused) and «doc» (a caller pushed the
// person's budget 1000 ahead, with a looser text; no floor is ahead).
func TestCredCounterBackTighteningLands(t *testing.T) {
	for _, tc := range []struct{ how, road string }{{"restore", "pass"}, {"restore", "ensure"}, {"floor", "pass"}, {"floor", "ensure"}, {"doc", "pass"}, {"doc", "ensure"}} {
		how, road := tc.how, tc.road
		t.Run(how+"/"+road, func(t *testing.T) {
			h, _, _, _, _ := sessHarness(t)
			front := &coreFront{}
			core := remoteCoreFront(t, h, front)
			s := h.srv
			const budget = "p:gh:1005"
			paused := credgate.OwnPausedKey("gh:1005", "claude", "mine")
			if err := s.Store.SetFleetSetting(PersonBudgetPrefix+"gh:1005", "5h=2k", time.Now()); err != nil {
				t.Fatal(err)
			}
			bumpRoads["pass"](t, s)
			bumpRoads["pass"](t, s) // the floor is set at this version
			if f, _ := core.CredgateDocFloor("credgate_policies"); f == 0 {
				t.Fatal("no floor on the core")
			}
			before := seqNow(t, s.Store)
			switch how {
			case "restore": // the counter 1000 back
				if _, err := s.Store.DB().Exec(`UPDATE credgate_push_seq SET seq = seq - 1000 WHERE id = 1`); err != nil {
					t.Fatal(err)
				}
			case "floor": // the floors 1000 ahead, through the route
				before += 1000
				if f, err := s.CredRemote.PolicyFloor(context.Background(), before); err != nil || f != before {
					t.Fatalf("policy floor: %d %v", f, err)
				}
				if f, err := s.CredRemote.BudgetFloor(context.Background(), before); err != nil || f != before {
					t.Fatalf("budget floor: %d %v", f, err)
				}
			case "doc":
				before += 1000
				if _, err := s.CredRemote.PushBudget(context.Background(), budget, []byte(strings.Replace(mustBudget(t, core, budget), "2000", "9000", 1)), before); err != nil {
					t.Fatal(err)
				}
			}
			if road == "ensure" {
				s.credForgetSeen() // a restored hub starts again: it remembers nothing
			}
			if err := s.Store.SetFleetSetting(PersonBudgetPrefix+"gh:1005", "5h=500", time.Now()); err != nil {
				t.Fatal(err)
			}
			if err := s.Store.SetFleetSetting(paused, "on", time.Now()); err != nil {
				t.Fatal(err)
			}
			docs, err := s.CredPushDocs(time.Now())
			if err != nil {
				t.Fatal(err)
			}
			if seqNow(t, s.Store) >= before {
				t.Fatal("the counter did not go back")
			}
			bumpRoads[road](t, s)
			if d, _ := core.CredgatePolicy(paused); d == nil {
				t.Fatalf("%s: the pause never reached the core (floor %v)", road, floorOf(core))
			}
			if d, _ := core.CredgateBudget(budget); d == nil || d.Body != docs.Budgets[budget] {
				t.Fatalf("%s: the lower budget never reached the core: %+v", road, d)
			}
			if v := seqNow(t, s.Store); v <= before {
				t.Fatalf("the counter is at %d, still below the %d the core saw", v, before)
			}
		})
	}
}

func mustBudget(t *testing.T, core interface {
	CredgateBudget(string) (*corestore.Doc, error)
}, key string) string {
	t.Helper()
	d, err := core.CredgateBudget(key)
	if err != nil || d == nil || !strings.Contains(d.Body, "2000") {
		t.Fatalf("budget %s: %+v %v", key, d, err)
	}
	return d.Body
}

func floorOf(core interface {
	CredgateDocFloor(string) (int64, error)
}) int64 {
	f, _ := core.CredgateDocFloor("credgate_policies")
	return f
}

// TestCredEnsureBumpSlowCoreUniform (M-F2): every call to the core takes
// 600 ms. An ensure that needs a stamps read and a push on one half and a
// stamps read on the other (about 1.8 s — through on master) and would also
// bump a same-text document does not spend the rest of the caller's 2 s on
// the bump: it skips it (the document trusted as before) and answers.
func TestCredEnsureBumpSlowCoreUniform(t *testing.T) {
	h, _, _, _, _ := sessHarness(t)
	front := &coreFront{}
	remoteCoreFront(t, h, front)
	s := h.srv
	if err := s.Store.SetFleetSetting(PersonBudgetPrefix+"gh:1005", "5h=2k", time.Now()); err != nil {
		t.Fatal(err)
	}
	bumpRoads["pass"](t, s)
	bumpRoads["pass"](t, s)
	// the budget now holds the same text at an older version (a bump
	// candidate), and the person's pause is new (a push)
	if err := s.Store.SetFleetSetting(credgate.OwnPausedKey("gh:1005", "claude", "mine"), "on", time.Now()); err != nil {
		t.Fatal(err)
	}
	if err := s.Store.SetFleetSetting(credgate.OwnPausedKey("gh:9002", "claude", "x"), "on", time.Now()); err != nil {
		t.Fatal(err)
	}
	front.delay.Store(int64(600 * time.Millisecond))
	bumps0 := front.bumps.Load()
	t0 := time.Now()
	if err := s.credDocsEnsure(context.Background(), "gh:1005"); err != nil {
		t.Fatalf("an ensure against a uniformly slow core: %v (after %s)", err, time.Since(t0).Round(time.Millisecond))
	}
	if d := time.Since(t0); d > credEnsureTimeout {
		t.Fatalf("the ensure took %s", d)
	}
	if front.bumps.Load() != bumps0 {
		t.Fatal("the ensure bumped with no time left for it")
	}
}

// TestCredBumpSameVersionPushWins (M-F3): two replicas read the same version
// v around one write (its commit and the counter's +1 are two statements).
// One read before the commit: the core holds its text, an older version, and
// its ensure raises it. The other read after: it pushes the tighter text at
// v. The bump goes to v-1, so that push lands — at v it was refused as stale
// and the tightening waited for the next pass.
func TestCredBumpSameVersionPushWins(t *testing.T) {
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
	set("5h=2k")
	bumpRoads["pass"](t, s)
	a, _ := core.CredgateBudget(key)
	set("5h=500")
	docs, err := s.CredPushDocs(time.Now())
	if err != nil {
		t.Fatal(err)
	}
	tight := docs.Budgets[key]
	set("5h=2k") // the ensure's replica reads A again, at v
	v := seqNow(t, s.Store)
	if err := s.credDocsEnsure(context.Background(), "gh:1005"); err != nil {
		t.Fatal(err)
	}
	if d, _ := core.CredgateBudget(key); d == nil || d.Body != a.Body || d.Version != v-1 {
		t.Fatalf("after the ensure the core holds %+v, want A at %d", d, v-1)
	}
	// the other replica, which read the tighter text at the same v
	if _, err := s.CredRemote.PushBudget(context.Background(), key, []byte(tight), v); err != nil {
		t.Fatalf("a push read at the ensure's own version: %v, want it taken", err)
	}
	if d, _ := core.CredgateBudget(key); d == nil || d.Body != tight {
		t.Fatalf("the core holds %+v, want the tighter text", d)
	}
}

// TestCredgateFloorNearTheTable (M-F1): the floor route sets a floor no more
// than credgate.FloorAhead above the highest version the table holds — a
// caller asking for «now» on a table of counter versions gets that much, and
// the answer says so; a floor already higher is answered as it is.
func TestCredgateFloorNearTheTable(t *testing.T) {
	h, _, _, _, _ := sessHarness(t)
	core, _ := remoteCore(t, h)
	r := h.srv.CredRemote
	ctx := context.Background()
	base := int64(1_000_000)
	if _, err := r.PushPolicy(ctx, "pol-a", []byte(`{"a":1}`), base); err != nil {
		t.Fatal(err)
	}
	now := time.Now().UnixMicro()
	f, err := r.PolicyFloor(ctx, now)
	if err != nil || f != base+credgate.FloorAhead {
		t.Fatalf("a floor at «now» over a table at %d: %d %v, want %d", base, f, err, base+credgate.FloorAhead)
	}
	if got, _ := core.CredgateDocFloor("credgate_policies"); got != base+credgate.FloorAhead {
		t.Fatalf("the floor stored is %d", got)
	}
	if f, err := r.PolicyFloor(ctx, base+5); err != nil || f != base+credgate.FloorAhead {
		t.Fatalf("a lower floor: %d %v, want the higher one answered", f, err)
	}
	if f, err := r.BudgetFloor(ctx, now); err != nil || f != credgate.FloorAhead {
		t.Fatalf("a floor on an empty table: %d %v, want %d", f, err, credgate.FloorAhead)
	}
}

// TestCredEmergencyStopLocalFirst (L-B, M2): person_stop against a core that
// takes 1.5 s to forget. The stop setting is written before the core
// answers (the local stop goes beside the core's ForgetPass), and the answer
// waits for the core; against a hung core it answers once the call gives up,
// saying core_forget: unconfirmed.
func TestCredEmergencyStopLocalFirst(t *testing.T) {
	h, _, _, _, _ := sessHarness(t)
	front := &coreFront{}
	remoteCoreFront(t, h, front)
	s := h.srv
	const pid = "gh:1005"
	var stoppedFirst, landed atomic.Bool
	front.before.Store(func(path string) {
		if strings.HasSuffix(path, "/passes/forget") {
			time.Sleep(500 * time.Millisecond)
			if m, _ := s.Store.FleetSettingsNow(); m[PersonStopPrefix+pid] != "" {
				stoppedFirst.Store(true)
			}
			time.Sleep(credForgetWait)
			landed.Store(true)
		}
	})
	run := &emergencyRun{}
	if err := s.emPersonStop(context.Background(), "gh:1", pid, "test", run, time.Now()); err != nil {
		t.Fatal(err)
	}
	if !landed.Load() {
		t.Fatal("person_stop answered before the core forgot")
	}
	if !stoppedFirst.Load() {
		t.Fatal("the stop setting waited for the core's ForgetPass")
	}
	if run.CoreForget != "" {
		t.Fatalf("core_forget %q with the core's answer in", run.CoreForget)
	}

	old := credForgetCallTimeout
	credForgetCallTimeout = 300 * time.Millisecond
	t.Cleanup(func() { credForgetCallTimeout = old })
	front.before.Store(func(string) {})
	front.forgetHang.Store(true)
	run = &emergencyRun{}
	const other = "gh:1006"
	t0 := time.Now()
	if err := s.emPersonStop(context.Background(), "gh:1", other, "test", run, time.Now()); err != nil {
		t.Fatal(err)
	}
	if d := time.Since(t0); d > credForgetCallTimeout+time.Second+500*time.Millisecond {
		t.Fatalf("person_stop against a hung core took %s", d)
	}
	if run.CoreForget != "unconfirmed" {
		t.Fatalf("core_forget %q against a hung core, want unconfirmed", run.CoreForget)
	}
	if m, _ := s.Store.FleetSettingsNow(); m[PersonStopPrefix+other] == "" {
		t.Fatal("the stop setting was not written")
	}
}
