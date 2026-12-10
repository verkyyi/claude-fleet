package api

import (
	"context"
	"errors"
	"fmt"
	"testing"
	"time"
)

// #5900's second review (docs/dev/CRED-GATEWAY.md §5.8 「#5900 第二轮核对留下的」):
// a key an ingress keeps answering for no longer stops the fleet adding holds
// (H1) — it is unknown for the window, then refused from when the ingress
// began; the pass's word on every other key applies (L1); a restarted
// replica renews what is due by the shared record (M-A); a hold that keeps
// timing out backs off and every other one is renewed within its TTL (M-B).

// ingressPass runs one pass with keys an ingress answers for and the hold
// pass RunCredPush runs after it.
func ingressPass(t *testing.T, h *harness, front *coreFront) []holdCall {
	t.Helper()
	started := time.Now()
	_, err := h.srv.pushPass(context.Background())
	var ci *credIngress
	if !errors.As(err, &ci) || !credReached(err) {
		t.Fatalf("a pass with a key the ingress answers: %v; want credIngress, the core reached", err)
	}
	h.srv.credHoldPassMode(context.Background(), started, credReached(err))
	return parseHolds(t, front.holdCalls())
}

func heldIn(calls []holdCall, hk string) bool {
	for _, c := range calls {
		if c.hk == hk && c.ttl > 0 {
			return true
		}
	}
	return false
}

// TestCredIngressKeepsAddingHolds (H1, L1): an ingress keeps answering one
// key. A key after it still reaches the core; a refusal that starts during
// it is held past the window; the ingress's key is no refusal within the
// window, then is one — from when the ingress began — and held; a document
// the core takes meanwhile has its record cleared, the ingress's key keeps
// its own.
func TestCredIngressKeepsAddingHolds(t *testing.T) {
	h, _, _, _, _ := sessHarness(t)
	front := &coreFront{}
	core := remoteCoreFront(t, h, front)
	h.srv.CredRefusedWindow = 300 * time.Millisecond
	h.srv.credHolds.floor = time.Millisecond
	if _, err := h.srv.pushPass(context.Background()); err != nil {
		t.Fatal(err)
	}
	logs := captureLogLines(t)
	ing := "policy " + bedrockOnKeyHub
	front.ingress.Store(bedrockOnKeyHub)
	moveVersion(t, h.srv.Store, 1)
	for k, v := range map[string]string{bedrockOnKeyHub: "on", bedrockCapKeyHub: "50"} {
		if err := h.srv.Store.SetFleetSetting(k, v, time.Now()); err != nil {
			t.Fatal(err)
		}
	}
	t0 := time.Now()
	ingressPass(t, h, front)
	if d, err := core.CredgatePolicy(bedrockCapKeyHub); err != nil || d == nil || d.Body != "50" {
		t.Fatalf("a key after the one the ingress answers never reached the core: %+v %v", d, err)
	}
	if all, _ := h.srv.Store.CredRefusedAll(); func() bool { _, ok := all[ing]; return ok }() {
		t.Fatalf("within the window the ingress's key is a refusal: %v", all)
	}
	// a real refusal during the ingress
	const real = "budget p:gh:1005"
	front.refuse.Store("p:gh:1005")
	moveVersion(t, h.srv.Store, 2)
	if err := h.srv.Store.SetFleetSetting(PersonBudgetPrefix+"gh:1005", "5h=1k", time.Now()); err != nil {
		t.Fatal(err)
	}
	ingressPass(t, h, front)
	time.Sleep(400 * time.Millisecond)
	forgetRead(h)
	calls := ingressPass(t, h, front)
	if !heldIn(calls, real) {
		t.Fatalf("a refusal past the window during an ingress is not held: %+v", calls)
	}
	all, _ := h.srv.Store.CredRefusedAll()
	since, ok := all[ing]
	if !ok || since.Before(t0.Add(-time.Second)) || since.After(t0.Add(200*time.Millisecond)) {
		t.Fatalf("the ingress's key past the window: recorded %v (%v); want refused from when the ingress began, about %v", since, ok, t0)
	}
	forgetRead(h)
	if calls := ingressPass(t, h, front); !heldIn(calls, ing) {
		t.Fatalf("the ingress's key past the window is not held: %+v", calls)
	}
	// the core takes the refused document meanwhile: its record goes (L1),
	// the ingress's key keeps its own
	front.refuse.Store("")
	moveVersion(t, h.srv.Store, 3)
	if err := h.srv.Store.SetFleetSetting(PersonBudgetPrefix+"gh:1005", "5h=2k", time.Now()); err != nil {
		t.Fatal(err)
	}
	ingressPass(t, h, front)
	all, _ = h.srv.Store.CredRefusedAll()
	if _, ok := all[real]; ok {
		t.Fatalf("a document the core took during an ingress keeps its record: %v", all)
	}
	if _, ok := all[ing]; !ok {
		t.Fatalf("the ingress's own record was cleared by a pass that had no word on it: %v", all)
	}
	if logs.count("WARNING credgate push: "+ing+" answered 400 by what stands in front of the core") == 0 {
		t.Fatalf("no WARNING for the ingress's key past the window:\n%s", logs.buf.String())
	}
}

