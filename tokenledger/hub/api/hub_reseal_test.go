package api

import (
	"bytes"
	"encoding/json"
	"fmt"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credvault"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/hubseal"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// TestResealHubRoundTrip (CRED-GATEWAY.md §8 #8, P2a): embedded, the hub's own
// blobs are sealed under the vault key; switched to a remote core the hub opens
// them with its own key only — so they open there only after the re-seal, and
// opened again embedded only after the re-seal back. A second run moves
// nothing; a blob neither key opens is counted and left; a dry run writes
// nothing.
func TestResealHubRoundTrip(t *testing.T) {
	h := newFleetHarness(t)
	s := h.srv
	if err := s.Store.EnsureNodes(); err != nil {
		t.Fatal(err)
	}
	sl, err := credvault.NewSealer(bytes.Repeat([]byte{7}, 32))
	if err != nil {
		t.Fatal(err)
	}
	s.Vault = &credvault.Vault{Store: s.Store, Sealer: sl}
	own, err := hubseal.New(bytes.Repeat([]byte{8}, 32))
	if err != nil {
		t.Fatal(err)
	}
	stranger, err := hubseal.New(bytes.Repeat([]byte{9}, 32))
	if err != nil {
		t.Fatal(err)
	}
	now := time.Now()
	exp := now.Add(time.Hour)
	seal := func(by hubseal.Sealer, v any, pid, purpose string) []byte {
		t.Helper()
		b, err := by.SealPerson(v, pid, purpose)
		if err != nil {
			t.Fatal(err)
		}
		return b
	}
	st := s.Store
	must := func(err error) {
		t.Helper()
		if err != nil {
			t.Fatal(err)
		}
	}
	must(st.PutChatMirrorOf("gh:1", "", seal(s.hubSeal(), map[string]string{"session": "a"}, "gh:1", chatMirrorPurpose), exp, now))
	must(st.PutChatMirrorOf("gh:1", "codex", seal(s.hubSeal(), map[string]string{"session": "b"}, "gh:1", chatMirrorPurpose), exp, now))
	must(st.PutPartnerCred("gh:2", store.PartnerLivePage, "sub", seal(s.hubSeal(), "lp-key", "gh:2", livePagePurpose), exp, now))
	must(st.PutTrialConvo("gh:3", seal(s.hubSeal(), json.RawMessage(`{"m":[1]}`), "gh:3", trialConvoPurpose), exp, now))
	// sealed under a key neither end has: left and counted
	must(st.PutTrialConvo("gh:4", seal(stranger, json.RawMessage(`{}`), "gh:4", trialConvoPurpose), exp, now))

	opens := func(label string) {
		t.Helper()
		var doc map[string]string
		c, _ := st.ChatMirrorOf("gh:1", "codex", now)
		if c == nil || s.hubSeal().OpenPerson(c.Sealed, &doc, "gh:1", chatMirrorPurpose) != nil || doc["session"] != "b" {
			t.Fatalf("%s: the codex chat copy does not open", label)
		}
		var key string
		pc, _ := st.PartnerCred("gh:2", store.PartnerLivePage)
		if pc == nil || s.hubSeal().OpenPerson(pc.Sealed, &key, "gh:2", livePagePurpose) != nil || key != "lp-key" {
			t.Fatalf("%s: the livepage key does not open", label)
		}
		var conv json.RawMessage
		tc, _ := st.TrialConvo("gh:3", now)
		if tc == nil || s.hubSeal().OpenPerson(tc.Sealed, &conv, "gh:3", trialConvoPurpose) != nil || string(conv) != `{"m":[1]}` {
			t.Fatalf("%s: the trial conversation does not open: %s", label, conv)
		}
	}
	opens("embedded")

	count := func(rep []HubResealTable, moved, already, unopened int) {
		t.Helper()
		var m, a, u, ch int
		for _, r := range rep {
			m, a, u, ch = m+r.Moved, a+r.Already, u+r.Unopened, ch+r.Changed
		}
		if m != moved || a != already || u != unopened || ch != 0 {
			t.Fatalf("moved %d already %d unopened %d changed %d, want %d %d %d 0: %+v", m, a, u, ch, moved, already, unopened, rep)
		}
	}

	// dry run: counts, writes nothing
	rep, err := ResealHub(st, s.Vault, own, true)
	must(err)
	count(rep, 4, 0, 1)
	opens("after a dry run, still embedded")

	// the switch: the hub's own key
	rep, err = ResealHub(st, s.Vault, own, false)
	must(err)
	count(rep, 4, 0, 1)
	s.CredRemote = &credgate.Remote{}
	s.HubSeal = own
	opens("remote, after the re-seal")
	rep, err = ResealHub(st, s.Vault, own, false)
	must(err)
	count(rep, 0, 4, 1)

	// written while remote, under the hub's key
	must(st.PutTrialConvo("gh:5", seal(s.hubSeal(), json.RawMessage(`{"r":1}`), "gh:5", trialConvoPurpose), exp, now))

	// back to embedded: the other way
	rep, err = ResealHub(st, own, s.Vault, false)
	must(err)
	count(rep, 5, 0, 1)
	s.CredRemote, s.HubSeal = nil, nil
	opens("embedded again, after the re-seal back")
	var conv json.RawMessage
	if tc, _ := st.TrialConvo("gh:5", now); tc == nil || s.hubSeal().OpenPerson(tc.Sealed, &conv, "gh:5", trialConvoPurpose) != nil {
		t.Fatal("a conversation written while remote does not open embedded")
	}
	if _, err := ResealHub(st, nil, own, true); err == nil {
		t.Fatal("one key")
	}
}

// TestResealHubPages: more rows than one page all move, an expired one is
// skipped, and keys that open none of a table's rows say so (WrongKey).
func TestResealHubPages(t *testing.T) {
	h := newFleetHarness(t)
	st := h.srv.Store
	if err := st.EnsureNodes(); err != nil {
		t.Fatal(err)
	}
	a, _ := hubseal.New(bytes.Repeat([]byte{1}, 32))
	b, _ := hubseal.New(bytes.Repeat([]byte{2}, 32))
	c, _ := hubseal.New(bytes.Repeat([]byte{3}, 32))
	now := time.Now()
	n := resealPage*2 + 3
	for i := 0; i < n; i++ {
		pid := fmt.Sprintf("gh:%05d", i)
		blob, err := a.SealPerson(json.RawMessage(`{}`), pid, trialConvoPurpose)
		if err != nil {
			t.Fatal(err)
		}
		if err := st.PutTrialConvo(pid, blob, now.Add(time.Hour), now); err != nil {
			t.Fatal(err)
		}
	}
	old, _ := a.SealPerson(json.RawMessage(`{}`), "gh:old", trialConvoPurpose)
	if err := st.PutTrialConvo("gh:old", old, now.Add(-time.Minute), now.Add(-time.Hour)); err != nil {
		t.Fatal(err)
	}
	rep, err := ResealHub(st, a, b, false)
	if err != nil {
		t.Fatal(err)
	}
	tc := rep[2]
	if tc.Table != "hub_trial_convos" || tc.Rows != n || tc.Moved != n || tc.WrongKey() {
		t.Fatalf("%+v", tc)
	}
	if rep, _ = ResealHub(st, a, b, true); rep[2].Already != n || rep[2].Moved != 0 {
		t.Fatalf("again: %+v", rep[2])
	}
	if rep, _ = ResealHub(st, a, c, true); !rep[2].WrongKey() || rep[0].WrongKey() {
		t.Fatalf("wrong keys not told: %+v", rep)
	}
}
