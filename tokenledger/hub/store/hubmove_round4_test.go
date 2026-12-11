package store

import (
	"context"
	"errors"
	"strings"
	"sync"
	"testing"
	"time"
)

// TestHubMoveOthersLiveOnMachines: a person NOT named with live records bound
// to a machine moved — an open task record, an open ID, a schedule — is listed
// and refused (the machine leaves the source; nothing would run them): nothing
// written. Ended ones and ones on a machine not moved say nothing.
func TestHubMoveOthersLiveOnMachines(t *testing.T) {
	r := newHubMoveRig(t)
	hmTask(t, r.src, 20, "tok20", hmCarol, "", 1, r.now)
	hmExec(t, r.src, `UPDATE fleet_tasks SET execution_endpoint = 'ep_src_a' WHERE id = 20`)
	hmTask(t, r.src, 21, "tok21", hmCarol, "succeeded", 1, r.now) // ended
	hmExec(t, r.src, `UPDATE fleet_tasks SET execution_endpoint = 'ep_src_a', state = 'succeeded' WHERE id = 21`)
	hmID(t, r.src, "id-c", hmCarol, "CARO", "ep_src_b", 1, r.now)
	hmID(t, r.src, "id-c2", hmCarol, "CARP", "ep_src_b", 1, r.now) // closed
	hmExec(t, r.src, `UPDATE fleet_ids SET closed_at = 5 WHERE id = 'id-c2'`)
	hmSchedule(t, r.src, "s-c", hmCarol, "ep_src_a", "mac-a", "carol", 1, r.now)
	hmSchedule(t, r.src, "s-c2", hmCarol, "ep_src_a", "mac-a", "carol", 1, r.now) // deleted
	hmExec(t, r.src, `UPDATE fleet_schedules SET deleted = 1 WHERE id = 's-c2'`)
	// on a machine not moved: not this move's
	hmEP(t, r.src, "ep_pod", "pod-x", "podu", r.now, false)
	hmID(t, r.src, "id-cp", hmCarol, "CARQ", "ep_pod", 1, r.now)

	for _, dry := range []bool{true, false} {
		before := hmDump(t, r.dst)
		rep, out := r.move(t, HubMoveOptions{DryRun: dry})
		if rep.OK() || !strings.Contains(out, "REFUSED") || !strings.Contains(out, "3 live record(s) of people not named") {
			t.Fatalf("dry=%v: want a refusal:\n%s", dry, out)
		}
		for _, want := range []string{"task T20 (gh:9) on ep_src_a (mac-a/alice)", "ID CARO (gh:9) on ep_src_b (mac-b/bob)",
			"schedule s-c (gh:9) on ep_src_a (mac-a/alice)", "--principal"} {
			if !strings.Contains(out, want) {
				t.Fatalf("dry=%v: %q not listed:\n%s", dry, want, out)
			}
		}
		for _, not := range []string{"T21", "CARP", "s-c2", "CARQ"} {
			if strings.Contains(out, not+" (gh:9)") {
				t.Fatalf("dry=%v: %s is not live / not on a machine moved, yet listed:\n%s", dry, not, out)
			}
		}
		if hmDump(t, r.dst) != before {
			t.Fatalf("dry=%v: a refusal wrote", dry)
		}
	}
	// settled on the source: the move goes through
	hmExec(t, r.src, `UPDATE fleet_tasks SET outcome = 'cancelled', state = 'cancelled' WHERE id = 20`)
	hmExec(t, r.src, `UPDATE fleet_ids SET closed_at = 9 WHERE id = 'id-c'`)
	hmExec(t, r.src, `UPDATE fleet_schedules SET deleted = 1 WHERE id = 's-c'`)
	if rep, out := r.move(t, HubMoveOptions{}); !rep.OK() || rep.Residual != 0 {
		t.Fatalf("settled:\n%s", out)
	}
}

// TestHubMoveTargetReopensRecord: the target's T2 is another record, closed
// (state) when the plan renumbers it; the target reopens it (state only, the
// outcome still empty) before the lock — "open" rests on the state too, so the
// lock's check refuses, nothing written; run again it is refused as open.
func TestHubMoveTargetReopensRecord(t *testing.T) {
	r := newHubMoveRig(t)
	hmExec(t, r.dst, `UPDATE fleet_tasks SET outcome = '', state = 'closed' WHERE id = 2`)
	var mid string
	rep, out := r.move(t, HubMoveOptions{afterPlan: func() {
		hmExec(t, r.dst, `UPDATE fleet_tasks SET state = 'accepted' WHERE id = 2`)
		mid = hmDump(t, r.dst)
	}})
	if rep.OK() || !strings.Contains(out, "changed since the plan") {
		t.Fatalf("want: changed since the plan\n%s", out)
	}
	if hmDump(t, r.dst) != mid {
		t.Fatal("a stale plan wrote")
	}
	if rep, out := r.move(t, HubMoveOptions{}); rep.OK() || !strings.Contains(out, "still open") {
		t.Fatalf("run again: want the open record refused\n%s", out)
	}
}

