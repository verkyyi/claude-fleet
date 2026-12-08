package coretest

import (
	"sort"
	"sync"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
)

// recorder is a Core that notes every method called on it before handing the
// call to the core under test (record_gen.go, generated from the interface).
// The suite reaches the core only through one, so «every Core method is
// called» is counted, not claimed.
type recorder struct {
	c     credgate.Core
	calls *calls
}

func (r *recorder) note(name string) { r.calls.add(name) }

type calls struct {
	mu   sync.Mutex
	seen map[string]bool
}

func (c *calls) add(name string) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.seen == nil {
		c.seen = map[string]bool{}
	}
	c.seen[name] = true
}

func (c *calls) names() []string {
	c.mu.Lock()
	defer c.mu.Unlock()
	out := make([]string, 0, len(c.seen))
	for n := range c.seen {
		out = append(out, n)
	}
	sort.Strings(out)
	return out
}
