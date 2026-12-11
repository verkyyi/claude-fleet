package api

import (
	"context"
	"errors"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate/corestore"
)

// #5918's second review: G1 and the lows with it.

// sameVersionPush arms front so the first push of key's budget is beaten by
// another replica's push at the same version v: the ensure's push is refused
// as stale with no floor ahead (a newer read, the ordinary two-replica case).
func sameVersionPush(t *testing.T, front *coreFront, core interface {
	PutCredgateBudget(corestore.Doc) (bool, error)
}, key string, v int64, then func()) *atomic.Bool {
	var landed atomic.Bool
	front.before.Store(func(path string) {
		if strings.HasSuffix(path, "/budgets/put") && landed.CompareAndSwap(false, true) {
			if _, err := core.PutCredgateBudget(corestore.Doc{Key: key, Body: `{"other":1}`, Version: v, UpdatedAt: time.Now()}); err != nil {
				t.Errorf("the other push: %v", err)
			}
			if then != nil {
				then()
			}
		}
	})
	return &landed
}

// TestCredEnsureFloorSlowCore (G1): another replica pushes the same version
// first, so the ensure's push is refused as stale and the floor is to be
// read. The read is weighed against what is left of the caller's wait, not a
// fixed 500 ms:
//
//   - «uniform»: every call takes 600 ms — a healthy core. After the stamps
//     and the push too little is left: the floor is not read and stale is
//     trusted as before M-F1. Before, the read timed out at 500 ms and the
//     ensure answered the core not answering (503).
//   - «slow-floor»: calls take 100 ms, a floor read 700 ms. There is time to
//     read it: it is asked with that time and answers. Before, 503 again.
func TestCredEnsureFloorSlowCore(t *testing.T) {
	for _, tc := range []struct {
		name        string
		call, floor time.Duration
		asked       bool // the floor is read
	}{{"uniform", 600 * time.Millisecond, 0, false}, {"slow-floor", 100 * time.Millisecond, 600 * time.Millisecond, true}} {
		t.Run(tc.name, func(t *testing.T) {
			h, _, _, _, _ := sessHarness(t)
			front := &coreFront{}
			core := remoteCoreFront(t, h, front)
			s := h.srv
			set := func(v string) {
				t.Helper()
				if err := s.Store.SetFleetSetting(PersonBudgetPrefix+"gh:1005", v, time.Now()); err != nil {
					t.Fatal(err)
				}
			}
			set("5h=2k")
			bumpRoads["pass"](t, s)
			bumpRoads["pass"](t, s)
			f0, _ := core.CredgateDocFloor("credgate_budgets")
			set("5h=500")
			landed := sameVersionPush(t, front, core, "p:gh:1005", seqNow(t, s.Store), func() {
				if tc.floor > 0 { // from now on a floor read is slower than the rest
					prev, _ := front.before.Load().(func(string))
					front.before.Store(func(path string) {
						if strings.HasSuffix(path, "/floor") {
							time.Sleep(tc.floor)
						}
						prev(path)
					})
				}
			})
			front.delay.Store(int64(tc.call))
			floors0 := front.floors.Load()
			t0 := time.Now()
			if err := s.credDocsEnsure(context.Background(), "gh:1005"); err != nil {
				t.Fatalf("an ensure whose push was beaten at the same version: %v (after %s)", err, time.Since(t0).Round(time.Millisecond))
			}
			if !landed.Load() {
				t.Fatal("the ensure never pushed")
			}
			if asked := front.floors.Load() > floors0; asked != tc.asked {
				t.Fatalf("floor read: %v, want %v", asked, tc.asked)
			}
			if f, _ := core.CredgateDocFloor("credgate_budgets"); f != f0 {
				t.Fatalf("the ensure moved the floor %d → %d", f0, f)
			}
		})
	}
}

// TestCredEnsureFloorHangsSlowCore (G1, the other side): a core at 100 ms a
// call, time enough to read the floor, and the floor read hangs — that is
// the core not answering (503), as M-F1 left it: G1 does not let the call
// through on what the core kept.
func TestCredEnsureFloorHangsSlowCore(t *testing.T) {
	h, _, _, _, _ := sessHarness(t)
	front := &coreFront{}
	core := remoteCoreFront(t, h, front)
	s := h.srv
	if err := s.Store.SetFleetSetting(PersonBudgetPrefix+"gh:1005", "5h=2k", time.Now()); err != nil {
		t.Fatal(err)
	}
	bumpRoads["pass"](t, s)
	if err := s.Store.SetFleetSetting(PersonBudgetPrefix+"gh:1005", "5h=500", time.Now()); err != nil {
		t.Fatal(err)
	}
	sameVersionPush(t, front, core, "p:gh:1005", seqNow(t, s.Store), func() { front.bumpHang.Store(true) })
	front.delay.Store(int64(100 * time.Millisecond))
	err := s.credDocsEnsure(context.Background(), "gh:1005")
	var down *credDown
	if !errors.As(err, &down) {
		t.Fatalf("an ensure whose floor read hung with time to spare: %v, want the core not answering", err)
	}
}