// TestHubMoveLockBudgetIsTotal: the tables are taken in the order given, each
// waiting only what is left of ONE budget; spent ⇒ errHubMoveLock, the tables
// after never asked.
func TestHubMoveLockBudgetIsTotal(t *testing.T) {
	clock := time.Unix(0, 0)
	now := func() time.Time { return clock }
	var asked []string
	var waits []time.Duration
	// a: had after 4s · b: had after 5s · c: not had (waits all it is given) · d: never asked
	took := map[string]time.Duration{"a": 4 * time.Second, "b": 5 * time.Second, "c": time.Hour, "d": 0}
	lock := func(n string, wait time.Duration) error {
		asked, waits = append(asked, n), append(waits, wait)
		if took[n] > wait {
			clock = clock.Add(wait)
			return errHubMoveLock
		}
		clock = clock.Add(took[n])
		return nil
	}
	err := hmLockInOrder([]string{"a", "b", "c", "d"}, 10*time.Second, now, lock)
	if !errors.Is(err, errHubMoveLock) {
		t.Fatalf("err = %v", err)
	}
	if strings.Join(asked, ",") != "a,b,c" {
		t.Fatalf("asked %v", asked)
	}
	if waits[0] != 10*time.Second || waits[1] != 6*time.Second || waits[2] != time.Second {
		t.Fatalf("waits %v: each table must wait only what is left", waits)
	}
	if clock.Sub(time.Unix(0, 0)) != 10*time.Second {
		t.Fatalf("waited %s in all, budget 10s", clock.Sub(time.Unix(0, 0)))
	}
	// the budget spent exactly at a table's turn: not asked at all
	clock, asked, waits = time.Unix(0, 0), nil, nil
	took = map[string]time.Duration{"a": 10 * time.Second, "b": 0}
	if err := hmLockInOrder([]string{"a", "b"}, 10*time.Second, now, lock); !errors.Is(err, errHubMoveLock) || len(asked) != 1 {
		t.Fatalf("err %v, asked %v", err, asked)
	}
	// all had in time
	clock, asked = time.Unix(0, 0), nil
	took = map[string]time.Duration{"a": time.Second, "b": time.Second}
	if err := hmLockInOrder([]string{"a", "b"}, 10*time.Second, now, lock); err != nil || len(asked) != 2 {
		t.Fatalf("err %v, asked %v", err, asked)
	}
}

// TestHubMoveLockTotalPG (Postgres): one table held a while, then let go,
// another held on — the move gives up after ONE budget in all (not a budget
// per table), with nothing written and the busy hub said.
func TestHubMoveLockTotalPG(t *testing.T) {
	r := newHubMoveRig(t)
	if !r.dst.d.pg() {
		t.Skip("table locks: Postgres (CCQUOTA_DB_URL)")
	}
	before := hmDump(t, r.dst)
	ctx := context.Background()
	hold := func(table string) func() {
		live, err := OpenMoveEnd(r.dstPath, MoveTargetExisting)
		if err != nil {
			t.Fatal(err)
		}
		tx, err := live.write.BeginTx(ctx, nil)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := tx.ExecContext(ctx, `LOCK TABLE `+table+` IN ROW EXCLUSIVE MODE`); err != nil {
			t.Fatal(err)
		}
		var once sync.Once
		return func() { once.Do(func() { tx.Rollback(); live.Close() }) }
	}
	letGoFirst := hold("fleet_tasks") // first in the order
	defer letGoFirst()
	letGoLast := hold("fleet_settings")
	defer letGoLast()
	go func() { time.Sleep(800 * time.Millisecond); letGoFirst() }()
	var t0 time.Time
	rep, out := r.move(t, HubMoveOptions{LockTimeout: time.Second, afterPlan: func() { t0 = time.Now() }})
	took := time.Since(t0)
	if rep.OK() || !strings.Contains(out, "the target hub is busy") || !strings.Contains(out, "run it again later") {
		t.Fatalf("want: the hub is busy\n%s", out)
	}
	// from the lock's start: one budget is ~1s; a budget per table would be ≥ 1.8s of waits
	if took > 1700*time.Millisecond {
		t.Fatalf("waited %s: the budget is not one for all the tables", took)
	}
	letGoLast()
	if hmDump(t, r.dst) != before {
		t.Fatal("a move that had no lock wrote")
	}
}
