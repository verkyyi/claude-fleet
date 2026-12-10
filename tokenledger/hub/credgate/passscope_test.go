package credgate

import (
	"testing"
	"time"
)

// TestStaleHolds (CRED-GATEWAY §5.8 M1): a hold covers its scope until it
// expires, is lifted, or its document is taken; none costs one atomic read.
func TestStaleHolds(t *testing.T) {
	var h StaleHolds
	now := time.Now()
	if h.Any(now) || h.Held("gh:1", "mac-a", now) != "" {
		t.Fatal("an empty table holds something")
	}
	if !h.Set("budget org:acme", PassScope{Principals: []string{"gh:1"}}, now.Add(time.Minute), now) {
		t.Fatal("a first hold is not fresh")
	}
	if h.Set("budget org:acme", PassScope{Principals: []string{"gh:1"}}, now.Add(2*time.Minute), now) {
		t.Fatal("asserted again: fresh")
	}
	h.Set("policy mode", PassScope{All: true, Except: []string{"gh:9"}}, now.Add(time.Second), now)
	h.Set("policy m:mac-b", PassScope{Machines: []string{"mac-b"}}, now.Add(time.Minute), now)
	for _, c := range []struct{ p, m, want string }{
		{"gh:1", "mac-a", "budget org:acme"},
		{"gh:2", "mac-a", "policy mode"},
		{"gh:9", "MAC-B.local", "policy m:mac-b"},
		{"gh:9", "mac-c", ""},
	} {
		if got := h.Held(c.p, c.m, now); got != c.want {
			t.Fatalf("%s on %s: held by %q; want %q", c.p, c.m, got, c.want)
		}
	}
	if got := h.Held("gh:2", "mac-a", now.Add(2*time.Second)); got != "" {
		t.Fatalf("an expired hold still holds: %q", got)
	}
	h.Drop("budget org:acme")
	if got := h.Held("gh:1", "mac-a", now); got != "" {
		t.Fatalf("a taken document still holds: %q", got)
	}
	h.Set("policy m:mac-b", PassScope{}, time.Time{}, now)
	if h.Any(now.Add(2 * time.Second)) {
		t.Fatal("a lifted table still holds")
	}
	if h.Set("x", PassScope{}, now.Add(time.Minute), now); h.Any(now) {
		t.Fatal("an empty scope holds")
	}
}