// TestCredFloorReadWritesNothing (G-a): a floor read (0) answers the floor
// and writes nothing to the core's database — not even the row an upsert
// at 1 would leave; the ensure reads that way. Before, 0 was refused and
// the hub read at 1 through the upsert.
func TestCredFloorReadWritesNothing(t *testing.T) {
	h, _, _, _, _ := sessHarness(t)
	front := &coreFront{}
	core := remoteCoreFront(t, h, front)
	s := h.srv
	rows := func() int {
		t.Helper()
		var n int
		if err := core.DB().QueryRow(`SELECT COUNT(*) FROM credgate_doc_floor`).Scan(&n); err != nil {
			t.Fatal(err)
		}
		return n
	}
	if f, err := s.CredRemote.BudgetFloor(context.Background(), 0); err != nil || f != 0 {
		t.Fatalf("a floor read on a new core: %d %v", f, err)
	}
	if n := rows(); n != 0 {
		t.Fatalf("a floor read wrote %d rows", n)
	}
	if err := s.Store.SetFleetSetting(PersonBudgetPrefix+"gh:1005", "5h=2k", time.Now()); err != nil {
		t.Fatal(err)
	}
	bumpRoads["pass"](t, s)
	if _, err := core.DB().Exec(`DELETE FROM credgate_doc_floor`); err != nil {
		t.Fatal(err)
	}
	if err := s.Store.SetFleetSetting(PersonBudgetPrefix+"gh:1005", "5h=500", time.Now()); err != nil {
		t.Fatal(err)
	}
	floors0 := front.floors.Load()
	sameVersionPush(t, front, core, "p:gh:1005", seqNow(t, s.Store), nil)
	if err := s.credDocsEnsure(context.Background(), "gh:1005"); err != nil {
		t.Fatal(err)
	}
	if front.floors.Load() == floors0 {
		t.Fatal("the ensure never read the floor")
	}
	if n := rows(); n != 0 {
		t.Fatalf("the ensure's floor read wrote %d rows", n)
	}
}

// TestCredPushFloorOtherReplicaQuiet (G-b): a pass reads v; before it
// pushes, another replica's later pass (the counter moved on) sets the floor
// to its own version. This pass is refused, reads the floor above v and reads
// again past it — and does not log a restore: the floor is below the
// database's counter. A floor above the counter (set ahead) still says so.
func TestCredPushFloorOtherReplicaQuiet(t *testing.T) {
	for _, ahead := range []bool{false, true} {
		name := map[bool]string{false: "other-replica", true: "ahead"}[ahead]
		t.Run(name, func(t *testing.T) {
			h, _, _, _, _ := sessHarness(t)
			front := &coreFront{}
			core := remoteCoreFront(t, h, front)
			s := h.srv
			logs := captureLogLines(t)
			if err := s.Store.SetFleetSetting(PersonBudgetPrefix+"gh:1005", "5h=2k", time.Now()); err != nil {
				t.Fatal(err)
			}
			bumpRoads["pass"](t, s)
			bumpRoads["pass"](t, s)
			if err := s.Store.SetFleetSetting(PersonBudgetPrefix+"gh:1005", "5h=500", time.Now()); err != nil {
				t.Fatal(err)
			}
			var once atomic.Bool
			front.before.Store(func(path string) {
				if !strings.HasSuffix(path, "/budgets/put") || !once.CompareAndSwap(false, true) {
					return
				}
				// the other replica: the counter moves on and its pass sets
				// the floor at its own version
				cur, err := s.Store.BumpCredDocsSeq(seqNow(t, s.Store) + 3)
				if err != nil {
					t.Error(err)
					return
				}
				f := cur
				if ahead {
					f = cur + 1000 // ahead of every version the database had
				}
				if _, err := core.SetCredgateDocFloor("credgate_budgets", f); err != nil {
					t.Error(err)
				}
			})
			if _, err := s.pushPass(context.Background()); err != nil {
				t.Fatal(err)
			}
			if !once.Load() {
				t.Fatal("the pass never pushed")
			}
			n := logs.count("a restored database")
			if ahead && n == 0 {
				t.Fatal("a floor ahead of the counter was not logged")
			}
			if !ahead && n != 0 {
				t.Fatalf("another replica's floor logged as a restore %d times", n)
			}
		})
	}
}

