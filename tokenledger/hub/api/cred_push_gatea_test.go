package api

import (
	"context"
	"errors"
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
// enough — its version is raised to this read's (gw.BumpBudget), so B's push,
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
			bumps := front.bumps.Load()
			tell(t, s)
			d, _ := core.CredgateBudget(key)
			if d == nil || d.Body != a.Body || d.Version <= lateV {
				t.Fatalf("after the hub read A again the core holds %+v, want A above %d", d, lateV)
			}
			if front.bumps.Load() == bumps {
				t.Fatal("no bump: the core's version moved some other way")
			}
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
			if d, _ := core.CredgatePolicy(key); d == nil || d.Version <= lateV {
				t.Fatalf("after the hub read it back the core holds %+v, want it above %d", d, lateV)
			}
			if _, err := s.CredRemote.DropPolicy(context.Background(), key, lateV); !errors.Is(err, corestore.ErrStaleDoc) {
				t.Fatalf("the late drop: %v, want stale", err)
			}
			if d, _ := core.CredgatePolicy(key); d == nil {
				t.Fatal("the late drop took the document off the core")
			}
		})
	}
}

// TestCredBumpOldCore (L1): a core older than the bump routes answers them
// 404 — the hub logs it once and trusts the same text at an older version as
// before (the pass and the ensure go through; nothing pushed again).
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
		bumpRoads["pass"](t, s)
		bumpRoads["ensure"](t, s)
	}
	if front.bumps.Load() == 0 {
		t.Fatal("no bump asked")
	}
	if d, _ := core.CredgateBudget(key); d == nil || before == nil || d.Version != before.Version {
		t.Fatalf("an old core's document moved: %+v → %+v", before, d)
	}
	if n := logs.count("the core has no bump route"); n != 1 {
		t.Fatalf("the old core logged %d times, want once", n)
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
