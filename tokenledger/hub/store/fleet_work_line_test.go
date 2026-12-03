package store

import (
	"testing"
	"time"
)

// claude-fleet#5795: a person's working-slot line.
func TestWorkLine(t *testing.T) {
	s := newStore(t)
	now := time.Unix(1_800_000_000, 0)
	ask := func(ref string, limit, working int, at time.Time) WorkTicket {
		t.Helper()
		tk, err := s.AdmitWork("ann", ref, "worker_start", ref, limit, working, at)
		if err != nil {
			t.Fatal(err)
		}
		return tk
	}
	// Room: let in, and the admission is reserved.
	if tk := ask("a", 2, 1, now); !tk.Admitted || tk.Reserved != 1 {
		t.Fatalf("a: %+v", tk)
	}
	// The reservation counts: 1 working + 1 reserved = 2 = limit.
	if tk := ask("b", 2, 1, now); tk.Admitted || tk.Position != 1 || tk.Waiting != 1 {
		t.Fatalf("b over the reservation: %+v", tk)
	}
	// Asked again: still admitted, nothing new reserved.
	if tk := ask("a", 2, 2, now.Add(time.Second)); !tk.Admitted {
		t.Fatalf("a again: %+v", tk)
	}
	if tk := ask("c", 2, 2, now.Add(2*time.Second)); tk.Admitted || tk.Position != 2 {
		t.Fatalf("c behind b: %+v", tk)
	}
	// A slot frees after the reservation lapses: first in line wins, not the asker.
	later := now.Add(WorkLineReserve + 5*time.Second)
	if tk := ask("c", 2, 1, later); tk.Admitted || tk.Position != 2 {
		t.Fatalf("c jumped b: %+v", tk)
	}
	if tk := ask("b", 2, 1, later); !tk.Admitted {
		t.Fatalf("b at the head with room: %+v", tk)
	}
	// Another person's line is their own.
	if tk, err := s.AdmitWork("bob", "x", "", "", 1, 0, later); err != nil || !tk.Admitted {
		t.Fatalf("bob: %+v %v", tk, err)
	}
	// A waiter who gives up stops holding the line.
	if tk := ask("d", 2, 2, later); tk.Admitted || tk.Position != 2 {
		t.Fatalf("d behind c: %+v", tk)
	}
	gone := later.Add(WorkLineStale + time.Second)
	if _, err := s.AdmitWork("ann", "d", "", "", 2, 1, gone); err != nil {
		t.Fatal(err)
	}
	// c's ticket went stale (not asked since `later`), so d is first now.
	lines, err := s.WorkLine(gone)
	if err != nil {
		t.Fatal(err)
	}
	for _, l := range lines {
		if l.Ref == "c" {
			t.Fatalf("stale ticket still listed: %+v", l)
		}
	}
	if _, err := s.AdmitWork("", "x", "", "", 1, 0, now); err == nil {
		t.Fatal("empty principal accepted")
	}
}
