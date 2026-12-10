package api

import (
	"context"
	"errors"
	"fmt"
	"testing"
	"time"
)

// The second round of #5900 (docs/dev/CRED-GATEWAY.md §5.8): a key an
// ingress answers for (a 4xx with no core code) is skipped, the pass goes on,
// and the holds already asserted are renewed though the pass is not a good
// one (medium 1); a slow core costs one call, not the pass, and the rotation
// moves by what the core took (medium 2). The api tests run on Postgres too.

// TestCredPushIngressKeySkipped (medium 1): what stands in front of the core
// answers one key 400 with no code. The pass goes on — a key after it reaches
// the core — and fails naming it (credIngress, the core reachable); it is no
// refusal; past the window a WARNING. A document the core really refuses,
// held already, is renewed on every one of those passes for longer than the
// hold's TTL.
func TestCredPushIngressKeySkipped(t *testing.T) {
	h, _, _, _, _ := sessHarness(t)
	front := &coreFront{}
	core := remoteCoreFront(t, h, front)
	h.srv.CredRefusedWindow = 300 * time.Millisecond
	h.srv.credHolds.floor = time.Millisecond // TTL 600 ms
	ctx := context.Background()
	if _, err := h.srv.pushPass(ctx); err != nil {
		t.Fatal(err)
	}
	// a real refusal, held past the window
	front.refuse.Store("p:gh:1005")
	moveVersion(t, h.srv.Store, 1)
	if err := h.srv.Store.SetFleetSetting(PersonBudgetPrefix+"gh:1005", "5h=1k", time.Now()); err != nil {
		t.Fatal(err)
	}
	if _, err := h.srv.pushPass(ctx); err != nil {
		t.Fatal(err)
	}
	time.Sleep(400 * time.Millisecond)
	h.srv.credHoldPass(ctx, time.Now())
	const held = "budget p:gh:1005"
	if !h.srv.credHolds.held[held] {
		t.Fatalf("the refused document is not held: %v", front.holdCalls())
	}
	front.holdCalls()

	logs := captureLogLines(t)
	front.ingress.Store(bedrockOnKeyHub)
	moveVersion(t, h.srv.Store, 2)
	for k, v := range map[string]string{bedrockOnKeyHub: "on", bedrockCapKeyHub: "50"} {
		if err := h.srv.Store.SetFleetSetting(k, v, time.Now()); err != nil {
			t.Fatal(err)
		}
	}
	end := time.Now().Add(3 * h.srv.credHoldTTL())
	passes := 0
	for time.Now().Before(end) {
		started := time.Now()
		_, err := h.srv.pushPass(ctx)
		var ci *credIngress
		if !errors.As(err, &ci) || ci.keys["policy "+bedrockOnKeyHub] != 400 || !credReached(err) {
			t.Fatalf("a pass with a key the ingress answers: %v; want credIngress naming it, the core reached", err)
		}
		h.srv.credHoldPassMode(ctx, started, false)
		var renewed bool
		for _, c := range parseHolds(t, front.holdCalls()) {
			renewed = renewed || (c.hk == held && c.ttl > 0)
		}
		if !renewed {
			t.Fatalf("pass %d: the hold on %s was not renewed while a key is answered by the ingress", passes, held)
		}
		passes++
		time.Sleep(100 * time.Millisecond)
	}
	if d, err := core.CredgatePolicy(bedrockCapKeyHub); err != nil || d == nil || d.Body != "50" {
		t.Fatalf("a key after the one the ingress answers never reached the core: %+v %v", d, err)
	}
	if all, _ := h.srv.Store.CredRefusedAll(); func() bool { _, ok := all["policy "+bedrockOnKeyHub]; return ok }() {
		t.Fatalf("the ingress's 400 started a refusal clock: %v", all)
	}
	if logs.count("answered 400 by what stands in front of the core (no core code) — skipped this pass") == 0 ||
		logs.count("WARNING credgate push: policy "+bedrockOnKeyHub+" answered 400 by what stands in front of the core") == 0 {
		t.Fatalf("no line for the key the ingress answers, or no WARNING past the window:\n%s", logs.buf.String())
	}
	// a pass that did not reach the core renews nothing (the old rule)
	h.srv.credHoldAfterPass(ctx, false, false, time.Now())
	if n := len(front.holdCalls()); n != 0 {
		t.Fatalf("%d hold calls after a pass that did not reach the core", n)
	}
}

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
