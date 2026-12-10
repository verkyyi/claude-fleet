package store

import (
	"path/filepath"
	"testing"
	"time"
)

// The hub's own sealed blobs are read from all three tables (a Codex chat copy
// sealed to its person, a LivePage key only), and a swap writes only over the
// blob it read: a copy written since is left (task P2a).
func TestHubSealedRowsAndSwap(t *testing.T) {
	s := newStore(t)
	if err := s.ensureFleetTrials(); err != nil {
		t.Fatal(err)
	}
	t0 := time.Unix(1_800_000_000, 0)
	exp := t0.Add(24 * time.Hour)
	if err := s.PutChatMirrorOf("p1", "", []byte("c1"), exp, t0); err != nil {
		t.Fatal(err)
	}
	if err := s.PutChatMirrorOf("p1", "codex", []byte("c1x"), exp, t0); err != nil {
		t.Fatal(err)
	}
	if err := s.PutPartnerCred("p2", PartnerLivePage, "sub", []byte("k2"), exp, t0); err != nil {
		t.Fatal(err)
	}
	if err := s.PartnerCredFailed("p4", PartnerLivePage, "nope", t0); err != nil {
		t.Fatal(err)
	}
	if err := s.PutTrialConvo("p3", []byte("t3"), exp, t0); err != nil {
		t.Fatal(err)
	}
	// expired / revoked: never read again, so never moved
	if err := s.PutTrialConvo("p5", []byte("old"), t0.Add(-time.Hour), t0.Add(-2*time.Hour)); err != nil {
		t.Fatal(err)
	}
	if err := s.PutPartnerCred("p6", PartnerLivePage, "sub", []byte("k6"), exp, t0); err != nil {
		t.Fatal(err)
	}
	if _, err := s.RevokePartnerCred("p6", PartnerLivePage, "converted", t0); err != nil {
		t.Fatal(err)
	}
	got := map[string][]HubSealed{}
	for _, tb := range HubSealedTables {
		rows, err := s.HubSealedPage(tb, "", 100, t0)
		if err != nil {
			t.Fatal(tb, err)
		}
		got[tb] = rows
	}
	cm := got["hub_chat_mirrors"]
	if len(cm) != 2 || cm[0].Key != "p1" || cm[1].Key != "p1#codex" || cm[1].Principal != "p1" || string(cm[1].Sealed) != "c1x" {
		t.Fatalf("chat copies: %+v", cm)
	}
	if pc := got["hub_partner_creds"]; len(pc) != 1 || pc[0].Principal != "p2" || string(pc[0].Sealed) != "k2" {
		t.Fatalf("livepage keys (a failed one with no key is not a blob): %+v", pc)
	}
	if tc := got["hub_trial_convos"]; len(tc) != 1 || tc[0].Principal != "p3" {
		t.Fatalf("trial conversations: %+v", tc)
	}
	// paged by key
	if p, _ := s.HubSealedPage("hub_chat_mirrors", "", 1, t0); len(p) != 1 || p[0].Key != "p1" {
		t.Fatalf("page 1: %+v", p)
	}
	if p, _ := s.HubSealedPage("hub_chat_mirrors", "p1", 1, t0); len(p) != 1 || p[0].Key != "p1#codex" {
		t.Fatalf("page 2: %+v", p)
	}
	if _, err := s.HubSealedPage("fleet_credentials", "", 10, t0); err == nil {
		t.Fatal("a table that is not the hub's own sealing was read")
	}

	// swap over what was read
	if ok, err := s.SwapHubSealed(cm[1], []byte("C1X")); err != nil || !ok {
		t.Fatalf("swap: %v %v", ok, err)
	}
	if c, _ := s.ChatMirrorOf("p1", "codex", t0); c == nil || string(c.Sealed) != "C1X" {
		t.Fatalf("codex copy not swapped: %+v", c)
	}
	if c, _ := s.ChatMirrorOf("p1", "", t0); c == nil || string(c.Sealed) != "c1" {
		t.Fatalf("the other copy moved: %+v", c)
	}
	// a blob written since the read is not overwritten
	if err := s.PutTrialConvo("p3", []byte("newer"), exp, t0.Add(time.Second)); err != nil {
		t.Fatal(err)
	}
	if ok, err := s.SwapHubSealed(got["hub_trial_convos"][0], []byte("T3")); err != nil || ok {
		t.Fatalf("swap over a newer blob: %v %v", ok, err)
	}
	if c, _ := s.TrialConvo("p3", t0); c == nil || string(c.Sealed) != "newer" {
		t.Fatalf("newer conversation overwritten: %+v", c)
	}
	if ok, err := s.SwapHubSealed(got["hub_partner_creds"][0], []byte("K2")); err != nil || !ok {
		t.Fatalf("livepage swap: %v %v", ok, err)
	}
	if c, _ := s.PartnerCred("p2", PartnerLivePage); c == nil || string(c.Sealed) != "K2" {
		t.Fatalf("livepage key not swapped: %+v", c)
	}
}

// The re-seal writes no table the core's pushed documents read (so it wakes no
// pusher): the hub's own blobs are the hub's alone.
func TestHubSealedTablesNoDocs(t *testing.T) {
	for _, tb := range HubSealedTables {
		for _, d := range CredDocTables {
			if tb == d {
				t.Fatalf("%s is a pushed document's table", tb)
			}
		}
	}
}

// A database that never made the tables (a hub that never served a trial)
// has nothing to move — no table is created to say so.
func TestHubSealedPageNoTable(t *testing.T) {
	s := newStore(t)
	for _, tb := range HubSealedTables {
		// a store that made it anyway (a template schema on the Postgres leg)
		// loses it first: the case is a database that never had it
		if _, err := s.write.Exec(`DROP TABLE IF EXISTS ` + tb); err != nil {
			t.Fatal(err)
		}
		if rows, err := s.HubSealedPage(tb, "", 10, time.Now()); err != nil || len(rows) != 0 {
			t.Fatalf("%s: %v %v", tb, rows, err)
		}
		if ok, _ := s.d.tableExists(s.write, tb); ok {
			t.Fatalf("%s was created", tb)
		}
	}
}

// TestOpenExisting: reseal-hub's open — an existing hub database opens and
// reads as Open's would, with no schema pass; a missing SQLite file is an
// error, never created.
func TestOpenExisting(t *testing.T) {
	missing := filepath.Join(t.TempDir(), "none.db")
	if st, err := OpenExisting(missing); err == nil && pgLegNow == nil {
		st.Close()
		t.Fatal("a missing database was created")
	}
	path := filepath.Join(t.TempDir(), "hub.db")
	s, err := Open(path)
	if err != nil {
		t.Fatal(err)
	}
	if err := s.EnsureNodes(); err != nil {
		t.Fatal(err)
	}
	now := time.Now()
	if err := s.PutTrialConvo("gh:3", []byte("sealed"), now.Add(time.Hour), now); err != nil {
		t.Fatal(err)
	}
	s.Close()
	st, err := OpenExisting(path)
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	if c, err := st.TrialConvo("gh:3", now); err != nil || c == nil {
		t.Fatalf("%v %v", c, err)
	}
}
