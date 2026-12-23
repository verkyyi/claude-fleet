package store

import (
	"sync"
	"testing"
	"time"
)

func TestNativeHandoffSelectOnlyOne(t *testing.T) {
	s := newStore(t)
	if err := s.EnsureNodes(); err != nil {
		t.Fatal(err)
	}
	first, second := "12345678-4321-4321-8321-123456789012", "12345678-4321-4321-8321-123456789013"
	if s.SelectNativeHandoff("off", time.Now()) == nil {
		t.Fatal("only a Fleet ID can be selected")
	}
	for _, start := range []string{"", "off"} {
		if err := s.SetFleetSetting(NativeHandoffKey, start, time.Now()); err != nil {
			t.Fatal(err)
		}
		ch := make(chan error, 2)
		for _, id := range []string{first, second} {
			go func() { ch <- s.SelectNativeHandoff(id, time.Now()) }()
		}
		a, b := <-ch, <-ch
		if a != nil {
			a, b = b, a
		}
		if a != nil || b != ErrHandoffChanged {
			t.Fatalf("expected one winner, got %v and %v", a, b)
		}
		m, err := s.FleetSettings()
		if candidate := m[NativeHandoffKey]; err != nil || (candidate != first && candidate != second) {
			t.Fatalf("selection not visible: %s %v", candidate, err)
		}
	}
}

func TestNativeHandoffSingleOwnerAndRun(t *testing.T) {
	s := newStore(t)
	if err := s.EnsureNodes(); err != nil {
		t.Fatal(err)
	}
	now := time.Unix(1800000000, 0)
	a := NativeHandoff{Provider: "codex", Owner: "person", Endpoint: "assigned-node", Task: "T1", Attempt: "a", Generation: 1,
		Worker: "w", Workspace: "/workspace/project", Native: "12345678-4321-4321-8321-123456789012", Run: "12345678-4321-4321-8321-123456789013", Seq: 2}
	if err := s.RequestNativeHandoff(a, now); err != nil {
		t.Fatal(err)
	}
	if err := s.AdvanceNativeHandoff(a, "admitting", now); err == nil {
		t.Fatal("no approval")
	}
	for _, change := range []func(*NativeHandoff){
		func(b *NativeHandoff) { b.Provider = "claude" }, func(b *NativeHandoff) { b.Owner = "x" }, func(b *NativeHandoff) { b.Native = b.Run },
		func(b *NativeHandoff) { b.Run = b.Native }, func(b *NativeHandoff) { b.Generation++ }, func(b *NativeHandoff) { b.Seq++ },
		func(b *NativeHandoff) { b.Workspace = "/other" }, func(b *NativeHandoff) { b.Worker = "x" }, func(b *NativeHandoff) { b.Attempt = "x" }, func(b *NativeHandoff) { b.Endpoint = "x" },
	} {
		b := a
		change(&b)
		if s.AdvanceNativeHandoff(b, "approved", now) == nil {
			t.Fatal("accepted changed approval")
		}
	}
	if err := s.AdvanceNativeHandoff(a, "approved", now); err != nil {
		t.Fatal(err)
	}
	if err := s.AdvanceNativeHandoff(a, "admitting", now.Add(2*time.Minute)); err == nil {
		t.Fatal("late claim")
	}
	var wg sync.WaitGroup
	results := make(chan error, 2)
	for range 2 {
		wg.Add(1)
		go func() { defer wg.Done(); results <- s.AdvanceNativeHandoff(a, "admitting", now) }()
	}
	wg.Wait()
	ok := 0
	for range 2 {
		if <-results == nil {
			ok++
		}
	}
	if ok != 1 {
		t.Fatalf("want one process, got %d", ok)
	}
	other := a
	other.Run = other.Native
	if s.RequestNativeHandoff(other, now.Add(time.Hour)) == nil {
		t.Fatal("expiry is not an exit")
	}
	if s.AdvanceNativeHandoff(a, "released", now) == nil {
		t.Fatal("not yet started")
	}
	deadline := now.Add(5 * time.Minute)
	if s.ClaimNativeHandoff(a, "", deadline, now) == nil {
		t.Fatal("missing execution reference")
	}
	if s.ClaimNativeHandoff(a, "fixture", now, now) == nil {
		t.Fatal("accepted expired execution")
	}
	if err := s.ClaimNativeHandoff(a, "fixture", deadline, now); err != nil {
		t.Fatal(err)
	}
	if state, end, err := s.NativeHandoffState(a); err != nil || state != "claimed" || end != deadline.Unix() {
		t.Fatal("execution deadline differs from the issued deadline")
	}
	if s.AdvanceNativeHandoff(a, "released", now.Add(time.Hour)) == nil {
		t.Fatal("expiry is not revocation")
	}
	if s.NoteNativeRevocation(a.Owner, a.Endpoint, a.Worker, "other") == nil ||
		s.NoteNativeRevocation(a.Owner, "other", a.Worker, "fixture") == nil ||
		s.NoteNativeRevocation("other", a.Endpoint, a.Worker, "fixture") == nil ||
		s.NoteNativeRevocation(a.Owner, a.Endpoint, "other", "fixture") == nil {
		t.Fatal("unrelated exit notice")
	}
	if s.AdvanceNativeHandoff(a, "released", now.Add(time.Hour)) == nil {
		t.Fatal("unrelated notice satisfied exit")
	}
	if err := s.NoteNativeRevocation(a.Owner, a.Endpoint, a.Worker, "fixture"); err != nil {
		t.Fatal(err)
	}
	if err := s.AdvanceNativeHandoff(a, "released", now.Add(time.Hour)); err != nil {
		t.Fatal(err)
	}
	if _, end, err := s.NativeUsageWindow(a, now.Add(time.Hour)); err != nil || !end.Equal(deadline) {
		t.Fatal("late exit enlarged the usage window")
	}
	if s.RequestNativeHandoff(a, now.Add(time.Hour)) == nil {
		t.Fatal("accepted stale request")
	}
	if err := s.RequestNativeHandoff(other, now.Add(time.Hour)); err != nil {
		t.Fatal(err)
	}
	if state, _, err := s.NativeHandoffState(other); err != nil || state != "requested" {
		t.Fatalf("%q: %v", state, err)
	}
}

