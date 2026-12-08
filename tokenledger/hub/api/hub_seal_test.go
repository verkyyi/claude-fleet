package api

import (
	"bytes"
	"testing"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credvault"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/hubseal"
)

// TestHubSealEmbeddedIsTheVault (CRED-GATEWAY.md §7 ④): embedded the hub's
// own sealing is the vault itself — a blob sealed before ④ (s.Vault directly)
// opens through hubSeal(), and the other way round; no vault, no sealing.
// With the core on its own it is HubSeal alone: the vault's key is never
// used, and unset means off.
func TestHubSealEmbeddedIsTheVault(t *testing.T) {
	h := newFleetHarness(t)
	s := h.srv
	if s.hubSeal() != nil {
		t.Fatal("no vault, yet the hub seals")
	}
	sl, err := credvault.NewSealer(bytes.Repeat([]byte{7}, 32))
	if err != nil {
		t.Fatal(err)
	}
	s.Vault = &credvault.Vault{Store: s.Store, Sealer: sl}
	if hs, ok := s.hubSeal().(*credvault.Vault); !ok || hs != s.Vault {
		t.Fatalf("embedded, hubSeal is %T, not the vault", s.hubSeal())
	}
	old, err := s.Vault.SealPerson(map[string]string{"k": "v"}, "gh:1", chatMirrorPurpose)
	if err != nil {
		t.Fatal(err)
	}
	var got map[string]string
	if err := s.hubSeal().OpenPerson(old, &got, "gh:1", chatMirrorPurpose); err != nil || got["k"] != "v" {
		t.Fatalf("a blob sealed before ④: %v %v", got, err)
	}

	// the core on its own: the hub's own key, never the vault's
	s.CredRemote = &credgate.Remote{}
	if s.hubSeal() != nil {
		t.Fatal("remote with no hub sealing key, yet the hub seals (with the vault's key?)")
	}
	own, err := hubseal.New(bytes.Repeat([]byte{8}, 32))
	if err != nil {
		t.Fatal(err)
	}
	s.HubSeal = own
	if s.hubSeal() != own {
		t.Fatal("remote: hubSeal is not HubSeal")
	}
	if err := s.hubSeal().OpenPerson(old, &got, "gh:1", chatMirrorPurpose); err == nil {
		t.Fatal("remote: the vault's blob opened under the hub's own key")
	}
}
