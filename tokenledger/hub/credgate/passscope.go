package credgate

import (
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/shared/credproxy"
)

// PassScope names the passes a remote core holds while a document they are
// judged by has been refused past the hub's window (Remote.HoldStale, the
// hub's credPassScope): every pass (All), or those of Principals or on
// Machines — never one of Except's. A machine is compared by its first label,
// lower case, as the hub names a machine's policy document.
type PassScope struct {
	All        bool     `json:"all,omitempty"`
	Principals []string `json:"principals,omitempty"`
	Machines   []string `json:"machines,omitempty"`
	Except     []string `json:"except,omitempty"`
}

// Empty: the scope names no pass.
func (p PassScope) Empty() bool {
	return !p.All && len(p.Principals) == 0 && len(p.Machines) == 0
}

// Matches says whether a pass of principal on machine is in the scope.
func (p PassScope) Matches(principal, machine string) bool {
	for _, x := range p.Except {
		if x == principal {
			return false
		}
	}
	if p.All {
		return true
	}
	for _, x := range p.Principals {
		if x == principal {
			return true
		}
	}
	m := PassScopeMachine(machine)
	for _, x := range p.Machines {
		if m != "" && PassScopeMachine(x) == m {
			return true
		}
	}
	return false
}

// PassScopeMachine is a machine's name as a scope compares it.
func PassScopeMachine(m string) string {
	m, _, _ = strings.Cut(strings.TrimSpace(m), ".")
	return strings.ToLower(m)
}

// CredgateStale is the code a held pass's resolve and renew answer with: a
// document it is judged by has been refused past the hub's window — retry,
// the pass is not revoked (CRED-GATEWAY §5.8 M1).
const CredgateStale = credproxy.CredgateStale

// StaleHoldMax is the longest a hold lasts without the hub asserting it again.
const StaleHoldMax = 2 * time.Hour

// StaleHolds is a core's holds, by document ("<half> <key>"): each expires on
// its own, and goes when the core takes a push of its document.
type StaleHolds struct {
	mu sync.Mutex
	m  map[string]staleHold
	n  atomic.Int64 // len(m): the resolve path reads only this while none
}

type staleHold struct {
	scope PassScope
	until time.Time
	at    time.Time // when the hub last asserted it (the core's clock)
}

// Set holds scope for hk until until; a zero until (or one not after now)
// lifts it. fresh: hk was not held before.
func (h *StaleHolds) Set(hk string, scope PassScope, until, now time.Time) (fresh bool) {
	h.mu.Lock()
	defer h.mu.Unlock()
	old, was := h.m[hk]
	was = was && old.until.After(now)
	if !until.After(now) || scope.Empty() {
		delete(h.m, hk)
	} else {
		if h.m == nil {
			h.m = map[string]staleHold{}
		}
		h.m[hk] = staleHold{scope: scope, until: until, at: now}
	}
	h.n.Store(int64(len(h.m)))
	return !was
}

// LiftSeen lifts hk's hold unless the hub asserted it after the lifter saw
// the core take hk — seenAgo before now, on the core's clock: a lift that
// crossed a newer assertion in flight, from this replica or another, leaves
// it (L4 of #5896's second review). held: hk is still held after.
func (h *StaleHolds) LiftSeen(hk string, seenAgo time.Duration, now time.Time) (held bool) {
	h.mu.Lock()
	defer h.mu.Unlock()
	x, ok := h.m[hk]
	if ok && x.until.After(now) && x.at.After(now.Add(-seenAgo)) {
		return true
	}
	delete(h.m, hk)
	h.n.Store(int64(len(h.m)))
	return false
}

// Drop lifts hk's hold (the core took a push of hk).
func (h *StaleHolds) Drop(hk string) {
	if h.n.Load() == 0 {
		return
	}
	h.Set(hk, PassScope{}, time.Time{}, time.Time{})
}

// Any: some hold is in force at now.
func (h *StaleHolds) Any(now time.Time) bool {
	if h.n.Load() == 0 {
		return false
	}
	h.mu.Lock()
	defer h.mu.Unlock()
	for hk, x := range h.m {
		if !x.until.After(now) {
			delete(h.m, hk)
		}
	}
	h.n.Store(int64(len(h.m)))
	return len(h.m) > 0
}

// Held is the document holding a pass of principal on machine at now, or "".
func (h *StaleHolds) Held(principal, machine string, now time.Time) string {
	if h.n.Load() == 0 {
		return ""
	}
	h.mu.Lock()
	defer h.mu.Unlock()
	var keys []string
	for hk, x := range h.m {
		if !x.until.After(now) {
			delete(h.m, hk)
			continue
		}
		if x.scope.Matches(principal, machine) {
			keys = append(keys, hk)
		}
	}
	h.n.Store(int64(len(h.m)))
	if len(keys) == 0 {
		return ""
	}
	sort.Strings(keys)
	return keys[0]
}