func TestNativeClaudeClaimOneOwnerAndRelease(t *testing.T) {
	st := newStore(t)
	if err := st.EnsureNodes(); err != nil {
		t.Fatal(err)
	}
	now := time.Unix(1800000000, 0)
	fid := "12345678-4321-4321-8321-123456789001"
	a := NativeHandoff{Provider: "claude", Owner: "person", Endpoint: "mini", Task: "T1", Attempt: "a", Generation: 1, Seq: 2,
		Worker: "fleet/" + fid, Workspace: "/project", Native: "12345678-4321-4321-8321-123456789012", Run: "12345678-4321-4321-8321-123456789013"}
	if err := st.SelectNativeClaudeHandoff(fid, now); err != nil {
		t.Fatal(err)
	}
	if err := st.RequestNativeHandoff(a, now); err != nil {
		t.Fatal(err)
	}
	if err := st.AdvanceNativeHandoff(a, "approved", now); err != nil {
		t.Fatal(err)
	}
	if st.AdvanceNativeHandoff(a, "admitting", now) == nil {
		t.Fatal("crossed into Codex")
	}
	until := now.Add(time.Hour)
	b := a
	b.Generation++
	if st.ClaimClaudeExecution(b, now, until) == nil || st.ClaimClaudeExecution(a, now.Add(3*time.Minute), until) == nil || st.ClaimClaudeExecution(a, now, now.Add(5*time.Hour)) == nil {
		t.Fatal("accepted stale or unbounded request")
	}
	ch := make(chan error, 2)
	for n := 0; n < 2; n++ {
		go func() { ch <- st.ClaimClaudeExecution(a, now, until) }()
	}
	first, second := <-ch, <-ch
	if (first == nil) == (second == nil) {
		t.Fatalf("expected one winner, got %v %v", first, second)
	}
	b = a
	b.Run = "12345678-4321-4321-8321-123456789014"
	if st.RequestNativeHandoff(b, until.Add(time.Minute)) == nil {
		t.Fatal("expiry incorrectly implies exit")
	}
	if st.EndClaudeExecution(b, until) == nil || st.AdvanceNativeHandoff(a, "released", until) == nil {
		t.Fatal("wrong release")
	}
	if err := st.EndClaudeExecution(a, until); err != nil {
		t.Fatal(err)
	}
	if st.EndClaudeExecution(a, until) == nil || st.ClaimClaudeExecution(a, now, until) == nil {
		t.Fatal("spent review reusable")
	}
}
