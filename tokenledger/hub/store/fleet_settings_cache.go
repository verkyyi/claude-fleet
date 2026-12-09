package store

import (
	"sync"
	"sync/atomic"
	"time"
)

// FleetSettings is read on nearly every request (claude-fleet#5749): a
// credential proxy resolve asked for the whole table about six times, and
// fleet_settings was scanned 48 million times in 33 days on a 140-row table.
// The answer is kept in process for at most FleetSettingsTTL.
//
// A write through this store moves settingsGen (settingsChanged, deferred at
// the top of every function that writes fleet_settings), so this replica
// reads its own writes at once. Another replica's write is seen within
// FleetSettingsTTL — the multi-replica bound, as identTTL is for a node's
// identity.

// FleetSettingsTTL bounds how long a cached answer stands without a write on
// this replica.
var FleetSettingsTTL = 2 * time.Second

type settingsCache struct {
	gen  atomic.Uint64 // moved by every write (settingsChanged)
	drop atomic.Uint64 // moved by FreshSettings: an answer read before it is not kept

	mu    sync.Mutex
	m     map[string]string
	at    time.Time
	atGen uint64
}

// settingsChanged drops the cached settings: deferred at the top of every
// store function that writes fleet_settings.
func (s *Store) settingsChanged() { s.settings.gen.Add(1) }

// TouchSettings drops the cached settings for a write this package does not
// see (a test editing rows directly).
func (s *Store) TouchSettings() { s.settingsChanged(); s.credDocsChanged() }

// FleetSettings returns the hub's fleet settings (claude-fleet#1410), key →
// value. Only keys someone set are here; defaults live with their readers.
// The map is the caller's own.
func (s *Store) FleetSettings() (map[string]string, error) {
	c := &s.settings
	gen, drop := c.gen.Load(), c.drop.Load()
	c.mu.Lock()
	if c.m != nil && c.atGen == gen && time.Since(c.at) < FleetSettingsTTL {
		out := cloneSettings(c.m)
		c.mu.Unlock()
		return out, nil
	}
	c.mu.Unlock()
	m, err := s.readFleetSettings()
	if err != nil {
		return nil, err
	}
	c.mu.Lock()
	// gen was read before the query: a write that landed meanwhile has moved
	// it, and this answer is never served as the newer one.
	if gen == c.gen.Load() && drop == c.drop.Load() {
		c.m, c.at, c.atGen = m, time.Now(), gen
	}
	c.mu.Unlock()
	return cloneSettings(m), nil
}

func cloneSettings(m map[string]string) map[string]string {
	out := make(map[string]string, len(m))
	for k, v := range m {
		out[k] = v
	}
	return out
}