// TestCredHoldRestartDuringIngress (M-A): a replica that restarts while an
// ingress keeps answering a key has no memory of its holds; the next pass
// renews every document due by the shared record — with or without its
// write-back.
func TestCredHoldRestartDuringIngress(t *testing.T) {
	h, _, _, _, _ := sessHarness(t)
	front := &coreFront{}
	remoteCoreFront(t, h, front)
	h.srv.CredRefusedWindow = 100 * time.Millisecond
	if _, err := h.srv.pushPass(context.Background()); err != nil {
		t.Fatal(err)
	}
	const due = "budget p:gh:1005" // a real refusal, past the window
	front.refuse.Store("p:gh:1005")
	moveVersion(t, h.srv.Store, 1)
	if err := h.srv.Store.SetFleetSetting(PersonBudgetPrefix+"gh:1005", "5h=1k", time.Now()); err != nil {
		t.Fatal(err)
	}
	if _, err := h.srv.pushPass(context.Background()); err != nil {
		t.Fatal(err)
	}
	time.Sleep(200 * time.Millisecond)
	front.ingress.Store(bedrockOnKeyHub)
	moveVersion(t, h.srv.Store, 2)
	if err := h.srv.Store.SetFleetSetting(bedrockOnKeyHub, "on", time.Now()); err != nil {
		t.Fatal(err)
	}
	forgetRead(h)
	if !heldIn(ingressPass(t, h, front), due) {
		t.Fatal("not held before the restart")
	}
	for _, fresh := range []bool{true, false} {
		h.srv.credHolds.mu.Lock() // the restart: nothing remembered
		h.srv.credHolds.held, h.srv.credHolds.gen, h.srv.credHolds.renewed, h.srv.credHolds.backoff = nil, nil, nil, nil
		h.srv.credHolds.mu.Unlock()
		h.srv.credHoldPassMode(context.Background(), time.Now(), fresh)
		if !heldIn(parseHolds(t, front.holdCalls()), due) {
			t.Fatalf("after a restart (fresh %v) a due document is not renewed", fresh)
		}
	}
}

// TestCredHoldTimeoutsBackOff (M-B): six holds whose calls the core never
// answers (each runs into its own timeout) and ten that work. The six back
// off and go last; every one of the ten is renewed within its TTL on every
// pass, for three TTLs.
func TestCredHoldTimeoutsBackOff(t *testing.T) {
	h, _, _, _, _ := sessHarness(t)
	front := &coreFront{}
	remoteCoreFront(t, h, front)
	h.srv.CredRefusedWindow = 100 * time.Millisecond
	h.srv.credHolds.floor = 1500 * time.Millisecond
	h.srv.credHolds.call = 100 * time.Millisecond
	ttl := h.srv.credHoldTTL()
	var hang, work []string
	for i := 0; i < 6; i++ {
		hang = append(hang, fmt.Sprintf("budget p:gh:a%d", i)) // sort first by name
	}
	for i := 0; i < 10; i++ {
		work = append(work, fmt.Sprintf("budget p:gh:n%02d", i))
	}
	markDue(t, h, append(append([]string{}, hang...), work...)...)
	front.holdHang.Store(`"budget p:gh:a`)
	logs := captureLogLines(t)
	end := time.Now().Add(3 * ttl)
	for pass := 0; time.Now().Before(end); pass++ {
		ctx, cancel := context.WithTimeout(context.Background(), 450*time.Millisecond)
		h.srv.credHoldPass(ctx, time.Now())
		cancel()
		now := time.Now()
		h.srv.credHolds.mu.Lock()
		for _, hk := range work {
			r := h.srv.credHolds.renewed[hk]
			if pass >= 1 && (r.IsZero() || now.Sub(r) > ttl) {
				h.srv.credHolds.mu.Unlock()
				t.Fatalf("pass %d: %s last renewed %v ago, past its TTL %s", pass, hk, now.Sub(r), ttl)
			}
		}
		h.srv.credHolds.mu.Unlock()
		time.Sleep(150 * time.Millisecond)
	}
	if logs.count("did not take the hold on budget p:gh:a") == 0 || logs.count("gw.HoldStale: timed out") == 0 {
		t.Fatalf("no call ran into its own timeout:\n%s", logs.buf.String())
	}
	h.srv.credHolds.mu.Lock()
	defer h.srv.credHolds.mu.Unlock()
	waiting := 0
	for _, hk := range hang {
		if h.srv.credHolds.backoff[hk].until.After(time.Now()) {
			waiting++
		}
	}
	if waiting == 0 {
		t.Fatal("no hold that kept timing out is backing off")
	}
}