// TestCredFloorCappedNotSet (G-c): the core caps a floor at the table's
// highest version + credgate.FloorAhead; a hub whose counter is past that
// (a table nothing was written to for that long) gets back less than v. That is not
// v set: the table still needs its floor at v. Before, the pass recorded v
// and the ensure stopped bumping that table.
func TestCredFloorCappedNotSet(t *testing.T) {
	h, _, _, _, _ := sessHarness(t)
	front := &coreFront{}
	core := remoteCoreFront(t, h, front)
	s := h.srv
	bumpRoads["pass"](t, s)
	// the counter past every document by twice the cap (nothing written for
	// 2^31 versions — still inside the core's clock + 1 h): the next pass
	// carries nothing new and floors both tables
	if _, err := s.Store.DB().Exec(`UPDATE credgate_push_seq SET seq = seq + ? WHERE id = 1`, 2*credgate.FloorAhead); err != nil {
		t.Fatal(err)
	}
	if _, err := s.pushPass(context.Background()); err != nil {
		t.Fatal(err)
	}
	v := seqNow(t, s.Store)
	for _, tc := range []struct{ half, table string }{{"policy", "credgate_policies"}, {"budget", "credgate_budgets"}} {
		top, err := core.CredgateDocTop(tc.table)
		if err != nil {
			t.Fatal(err)
		}
		f, _ := core.CredgateDocFloor(tc.table)
		if top+credgate.FloorAhead >= v {
			continue // this table holds a document near v: its floor is v
		}
		if f >= v {
			t.Fatalf("%s: the core set %d past its cap", tc.half, f)
		}
		if !s.credPushed.needsFloor(tc.half, v) {
			t.Fatalf("%s: a floor capped at %d recorded as set at %d", tc.half, f, v)
		}
		// asked at v: the next pass at the same v does not ask again (#5919
		// review — an empty or capped table cost a floor call and a stamps
		// read every pass)
		n0 := front.floors.Load()
		if _, err := s.pushPass(context.Background()); err != nil {
			t.Fatal(err)
		}
		if n := front.floors.Load() - n0; n != 0 {
			t.Fatalf("%s: a pass at the same version asked the capped floor again (%d calls)", tc.half, n)
		}
		return
	}
	t.Fatal("no table was empty enough to cap its floor")
}

// TestCredCounterBackAfterFailedPass (G-d): a replica whose last pass
// failed (no whole pass carried) still sees its database go back: the
// highest version it read is enough. A tightening after an in-place
// restore reaches the core in the ensure, not through the memory of the
// flight before the restore. And a counter that cannot be read again
// keeps the memory from being used at all.
func TestCredCounterBackAfterFailedPass(t *testing.T) {
	h, _, _, _, _ := sessHarness(t)
	front := &coreFront{}
	core := remoteCoreFront(t, h, front)
	s := h.srv
	const budget = "p:gh:1005"
	if err := s.Store.SetFleetSetting(PersonBudgetPrefix+"gh:1005", "5h=2k", time.Now()); err != nil {
		t.Fatal(err)
	}
	bumpRoads["pass"](t, s)
	bumpRoads["pass"](t, s)
	s.credPushed.mu.Lock()
	s.credPushed.fullOK = false // a pass failed since
	s.credPushed.mu.Unlock()
	if err := s.credDocsEnsure(context.Background(), "gh:1005"); err != nil { // a flight, remembered
		t.Fatal(err)
	}
	if _, err := s.Store.DB().Exec(`UPDATE credgate_push_seq SET seq = seq - 1000 WHERE id = 1`); err != nil {
		t.Fatal(err)
	}
	if err := s.Store.SetFleetSetting(PersonBudgetPrefix+"gh:1005", "5h=500", time.Now()); err != nil {
		t.Fatal(err)
	}
	docs, err := s.CredPushDocs(time.Now())
	if err != nil {
		t.Fatal(err)
	}
	if err := s.credDocsEnsure(context.Background(), "gh:1005"); err != nil {
		t.Fatal(err)
	}
	if d, _ := core.CredgateBudget(budget); d == nil || d.Body != docs.Budgets[budget] {
		t.Fatalf("the lower budget never reached the core after a failed pass and a restore: %+v", d)
	}

	// the counter cannot be read again: the memory is not used
	s.credPushed.noteSeq(1 << 40)
	dead, cancel := context.WithCancel(context.Background())
	cancel()
	if s.credCounterBack(dead, 5) {
		t.Fatal("a counter read that failed let the memory be used")
	}
}

