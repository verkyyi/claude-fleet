package api

import (
	"context"
	"encoding/json"
	"errors"
	"strings"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// credPushPassNow runs one background pass by hand and books it as
// RunCredPush does.
func credPushPassNow(t *testing.T, s *Server) error {
	t.Helper()
	started, gen := time.Now(), s.Store.CredDocsGen()
	refused, err := s.pushPass(context.Background())
	s.credPushed.outcome(refused, err, started, time.Now(), gen, s.Store.CredDocsGen())
	return err
}

// openCredPushAlert is kind's open row on subject core, if any.
func openCredPushAlert(t *testing.T, s *Server, kind string) (string, bool) {
	t.Helper()
	detail, _, ok, err := s.Store.OpenFleetAlert(kind, credPushAlertSubject)
	if err != nil {
		t.Fatal(err)
	}
	return detail, ok
}

// countCredPushAlerts counts kind's rows, open or not.
func countCredPushAlerts(t *testing.T, s *Server, kind string) int {
	t.Helper()
	rows, err := s.Store.FleetAlerts(500)
	if err != nil {
		t.Fatal(err)
	}
	n := 0
	for _, a := range rows {
		if a.Kind == kind {
			n++
		}
	}
	return n
}

// TestCredPushAlertRefused (BREAK-IT credgate-push-refused-silent): a real
// core refuses a shared document (a pool pause whose key is over 512 bytes);
// the alerts tick raises credgate_push_refused once the refusal is
// min(60 s, window/2) old — before the window, when the calls judged by it
// start to fail closed — keeps one row with its detail current, never puts the
// key in the detail or the pushed line, and clears it once the core refuses
// nothing.
func TestCredPushAlertRefused(t *testing.T) {
	h, _, _, _, _ := sessHarness(t)
	remoteCore(t, h)
	h.srv.CredRefusedWindow = 10 * time.Minute // the alert at 60 s, not window/2
	if got := credPushRefusedAlertAfter(h.srv.credRefusedWindow()); got != time.Minute {
		t.Fatalf("alert after %s with a 10 min window; want 1m", got)
	}
	if got := credPushRefusedAlertAfter(80 * time.Second); got != 40*time.Second {
		t.Fatalf("alert after %s with an 80 s window; want 40s", got)
	}
	start := time.Now()
	if err := h.srv.Store.SetFleetSetting(longPoolPause, "on", start); err != nil {
		t.Fatal(err)
	}
	if err := credPushPassNow(t, h.srv); err != nil {
		t.Fatal(err) // a refused key is not a failed pass
	}
	if st := h.srv.CredPushState(time.Now()); st.Refused != 1 {
		t.Fatalf("the core does not refuse the long key: %+v", st)
	}

	h.srv.NodeAlertTick(start, time.Now().Add(30*time.Second))
	if _, ok := openCredPushAlert(t, h.srv, store.AlertCredgatePushRefused); ok {
		t.Fatal("raised 30 s into a refusal; want 60 s")
	}
	h.srv.NodeAlertTick(start, time.Now().Add(61*time.Second))
	detail, ok := openCredPushAlert(t, h.srv, store.AlertCredgatePushRefused)
	if !ok {
		t.Fatal("no credgate_push_refused 61 s into a refusal")
	}
	var d credPushRefusedDetail
	if err := json.Unmarshal([]byte(detail), &d); err != nil || d.Documents != 1 || d.OldestSecs < 60 || d.WindowSecs != 600 {
		t.Fatalf("detail %s (%v)", detail, err)
	}
	h.srv.NodeAlertTick(start, time.Now().Add(120*time.Second))
	detail, _ = openCredPushAlert(t, h.srv, store.AlertCredgatePushRefused)
	d = credPushRefusedDetail{}
	if err := json.Unmarshal([]byte(detail), &d); err != nil || d.OldestSecs < 119 {
		t.Fatalf("detail not kept current: %s", detail)
	}
	if n := countCredPushAlerts(t, h.srv, store.AlertCredgatePushRefused); n != 1 {
		t.Fatalf("%d rows; want one while it lasts", n)
	}
	msg := alertMessage(store.FleetAlert{Kind: store.AlertCredgatePushRefused, Subject: credPushAlertSubject, Detail: detail})
	if strings.Contains(detail, "aaaa") || strings.Contains(msg, "aaaa") || strings.Contains(msg, "pool.paused") {
		t.Fatalf("a key leaks into the alert: %s / %s", detail, msg)
	}
	if !strings.Contains(msg, "refused_stale") || !strings.Contains(msg, "凭据核心拒收 1 份文档") {
		t.Fatalf("pushed line: %s", msg)
	}
	if _, ok := openCredPushAlert(t, h.srv, store.AlertCredgatePushFailing); ok {
		t.Fatal("a refusal raised credgate_push_failing: the core answered")
	}

	if err := h.srv.Store.SetFleetSetting(longPoolPause, "", time.Now()); err != nil {
		t.Fatal(err)
	}
	if err := credPushPassNow(t, h.srv); err != nil {
		t.Fatal(err)
	}
	h.srv.NodeAlertTick(start, time.Now())
	if _, ok := openCredPushAlert(t, h.srv, store.AlertCredgatePushRefused); ok {
		t.Fatal("still open once the core refuses nothing")
	}
}

// TestCredPushAlertFailing: the real core stops; credgate_push_failing is
// raised once the push has not reached it for 2 minutes — not on a restart's
// few failed passes — with the run and the outage in its detail, and cleared
// by the first good pass once the core is back. A pusher that never had a
// good pass counts from when the alerts began.
func TestCredPushAlertFailing(t *testing.T) {
	h, _, _, _, _ := sessHarness(t)
	c, rem := newRestartableCore(t, nil)
	rehandle(t, h, func() { h.srv.CredRemote = rem })
	start := time.Now()
	if err := credPushPassNow(t, h.srv); err != nil {
		t.Fatal(err)
	}
	c.stop()
	for i := 0; i < 3; i++ {
		if err := credPushPassNow(t, h.srv); err == nil {
			t.Fatal("a pass with the core gone went through")
		}
	}
	h.srv.NodeAlertTick(start, time.Now().Add(90*time.Second))
	if _, ok := openCredPushAlert(t, h.srv, store.AlertCredgatePushFailing); ok {
		t.Fatal("raised 90 s into an outage; want 2 min")
	}
	h.srv.NodeAlertTick(start, time.Now().Add(3*time.Minute))
	detail, ok := openCredPushAlert(t, h.srv, store.AlertCredgatePushFailing)
	if !ok {
		t.Fatal("no credgate_push_failing 3 min into an outage")
	}
	var d credPushFailingDetail
	if err := json.Unmarshal([]byte(detail), &d); err != nil || d.Cause != "unreachable" || d.Failures != 3 || d.DownSecs < 179 || d.LastGood.IsZero() {
		t.Fatalf("detail %s (%v)", detail, err)
	}
	if msg := alertMessage(store.FleetAlert{Kind: store.AlertCredgatePushFailing, Subject: credPushAlertSubject, Detail: detail}); !strings.Contains(msg, "推不到凭据核心") || !strings.Contains(msg, "3 passes failed") {
		t.Fatalf("pushed line: %s", msg)
	}
	if _, ok := openCredPushAlert(t, h.srv, store.AlertCredgatePushRefused); ok {
		t.Fatal("an outage raised credgate_push_refused")
	}

	c.start()
	if err := credPushPassNow(t, h.srv); err != nil {
		t.Fatal(err)
	}
	h.srv.NodeAlertTick(start, time.Now())
	if _, ok := openCredPushAlert(t, h.srv, store.AlertCredgatePushFailing); ok {
		t.Fatal("still open after a good pass")
	}

	// never a good pass: counted from the alerts' start, not the zero time
	h2, _, _, _, _ := sessHarness(t)
	c2, rem2 := newRestartableCore(t, nil)
	rehandle(t, h2, func() { h2.srv.CredRemote = rem2 })
	c2.stop()
	if err := credPushPassNow(t, h2.srv); err == nil {
		t.Fatal("a pass with the core gone went through")
	}
	since := time.Now()
	h2.srv.CredPushAlertTick(since, since.Add(time.Minute))
	if _, ok := openCredPushAlert(t, h2.srv, store.AlertCredgatePushFailing); ok {
		t.Fatal("raised a minute after the alerts began: the zero time was read as the last good pass")
	}
	h2.srv.CredPushAlertTick(since, since.Add(3*time.Minute))
	if _, ok := openCredPushAlert(t, h2.srv, store.AlertCredgatePushFailing); !ok {
		t.Fatal("no alert 3 min after the alerts began with no good pass")
	}
}

// TestCredPushAlertEmbeddedNothing: an embedded hub reads no push state and
// raises nothing, whatever the time.
func TestCredPushAlertEmbeddedNothing(t *testing.T) {
	h, _, _, _, _ := sessHarness(t)
	now := time.Now()
	h.srv.CredPushAlertTick(now.Add(-time.Hour), now.Add(time.Hour))
	h.srv.NodeAlertTick(now.Add(-time.Hour), now.Add(time.Hour))
	for _, k := range []string{store.AlertCredgatePushRefused, store.AlertCredgatePushFailing, store.AlertCredgatePushIngress} {
		if n := countCredPushAlerts(t, h.srv, k); n != 0 {
			t.Fatalf("embedded raised %s", k)
		}
	}
}

// TestCredPushAlertIngress (#5909 review): what stands in front of the core
// answers one key 400 with no core code — every pass fails, yet the core is
// reached. After 2 minutes credgate_push_ingress names that key; never
// credgate_push_failing's «cannot reach the core», nor credgate_push_refused
// (no core refused anything). A good pass clears it.
func TestCredPushAlertIngress(t *testing.T) {
	h, _, _, _, _ := sessHarness(t)
	front := &coreFront{}
	remoteCoreFront(t, h, front)
	start := time.Now()
	if err := credPushPassNow(t, h.srv); err != nil {
		t.Fatal(err)
	}
	front.ingress.Store(bedrockOnKeyHub)
	if err := h.srv.Store.SetFleetSetting(bedrockOnKeyHub, "on", time.Now()); err != nil {
		t.Fatal(err)
	}
	for i := 0; i < 3; i++ {
		var ci *credIngress
		if err := credPushPassNow(t, h.srv); !errors.As(err, &ci) {
			t.Fatalf("pass %d: %v; want the ingress's refusal", i, err)
		}
	}
	if st := h.srv.CredPushState(time.Now()); st.Down || len(st.Ingress) != 1 || st.Ingress[0] != "policy "+bedrockOnKeyHub {
		t.Fatalf("state %+v", st)
	}
	h.srv.NodeAlertTick(start, time.Now().Add(90*time.Second))
	if _, ok := openCredPushAlert(t, h.srv, store.AlertCredgatePushIngress); ok {
		t.Fatal("raised 90 s in; want 2 min")
	}
	h.srv.NodeAlertTick(start, time.Now().Add(3*time.Minute))
	detail, ok := openCredPushAlert(t, h.srv, store.AlertCredgatePushIngress)
	if !ok {
		t.Fatal("no credgate_push_ingress 3 min into an ingress refusal")
	}
	var d credPushIngressDetail
	if err := json.Unmarshal([]byte(detail), &d); err != nil || len(d.Keys) != 1 || d.Keys[0] != "policy "+bedrockOnKeyHub || d.OldestSecs < 179 {
		t.Fatalf("detail %s (%v)", detail, err)
	}
	msg := alertMessage(store.FleetAlert{Kind: store.AlertCredgatePushIngress, Subject: credPushAlertSubject, Detail: detail})
	if !strings.Contains(msg, "核心前面的入口") || !strings.Contains(msg, bedrockOnKeyHub) || !strings.Contains(msg, "WARNING credgate push") {
		t.Fatalf("pushed line: %s", msg)
	}
	for _, k := range []string{store.AlertCredgatePushFailing, store.AlertCredgatePushRefused} {
		if _, ok := openCredPushAlert(t, h.srv, k); ok {
			t.Fatalf("an ingress refusal raised %s", k)
		}
	}
	// the ingress lets the keys through, then the core goes: the trouble is
	// credgate_push_failing's now — the ingress alert does not hang on
	// (#5909 last review)
	gen := h.srv.Store.CredDocsGen()
	for i := 0; i < credPushAlertHoldPasses; i++ {
		h.srv.credPushed.outcome(nil, &credDown{errors.New("core gone")}, time.Now(), time.Now(), gen, gen)
	}
	h.srv.NodeAlertTick(start, time.Now().Add(4*time.Minute))
	if _, ok := openCredPushAlert(t, h.srv, store.AlertCredgatePushIngress); ok {
		t.Fatal("the ingress alert still open with the core gone")
	}
	if detail, ok := openCredPushAlert(t, h.srv, store.AlertCredgatePushFailing); !ok || !strings.Contains(detail, `"unreachable"`) {
		t.Fatalf("no unreachable alert with the core gone: %s %v", detail, ok)
	}

	front.ingress.Store("")
	if err := credPushPassNow(t, h.srv); err != nil {
		t.Fatal(err)
	}
	h.srv.NodeAlertTick(start, time.Now())
	if _, ok := openCredPushAlert(t, h.srv, store.AlertCredgatePushIngress); ok {
		t.Fatal("still open after a good pass")
	}
}

// A refusal that drops out of the count between two failed passes (an
// ingress failing every pass, the refusal's memory older than the slowest
// retry) does not clear the refused alert: only a good pass seeing nothing
// refused does (#5909 review, low).
func TestCredRefusedAlertHoldsAcrossFailedPasses(t *testing.T) {
	h, _, _, _, _ := sessHarness(t)
	front := &coreFront{}
	remoteCoreFront(t, h, front)
	h.srv.CredRefusedWindow = 2 * time.Second // the alert at 1 s
	start := time.Now()
	if err := h.srv.Store.SetFleetSetting(longPoolPause, "on", start); err != nil {
		t.Fatal(err)
	}
	front.ingress.Store(bedrockOnKeyHub)
	if err := h.srv.Store.SetFleetSetting(bedrockOnKeyHub, "on", start); err != nil {
		t.Fatal(err)
	}
	_ = credPushPassNow(t, h.srv) // fails on the ingress key; the long key refused by the core
	h.srv.NodeAlertTick(start, time.Now().Add(1500*time.Millisecond))
	if _, ok := openCredPushAlert(t, h.srv, store.AlertCredgatePushRefused); !ok {
		t.Fatalf("no refused alert: %+v", h.srv.CredPushState(time.Now().Add(1500*time.Millisecond)))
	}
	// past the refusal's memory, no pass in between: the count is 0, the
	// passes still failing — the alert stays
	h.srv.NodeAlertTick(start, time.Now().Add(credRefusedTTL+time.Second))
	detail, ok := openCredPushAlert(t, h.srv, store.AlertCredgatePushRefused)
	if !ok {
		t.Fatal("the refused alert cleared between two failed passes")
	}
	// …but it no longer says the last count and age (#5909 last review)
	var d credPushRefusedDetail
	if err := json.Unmarshal([]byte(detail), &d); err != nil || !d.Settling || d.Documents != 0 || d.OldestSecs != 0 {
		t.Fatalf("detail with nothing refused now: %s (%v)", detail, err)
	}
	if msg := alertMessage(store.FleetAlert{Kind: store.AlertCredgatePushRefused, Subject: credPushAlertSubject, Detail: detail}); !strings.Contains(msg, "眼下没拒收") {
		t.Fatalf("pushed line while settling: %s", msg)
	}
	// refused again, not yet past the threshold (a wider window now): the
	// open row says the real count again, not settling (#5912 review)
	h.srv.CredRefusedWindow = 10 * time.Minute
	_ = credPushPassNow(t, h.srv)
	h.srv.NodeAlertTick(start, time.Now())
	detail, _ = openCredPushAlert(t, h.srv, store.AlertCredgatePushRefused)
	d = credPushRefusedDetail{}
	if err := json.Unmarshal([]byte(detail), &d); err != nil || d.Settling || d.Documents != 1 {
		t.Fatalf("detail refused again after settling: %s (%v)", detail, err)
	}
	front.ingress.Store("")
	if err := h.srv.Store.SetFleetSetting(longPoolPause, "", time.Now()); err != nil {
		t.Fatal(err)
	}
	if err := credPushPassNow(t, h.srv); err != nil {
		t.Fatal(err)
	}
	h.srv.NodeAlertTick(start, time.Now())
	if _, ok := openCredPushAlert(t, h.srv, store.AlertCredgatePushRefused); ok {
		t.Fatal("still open after a good pass with nothing refused")
	}
}

// An ingress refusing some keys and the core timing out other calls, pass
// after pass (#5912 review): credgate_push_ingress and credgate_push_failing
// each stay open across the other's passes — one row each, not one per
// round, so the admins are pushed once — and each closes only once its own
// kind of failure has stopped for credPushAlertHoldPasses passes and
// credPushAlertHold. The passes come as production spaces them (#5912
// second review): a backoff up to CredPushEvery plus the pass's own time —
// from one call's timeout up to a whole pass of them (30 s) — so one kind
// recurs every 70–120 s, past a hold by time alone.
func TestCredPushAlertsAlternatingFailures(t *testing.T) {
	for _, step := range []time.Duration{CredPushEvery + credPushTimeout, 2 * CredPushEvery} {
		t.Run(step.String(), func(t *testing.T) {
			h, _, _, _, _ := sessHarness(t)
			front := &coreFront{}
			remoteCoreFront(t, h, front)
			p := &h.srv.credPushed
			gen := h.srv.Store.CredDocsGen()
			t0 := time.Now()
			p.outcome(nil, nil, t0, t0, gen, gen)
			keys := map[string]int{"policy " + bedrockOnKeyHub: 400}
			p.sawIngress(keys, t0, t0, time.Hour)
			pass := func(at time.Time, ingress bool) {
				var err error = &credDown{errors.New("core timed out")}
				if ingress {
					err = &credIngress{keys: keys}
				}
				p.outcome(nil, err, at, at, gen, gen)
				h.srv.CredPushAlertTick(t0, at)
			}
			at := t0.Add(3 * time.Minute)
			for i := 0; i < 20; i++ {
				pass(at, i%2 == 0)
				at = at.Add(step)
			}
			for _, k := range []string{store.AlertCredgatePushIngress, store.AlertCredgatePushFailing} {
				if n := countCredPushAlerts(t, h.srv, k); n != 1 {
					t.Fatalf("%s: %d rows over 20 alternating passes %v apart; want one held open", k, n, step)
				}
				if _, ok := openCredPushAlert(t, h.srv, k); !ok {
					t.Fatalf("%s closed while its failures still come", k)
				}
			}
			// two ingress passes in a row between outages: still held
			pass(at, true)
			at = at.Add(step)
			pass(at, true)
			at = at.Add(step)
			pass(at, false)
			at = at.Add(step)
			if n := countCredPushAlerts(t, h.srv, store.AlertCredgatePushFailing); n != 1 {
				t.Fatalf("credgate_push_failing: %d rows after two ingress passes in a row", n)
			}
			// the core answers again, the ingress still refuses: failing closes
			// after the hold (passes and time), ingress stays
			closed := 0
			for i := 1; i <= credPushAlertHoldPasses+3; i++ {
				pass(at, true)
				at = at.Add(step)
				if _, ok := openCredPushAlert(t, h.srv, store.AlertCredgatePushFailing); !ok && closed == 0 {
					closed = i
				}
			}
			if closed < credPushAlertHoldPasses {
				t.Fatalf("credgate_push_failing closed after %d ingress pass(es); want at least %d", closed, credPushAlertHoldPasses)
			}
			if _, ok := openCredPushAlert(t, h.srv, store.AlertCredgatePushIngress); !ok {
				t.Fatal("credgate_push_ingress closed while the ingress still refuses")
			}
			// the ingress lets them through, the core goes: ingress closes after the hold
			for i := 0; i < credPushAlertHoldPasses+3; i++ {
				pass(at, false)
				at = at.Add(step)
			}
			if _, ok := openCredPushAlert(t, h.srv, store.AlertCredgatePushIngress); ok {
				t.Fatal("credgate_push_ingress still open past the hold with only the core failing")
			}
			if n := countCredPushAlerts(t, h.srv, store.AlertCredgatePushFailing); n != 2 {
				t.Fatalf("credgate_push_failing: %d rows; want the first and one for the new outage", n)
			}
		})
	}
}

// Fast retries (passes seconds apart) do not close a held alert either: the
// hold is by time too.
func TestCredPushAlertHoldByTime(t *testing.T) {
	h, _, _, _, _ := sessHarness(t)
	front := &coreFront{}
	remoteCoreFront(t, h, front)
	p := &h.srv.credPushed
	gen := h.srv.Store.CredDocsGen()
	t0 := time.Now()
	p.outcome(nil, nil, t0, t0, gen, gen)
	at := t0.Add(3 * time.Minute)
	p.outcome(nil, &credDown{errors.New("core timed out")}, at, at, gen, gen)
	h.srv.CredPushAlertTick(t0, at)
	if _, ok := openCredPushAlert(t, h.srv, store.AlertCredgatePushFailing); !ok {
		t.Fatal("no credgate_push_failing three minutes into the outage")
	}
	keys := map[string]int{"policy " + bedrockOnKeyHub: 400}
	p.sawIngress(keys, at, at, time.Hour)
	for i := 0; i < 2*credPushAlertHoldPasses; i++ {
		at = at.Add(time.Second)
		p.outcome(nil, &credIngress{keys: keys}, at, at, gen, gen)
		h.srv.CredPushAlertTick(t0, at)
	}
	if _, ok := openCredPushAlert(t, h.srv, store.AlertCredgatePushFailing); !ok {
		t.Fatal("credgate_push_failing closed by passes seconds apart")
	}
	at = at.Add(credPushAlertHold)
	p.outcome(nil, &credIngress{keys: keys}, at, at, gen, gen)
	h.srv.CredPushAlertTick(t0, at)
	if _, ok := openCredPushAlert(t, h.srv, store.AlertCredgatePushFailing); ok {
		t.Fatal("credgate_push_failing still open past the hold with only the ingress failing")
	}
}
