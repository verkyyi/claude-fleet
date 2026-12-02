package store

import (
	"testing"
	"time"
)

// FleetSettings is served from process memory (claude-fleet#5749): this
// replica's own writes are read at once, a write it does not see (another
// replica's, here a raw row) within FleetSettingsTTL, and a caller's map is
// its own.
func TestFleetSettingsCache(t *testing.T) {
	s := newStoreFrom(t, "fleet", (*Store).EnsureNodes)
	get := func() map[string]string {
		t.Helper()
		m, err := s.FleetSettings()
		if err != nil {
			t.Fatal(err)
		}
		return m
	}
	at := time.Now()
	if err := s.SetFleetSetting("fleet.k", "one", at); err != nil {
		t.Fatal(err)
	}
	if v := get()["fleet.k"]; v != "one" {
		t.Fatalf("own write: %q", v)
	}
	m := get()
	m["fleet.k"] = "scribbled"
	delete(m, "fleet.cred_policy.mode")
	if m2 := get(); m2["fleet.k"] != "one" || m2["fleet.cred_policy.mode"] == "" {
		t.Fatal("a caller's change to its map reached the cache")
	}

	// another replica's write: not seen until the TTL is up
	if _, err := s.DB().Exec(`UPDATE fleet_settings SET value = 'two' WHERE key = 'fleet.k'`); err != nil {
		t.Fatal(err)
	}
	if v := get()["fleet.k"]; v != "one" {
		t.Fatalf("within the TTL the cached answer stands, got %q", v)
	}
	old := FleetSettingsTTL
	FleetSettingsTTL = 20 * time.Millisecond
	t.Cleanup(func() { FleetSettingsTTL = old })
	time.Sleep(30 * time.Millisecond)
	if v := get()["fleet.k"]; v != "two" {
		t.Fatalf("past the TTL: %q", v)
	}
	FleetSettingsTTL = time.Hour
	get()

	// every store write is read at once: set, delete, TouchSettings
	if err := s.SetFleetSetting("fleet.k", "three", at); err != nil {
		t.Fatal(err)
	}
	if v := get()["fleet.k"]; v != "three" {
		t.Fatalf("set: %q", v)
	}
	if err := s.SetFleetSetting("fleet.k", "", at); err != nil {
		t.Fatal(err)
	}
	if _, ok := get()["fleet.k"]; ok {
		t.Fatal("deleted setting still served")
	}
	if _, err := s.DB().Exec(`INSERT INTO fleet_settings (key, value, updated) VALUES ('fleet.raw', 'r', 't')`); err != nil {
		t.Fatal(err)
	}
	s.TouchSettings()
	if v := get()["fleet.raw"]; v != "r" {
		t.Fatalf("after TouchSettings: %q", v)
	}
	if err := s.ActivateCredPolicy(get(), nil, "op", at); err != nil {
		t.Fatal(err)
	}
	if v := get()["fleet.cred_policy.mode"]; v != "strict" {
		t.Fatalf("cred policy activation: %q", v)
	}
}