// TestCredEnsureBumpCountsFloorReads (G-e): the bump's estimate counts, for
// each half after it, a floor read beside its stamps. A 530 ms core, a bump
// on the first half and a push on the second: the stamps, the bump, the
// second half's stamps and push already run past 2 s. Without the floor read
// in the estimate the bump went ahead and the ensure ran out of time.
func TestCredEnsureBumpCountsFloorReads(t *testing.T) {
	h, _, _, _, _ := sessHarness(t)
	front := &coreFront{}
	remoteCoreFront(t, h, front)
	s := h.srv
	if err := s.Store.SetFleetSetting(PersonBudgetPrefix+"gh:1005", "5h=2k", time.Now()); err != nil {
		t.Fatal(err)
	}
	if err := s.Store.SetFleetSetting(credgate.OwnPausedKey("gh:1005", "claude", "mine"), "on", time.Now()); err != nil {
		t.Fatal(err)
	}
	bumpRoads["pass"](t, s)
	bumpRoads["pass"](t, s)
	// two writes elsewhere: the person's own policy documents are now two
	// versions behind (bump candidates); then the person's budget changes (a
	// push on the second half)
	for _, k := range []string{"x", "y"} {
		if err := s.Store.SetFleetSetting(credgate.OwnPausedKey("gh:9002", "claude", k), "on", time.Now()); err != nil {
			t.Fatal(err)
		}
	}
	if err := s.Store.SetFleetSetting(PersonBudgetPrefix+"gh:1005", "5h=500", time.Now()); err != nil {
		t.Fatal(err)
	}
	front.delay.Store(int64(530 * time.Millisecond))
	bumps0 := front.bumps.Load()
	t0 := time.Now()
	if err := s.credDocsEnsure(context.Background(), "gh:1005"); err != nil {
		t.Fatalf("an ensure against a 530 ms core with a bump and a push after it: %v (after %s, bumps %d)", err, time.Since(t0).Round(time.Millisecond), front.bumps.Load()-bumps0)
	}
	if front.bumps.Load() != bumps0 {
		t.Fatal("the ensure bumped with no time left for the half after it")
	}
}

// #5919's first review.

// TestCredEnsureNoTimeRestoredFailsClosed (#5919 review 1): the core's
// floors are ahead of the hub's counter — a restored database, here a floor
// set 1000 ahead so that no document the core holds says it — and the
// replica restarted: nothing of the core remembered. The core is slow (600
// ms a call). A new pause is refused by the floor. With no time left to read the floor and no floor this replica
// saw set, the call is not let through on what the core kept: this call
// fails, and it is not the core down (svcDispatch goes on). Before, too
// little time was «stale: trust the core».
func TestCredEnsureNoTimeRestoredFailsClosed(t *testing.T) {
	h, _, _, _, _ := sessHarness(t)
	front := &coreFront{}
	core := remoteCoreFront(t, h, front)
	s := h.srv
	paused := credgate.OwnPausedKey("gh:1005", "claude", "mine")
	if err := s.Store.SetFleetSetting(PersonBudgetPrefix+"gh:1005", "5h=2k", time.Now()); err != nil {
		t.Fatal(err)
	}
	bumpRoads["pass"](t, s)
	bumpRoads["pass"](t, s) // the floors are set at this version
	ahead := seqNow(t, s.Store) + 1000
	if _, err := s.CredRemote.PolicyFloor(context.Background(), ahead); err != nil {
		t.Fatal(err)
	}
	if _, err := s.CredRemote.BudgetFloor(context.Background(), ahead); err != nil {
		t.Fatal(err)
	}
	s.credForgetSeen() // the replica restarted
	if err := s.Store.SetFleetSetting(paused, "on", time.Now()); err != nil {
		t.Fatal(err)
	}
	front.delay.Store(int64(600 * time.Millisecond))
	err := s.credDocsEnsure(context.Background(), "gh:1005")
	if err == nil {
		t.Fatal("a floor ahead of the counter on a restarted replica, no time to read it: let through on what the core kept")
	}
	var down *credDown
	if errors.As(err, &down) {
		t.Fatalf("no time to read the floor counted as the core down: %v", err)
	}
	if d, _ := core.CredgatePolicy(paused); d != nil {
		t.Fatal("the pause landed below the floor")
	}
	// the pass, with its own time, jumps the counter and lands it
	front.delay.Store(0)
	bumpRoads["pass"](t, s)
	if d, _ := core.CredgatePolicy(paused); d == nil {
		t.Fatal("the pass did not land the pause past the floor")
	}
}

