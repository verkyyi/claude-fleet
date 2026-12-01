package store

import (
	"errors"
	"testing"
	"time"
)

// One home base per person (claude-fleet#5715): a write on a stale version is
// refused and changes nothing; the copy goes with its person.
func TestHomeBaseVersionsAndGoesWithThePerson(t *testing.T) {
	s := taskStore(t) // the fleet registry, fleet_home_bases with it
	now := time.Now()
	ok := func(string) bool { return true }
	for _, id := range []string{"gh:1", "gh:2"} {
		if _, err := s.EnsurePrincipal(id, id, 32, ok, now); err != nil {
			t.Fatal(err)
		}
	}
	if _, _, err := s.HomeBase("gh:1", false); !errors.Is(err, ErrNoHomeBase) {
		t.Fatalf("before any write: %v, want ErrNoHomeBase", err)
	}
	h, err := s.PutHomeBase("gh:1", 0, "s1", []byte("one"), "mac-a", now)
	if err != nil || h.Version != 1 {
		t.Fatalf("first write: %+v %v, want version 1", h, err)
	}
	if _, err := s.PutHomeBase("gh:1", 0, "s2", []byte("stale"), "mac-b", now); !errors.Is(err, ErrHomeBaseBase) {
		t.Fatalf("write on version 0 again: %v, want ErrHomeBaseBase", err)
	}
	if h, err = s.PutHomeBase("gh:1", 1, "s2", []byte("two"), "mac-b", now); err != nil || h.Version != 2 {
		t.Fatalf("write on version 1: %+v %v, want version 2", h, err)
	}
	got, b, err := s.HomeBase("gh:1", true)
	if err != nil || got.Version != 2 || string(b) != "two" || got.Host != "mac-b" || got.Size != 3 {
		t.Fatalf("read back: %+v %q %v", got, b, err)
	}
	if _, err := s.PutHomeBase("gh:2", 0, "s", []byte("theirs"), "mac-c", now); err != nil {
		t.Fatal(err)
	}
	// ForgetPrincipal takes the person's copy, and only theirs
	if err := s.ForgetPrincipal("gh:1", ""); err != nil {
		t.Fatal(err)
	}
	if _, _, err := s.HomeBase("gh:1", false); !errors.Is(err, ErrNoHomeBase) {
		t.Fatalf("after ForgetPrincipal: %v, want ErrNoHomeBase", err)
	}
	if _, _, err := s.HomeBase("gh:2", false); err != nil {
		t.Fatalf("another person's copy: %v, want it kept", err)
	}
	// a principal removed by any other road: the sweep takes the orphan
	if _, err := s.DB().Exec(`DELETE FROM fleet_principals WHERE principal_id = ?`, "gh:2"); err != nil {
		t.Fatal(err)
	}
	if n, err := s.DropOrphanHomeBases(); err != nil || n != 1 {
		t.Fatalf("orphan sweep: %d %v, want 1", n, err)
	}
}
