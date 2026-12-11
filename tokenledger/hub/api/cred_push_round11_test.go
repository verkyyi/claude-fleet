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

// TestCredHoldTimeoutsBackOff (M-B of #5900's second review and of #5910's):
// N holds that were asserted before and whose calls the core now never
// answers (each runs into its own timeout), ten that work. (b) Every one of
// the ten is renewed within its TTL on every pass, for three TTLs — with six
// hung and with sixteen (more than a pass has calls at once). The hung ones
// wait out their backoff, not asserted meanwhile. (a) Once the core answers
// them again, each is renewed within its TTL of that.
func TestCredHoldTimeoutsBackOff(t *testing.T) {
	for _, n := range []int{6, 16} {
		t.Run(fmt.Sprint(n), func(t *testing.T) { holdTimeoutsBackOff(t, n) })
	}
}

func holdTimeoutsBackOff(t *testing.T, n int) {
	h, _, _, _, _ := sessHarness(t)
	front := &coreFront{}
	remoteCoreFront(t, h, front)
	h.srv.CredRefusedWindow = 100 * time.Millisecond
	h.srv.credHolds.floor = 1500 * time.Millisecond
	h.srv.credHolds.call = 100 * time.Millisecond
	h.srv.credHolds.wait = 300 * time.Millisecond // the backoff's step, scaled as the TTL is
	ttl := h.srv.credHoldTTL()
	var hang, work []string
	for i := 0; i < n; i++ {
		hang = append(hang, fmt.Sprintf("budget p:gh:a%02d", i))
	}
	for i := 0; i < 10; i++ {
		work = append(work, fmt.Sprintf("budget p:gh:n%02d", i))
	}
	markDue(t, h, append(append([]string{}, hang...), work...)...)
	pass := func() {
		ctx, cancel := context.WithTimeout(context.Background(), 450*time.Millisecond)
		h.srv.credHoldPass(ctx, time.Now())
		cancel()
	}
	renewed := func(hk string) time.Time {
		h.srv.credHolds.mu.Lock()
		defer h.srv.credHolds.mu.Unlock()
		return h.srv.credHolds.renewed[hk]
	}
	// all held: the hung ones lapse first from here on, they lead. Setup, not
	// the test: a call over the 100 ms bound on a loaded runner leaves a key
	// for the next pass, so passes run until every key is held
	unheld := func() string {
		for _, hk := range append(append([]string{}, hang...), work...) {
			if renewed(hk).IsZero() {
				return hk
			}
		}
		return ""
	}
	for setup := time.Now(); ; {
		pass()
		hk := unheld()
		if hk == "" {
			break
		}
		if time.Since(setup) > 5*time.Second {
			t.Fatalf("%s not held by the setup passes", hk)
		}
	}
	front.holdHang.Store(`"budget p:gh:a`)
	logs := captureLogLines(t)
	end := time.Now().Add(3 * ttl)
	for time.Now().Before(end) {
		pass()
		now := time.Now()
		for _, hk := range work {
			if r := renewed(hk); now.Sub(r) > ttl {
				t.Fatalf("%d hung: %s last renewed %v ago, past its TTL %s", n, hk, now.Sub(r), ttl)
			}
		}
		time.Sleep(150 * time.Millisecond)
	}
	if logs.count("did not take the hold on budget p:gh:a") == 0 || logs.count("gw.HoldStale: timed out") == 0 {
		t.Fatalf("no call ran into its own timeout:\n%s", logs.buf.String())
	}
	if logs.count("wait out a call the core did not take — not asserted this pass") == 0 {
		t.Fatalf("no pass left a hold waiting out its backoff:\n%s", logs.buf.String())
	}
	// (a) the core answers them again
	front.holdHang.Store("")
	back := time.Now()
	for time.Since(back) < ttl {
		pass()
		time.Sleep(150 * time.Millisecond)
	}
	for _, hk := range hang {
		if r := renewed(hk); r.Before(back) {
			t.Fatalf("%s: the core answers again since %v ago and it was not renewed within its TTL %s (last %v)", hk, time.Since(back), ttl, r)
		}
	}
}

// TestCredIngressClockReadOrder: a pass that read before the latest one an
// ingress clock was recorded by changes nothing — a late good pass does not
// clear a clock the ingress still runs, and a late ingress pass does not
// start one; the newer pass's word stands.
func TestCredIngressClockReadOrder(t *testing.T) {
	var p credPushState
	t0 := time.Now()
	const hk = "policy x"
	got := p.sawIngress(map[string]int{hk: 400}, t0, t0, time.Minute)
	if !got[hk].Equal(t0) {
		t.Fatalf("the first ingress pass: %v", got)
	}
	p.sawIngress(nil, t0.Add(-time.Second), t0.Add(time.Second), time.Minute) // read before: late
	got = p.sawIngress(map[string]int{hk: 400}, t0.Add(2*time.Second), t0.Add(2*time.Second), time.Minute)
	if !got[hk].Equal(t0) {
		t.Fatalf("a late good pass reset the ingress clock: %v; want %v", got[hk], t0)
	}
	p.sawIngress(nil, t0.Add(3*time.Second), t0.Add(3*time.Second), time.Minute) // newer: the ingress went
	got = p.sawIngress(map[string]int{hk: 400}, t0.Add(time.Second), t0.Add(4*time.Second), time.Minute)
	p.mu.Lock()
	_, kept := p.ingressSince[hk]
	p.mu.Unlock()
	if kept || !got[hk].Equal(t0.Add(4*time.Second)) {
		t.Fatalf("a late ingress pass started a clock (%v) or answered an old one (%v)", kept, got[hk])
	}
}

// TestCredIngressPassWritesBack (H1): the write-back runs after a pass with
// a key the ingress answers — a refusal this replica sees and the shared
// record lost is written back, as after a good pass.
func TestCredIngressPassWritesBack(t *testing.T) {
	h, _, _, _, _ := sessHarness(t)
	front := &coreFront{}
	remoteCoreFront(t, h, front)
	h.srv.CredRefusedWindow = time.Hour
	if _, err := h.srv.pushPass(context.Background()); err != nil {
		t.Fatal(err)
	}
	const real = "budget p:gh:1005"
	front.refuse.Store("p:gh:1005")
	front.ingress.Store(bedrockOnKeyHub)
	moveVersion(t, h.srv.Store, 1)
	for k, v := range map[string]string{PersonBudgetPrefix + "gh:1005": "5h=1k", bedrockOnKeyHub: "on"} {
		if err := h.srv.Store.SetFleetSetting(k, v, time.Now()); err != nil {
			t.Fatal(err)
		}
	}
	ingressPass(t, h, front)
	if all, _ := h.srv.Store.CredRefusedAll(); func() bool { _, ok := all[real]; return !ok }() {
		t.Fatalf("the refusal was never recorded: %v", all)
	}
	if err := h.srv.Store.CredRefusedClear(real, time.Now().Add(time.Second)); err != nil { // the record lost
		t.Fatal(err)
	}
	forgetRead(h)
	ingressPass(t, h, front)
	if all, _ := h.srv.Store.CredRefusedAll(); func() bool { _, ok := all[real]; return !ok }() {
		t.Fatalf("an ingress pass did not write the refusal back: %v", all)
	}
}