// TestCredFloorReadOldCore (#5919 review 2): a core before #5919 refuses a
// floor read at 0 (400 args). The hub reads it at 1 there (once refused,
// from then on), so the ensure still reads the floor and the call goes on;
// the pass too. Before, the ensure failed on the refusal.
func TestCredFloorReadOldCore(t *testing.T) {
	h, _, _, _, _ := sessHarness(t)
	front := &coreFront{}
	core := remoteCoreFront(t, h, front)
	s := h.srv
	logs := captureLogLines(t)
	front.floorZero0.Store(true)
	if err := s.Store.SetFleetSetting(PersonBudgetPrefix+"gh:1005", "5h=2k", time.Now()); err != nil {
		t.Fatal(err)
	}
	bumpRoads["pass"](t, s)
	bumpRoads["pass"](t, s)
	if err := s.Store.SetFleetSetting(PersonBudgetPrefix+"gh:1005", "5h=500", time.Now()); err != nil {
		t.Fatal(err)
	}
	floors0 := front.floors.Load()
	sameVersionPush(t, front, core, "p:gh:1005", seqNow(t, s.Store), nil)
	if err := s.credDocsEnsure(context.Background(), "gh:1005"); err != nil {
		t.Fatalf("an ensure against a core that refuses a floor read at 0: %v", err)
	}
	if front.floors.Load() == floors0 {
		t.Fatal("the ensure never read the floor")
	}
	if n := logs.count("refuses a floor read at 0"); n != 1 {
		t.Fatalf("the old core noted %d times, want once", n)
	}
}

// TestCredEnsureFloorReadKeepsPushes (#5919 review, low): the floor read's
// time leaves room for this half's pushes still to go. A core at 250 ms a
// call, a floor read at 750 ms, four new pauses on the first half (the first
// beaten at the same version): with the three pushes after it kept for, too
// little is left to read the floor — trusted, this replica set it — and the
// ensure answers. Before, it read the floor and the pushes ran past 2 s.
func TestCredEnsureFloorReadKeepsPushes(t *testing.T) {
	h, _, _, _, _ := sessHarness(t)
	front := &coreFront{}
	core := remoteCoreFront(t, h, front)
	s := h.srv
	if err := s.Store.SetFleetSetting(PersonBudgetPrefix+"gh:1005", "5h=2k", time.Now()); err != nil {
		t.Fatal(err)
	}
	bumpRoads["pass"](t, s)
	bumpRoads["pass"](t, s)
	var first string
	for _, a := range []string{"a", "b", "c", "d"} {
		k := credgate.OwnPausedKey("gh:1005", "claude", a)
		if first == "" {
			first = k
		}
		if err := s.Store.SetFleetSetting(k, "on", time.Now()); err != nil {
			t.Fatal(err)
		}
	}
	v := seqNow(t, s.Store)
	var landed atomic.Bool
	front.before.Store(func(path string) {
		if strings.HasSuffix(path, "/floor") {
			time.Sleep(500 * time.Millisecond)
		}
		if strings.Contains(path, "polic") && strings.HasSuffix(path, "/put") && landed.CompareAndSwap(false, true) {
			if _, err := core.PutCredgatePolicy(corestore.Doc{Key: first, Body: `{"other":1}`, Version: v, UpdatedAt: time.Now()}); err != nil {
				t.Errorf("the other push: %v", err)
			}
		}
	})
	front.delay.Store(int64(250 * time.Millisecond))
	t0 := time.Now()
	if err := s.credDocsEnsure(context.Background(), "gh:1005"); err != nil {
		t.Fatalf("an ensure with three pushes after a stale one: %v (after %s)", err, time.Since(t0).Round(time.Millisecond))
	}
	if !landed.Load() {
		t.Fatal("the ensure never pushed a pause")
	}
}
