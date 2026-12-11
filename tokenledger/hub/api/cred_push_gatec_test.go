package api

import (
	"context"
	"net/http"
	"testing"
	"time"
)

// #5900's second review left one low open: with the gate on, a key an
// ingress (a WAF) keeps answering for — no core code — turned every gated
// admin write into a 503 and an undo, though the write never touched it; and
// every pass wrote one line per such key.

// TestCredPushGateUnrelatedIngress: an ingress answers for one shared
// document. A gated write of another key answers 200 and stands; a write of
// that very key is undone and answers 503 (the core never saw it).
func TestCredPushGateUnrelatedIngress(t *testing.T) {
	h, _, _ := policyRig(t)
	front := &coreFront{}
	remoteCoreFront(t, h, front)
	if code, out := h.post(t, "/v1/fleet/settings", map[string]any{"key": TrialCredAllowKey, "value": `"*"`}); code != http.StatusOK {
		t.Fatal(code, out)
	}
	front.ingress.Store(TrialCredAllowKey)
	if err := h.srv.Store.SetFleetSetting(TrialCredAllowKey, `[]`, time.Now()); err != nil { // the ingress now answers for it
		t.Fatal(err)
	}
	key := PersonBudgetPrefix + "gh:9998"
	if code, out := h.post(t, "/v1/fleet/settings", map[string]any{"key": key, "value": "5h=1k"}); code != http.StatusOK {
		t.Fatalf("an unrelated write while an ingress answers for another document: %d %v; want 200", code, out)
	}
	if settings, _ := h.srv.Store.FleetSettings(); settings[key] == "" {
		t.Fatalf("the unrelated write was undone: %q", settings[key])
	}
	code, out := h.post(t, "/v1/fleet/settings", map[string]any{"key": TrialCredAllowKey, "value": `["00000000-0000-4000-8000-000000000000"]`})
	if code != http.StatusServiceUnavailable || out["error"] != CredgatePushFailed {
		t.Fatalf("a write of the document the ingress answers for: %d %v; want 503", code, out)
	}
	if settings, _ := h.srv.Store.FleetSettings(); settings[TrialCredAllowKey] != `[]` {
		t.Fatalf("the write the core never saw stayed: %q", settings[TrialCredAllowKey])
	}
}

// TestCredIngressLogPerKey: a key an ingress keeps answering for is logged
// once when it appears and once when it passes the window, not once a pass;
// a key that goes and comes back is logged again at once.
func TestCredIngressLogPerKey(t *testing.T) {
	h, _, _ := policyRig(t)
	front := &coreFront{}
	remoteCoreFront(t, h, front)
	h.srv.CredRefusedWindow = 300 * time.Millisecond
	if err := h.srv.Store.SetFleetSetting(TrialCredAllowKey, `"*"`, time.Now()); err != nil {
		t.Fatal(err)
	}
	logs := captureLogLines(t)
	front.ingress.Store(TrialCredAllowKey)
	pass := func() {
		t.Helper()
		if _, err := h.srv.pushPass(context.Background()); err == nil {
			t.Fatal("a pass with a key the ingress answers went through")
		}
	}
	const skipped, warned = "by what stands in front of the core (no core code) — skipped this pass", "WARNING credgate push: policy " + TrialCredAllowKey
	for i := 0; i < 5; i++ {
		pass()
	}
	if n := logs.count(skipped); n != 1 {
		t.Fatalf("5 passes within the window: %d lines; want 1", n)
	}
	time.Sleep(400 * time.Millisecond)
	for i := 0; i < 5; i++ {
		pass()
	}
	if n := logs.count(warned); n != 1 {
		t.Fatalf("5 passes past the window: %d WARNING lines; want 1", n)
	}
	if n := logs.count(skipped); n != 1 {
		t.Fatalf("past the window the plain line came again: %d", n)
	}
	// the ingress lets it through: a good pass forgets the key; it comes back
	front.ingress.Store("")
	if _, err := h.srv.pushPass(context.Background()); err != nil {
		t.Fatal(err)
	}
	front.ingress.Store(TrialCredAllowKey)
	if err := h.srv.Store.SetFleetSetting(TrialCredAllowKey, `[]`, time.Now()); err != nil {
		t.Fatal(err)
	}
	pass()
	if n := logs.count(skipped); n != 2 {
		t.Fatalf("a key that went and came back: %d plain lines; want 2", n)
	}
}

// TestCredIngressLogDue: the limiter by itself — once a key per
// credIngressLogEvery, and the WARNING once more when the key passes the
// window.
func TestCredIngressLogDue(t *testing.T) {
	var p credPushState
	t0 := time.Unix(1_000_000, 0)
	steps := []struct {
		after time.Duration
		warn  bool
		due   bool
	}{
		{0, false, true},
		{time.Second, false, false},
		{2 * time.Second, true, true}, // passed the window
		{3 * time.Second, true, false},
		{credIngressLogEvery + time.Second, true, false},
		{credIngressLogEvery + 3 * time.Second, true, true},
	}
	for i, s := range steps {
		if got := p.credIngressLogDue("policy k", s.warn, t0.Add(s.after)); got != s.due {
			t.Fatalf("step %d (+%s warn=%v): due %v, want %v", i, s.after, s.warn, got, s.due)
		}
	}
	if !p.credIngressLogDue("policy other", false, t0) {
		t.Fatal("another key is limited by the first")
	}
}
