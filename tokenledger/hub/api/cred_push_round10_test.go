package api

import (
	"context"
	"fmt"
	"testing"
	"time"
)

// The second round of #5900 (docs/dev/CRED-GATEWAY.md §5.8): a key an
// ingress answers for (a 4xx with no core code) is skipped, the pass goes on,
// and the holds already asserted are renewed though the pass is not a good
// one (medium 1); a slow core costs one call, not the pass, and the rotation
// moves by what the core took (medium 2). The api tests run on Postgres too.

// bedrockCapKeyHub sorts after bedrockOnKeyHub (the core's fleet.fallback.bedrock.cap_usd).
const (
	bedrockOnKeyHub  = "fleet.fallback.bedrock"
	bedrockCapKeyHub = "fleet.fallback.bedrock.cap_usd"
)

// TestCredHoldSlowCoreRotates (medium 2): every call to the core is slow, a
// pass gets through a few holds only. The pass says where it stopped, and the
// next pass starts with what the core did not take — within a few passes,
// well inside the TTL, every due document has been held at least once.
func TestCredHoldSlowCoreRotates(t *testing.T) {
	h, _, _, _, _ := sessHarness(t)
	front := &coreFront{}
	remoteCoreFront(t, h, front)
	h.srv.CredRefusedWindow = 100 * time.Millisecond
	h.srv.credHolds.par = 1                      // one call at a time: the rotation alone
	h.srv.credHolds.wait = 50 * time.Millisecond // a call the pass cut short waits this long
	var due []string
	for i := 0; i < 10; i++ {
		due = append(due, fmt.Sprintf("budget p:gh:%03d", i))
	}
	markDue(t, h, due...)
	logs := captureLogLines(t)
	front.delay.Store(int64(100 * time.Millisecond))
	t0 := time.Now()
	got := map[string]bool{}
	for pass := 0; pass < 8 && len(got) < len(due); pass++ {
		ctx, cancel := context.WithTimeout(context.Background(), 350*time.Millisecond)
		h.srv.credHoldPassMode(ctx, time.Now(), true)
		cancel()
		h.srv.credHolds.mu.Lock()
		for _, hk := range due {
			if !h.srv.credHolds.renewed[hk].IsZero() {
				got[hk] = true
			}
		}
		h.srv.credHolds.mu.Unlock()
	}
	if len(got) != len(due) {
		t.Fatalf("after 8 slow passes only %d of %d documents were ever held: %v", len(got), len(due), got)
	}
	if took := time.Since(t0); took > h.srv.credHoldTTL() {
		t.Fatalf("covering them took %s, past the TTL %s", took, h.srv.credHoldTTL())
	}
	if logs.count("WARNING credgate hold: the pass ran out of time after") == 0 {
		t.Fatalf("a pass cut short says nothing:\n%s", logs.buf.String())
	}
}
