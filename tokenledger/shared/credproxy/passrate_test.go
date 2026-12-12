package credproxy

import (
	"net/http"
	"strings"
	"testing"
	"time"
)

// claude-fleet#5927: the per-pass limit counts the RESOLVED pass — the same
// pass as Bearer or as X-Api-Key spends one bucket, another pass is untouched,
// a made-up pass makes no bucket, the bucket refills with time, and no rate
// configured means no limiter at all.
func TestPassRateLimit(t *testing.T) {
	h := newHarness(t, false, nil)
	h.p.limit = newPassLimiter(1, 3)
	a, b := PassPrefix+"alice", PassPrefix+"bob"
	h.hub.set(func() { h.hub.bind[a], h.hub.bind[b] = "acct-a", "acct-b" })
	path := "/v1/proxy/anthropic/v1/messages"
	viaKey := func(pass string) (int, string) { return h.do(t, path, "", `{}`, map[string]string{"X-Api-Key": pass}) }
	for i, f := range []func() (int, string){
		func() (int, string) { return h.do(t, path, a, `{}`, nil) },
		func() (int, string) { return viaKey(a) },
		func() (int, string) { return h.do(t, path, a, `{}`, nil) },
	} {
		if st, body := f(); st != http.StatusOK {
			t.Fatalf("request %d within the burst → %d %s", i, st, body)
		}
	}
	st, body := viaKey(a)
	if st != http.StatusTooManyRequests || !strings.Contains(body, PassRateLimited) || !strings.Contains(body, "rate_limit_error") {
		t.Fatalf("4th request (X-Api-Key, same pass) → %d %s; want 429 %s", st, body, PassRateLimited)
	}
	if st, body := h.do(t, path, b, `{}`, nil); st != http.StatusOK {
		t.Fatalf("another pass → %d %s; want 200 (its own bucket)", st, body)
	}
	for i := 0; i < 5; i++ {
		if st, _ := h.do(t, path, PassPrefix+"made-up", `{}`, nil); st != http.StatusForbidden {
			t.Fatalf("made-up pass → %d; want 403", st)
		}
	}
	h.p.limit.mu.Lock()
	n := len(h.p.limit.b)
	h.p.limit.mu.Unlock()
	if n != 2 {
		t.Fatalf("%d buckets; want 2 (a made-up pass makes none)", n)
	}
	if n := h.upstreamCount(); n != 4 {
		t.Fatalf("upstream saw %d; want 4 (the refused one never left)", n)
	}
	h.tick(1100 * time.Millisecond)
	if st, body := h.do(t, path, a, `{}`, nil); st != http.StatusOK {
		t.Fatalf("after a second → %d %s; want 200", st, body)
	}
	h.mu.Lock()
	audit := strings.Join(h.audit, "\n")
	h.mu.Unlock()
	if !strings.Contains(audit, PassRateLimited) {
		t.Fatalf("no audit line names %s:\n%s", PassRateLimited, audit)
	}
	if newPassLimiter(0, 40) != nil {
		t.Fatal("rate 0 made a limiter")
	}
	if p, _ := New(Config{Resolver: h.hub, Direct: true}); p.limit != nil {
		t.Fatal("a proxy with no PassRate has a limiter")
	}
}

func TestPassLimiterRetryAfterAndSweep(t *testing.T) {
	l := newPassLimiter(2, 1)
	t0 := time.Unix(1000, 0)
	if ok, _ := l.take("k", t0); !ok {
		t.Fatal("first take refused")
	}
	ok, wait := l.take("k", t0)
	if ok || wait != 500*time.Millisecond || retryAfter(wait) != "1" {
		t.Fatalf("second take: ok=%v wait=%s (%s); want refused, 500ms, Retry-After 1", ok, wait, retryAfter(wait))
	}
	l.take("other", t0.Add(10*time.Minute))
	if _, ok := l.b["k"]; ok {
		t.Fatal("an idle full bucket survived the sweep")
	}
}

// A resolve answer may carry the pass's own limit (a service's standing pass,
// fleet.svc.<name>.pass_rate): that pass runs at it even on a proxy with no
// limit of its own, while a pass whose answer carries none stays unlimited.
func TestPassRateFromAnswer(t *testing.T) {
	h := newHarness(t, false, nil)
	if h.p.limit != nil {
		t.Fatal("the harness proxy has a replica-wide limit")
	}
	svc, person := PassPrefix+"svc", PassPrefix+"person"
	h.hub.set(func() {
		h.hub.bind[svc], h.hub.bind[person] = "acct-s", "acct-p"
		h.hub.rates = map[string][2]float64{svc: {1, 2}}
	})
	path := "/v1/proxy/anthropic/v1/messages"
	for i := 0; i < 2; i++ {
		if st, body := h.do(t, path, svc, `{}`, nil); st != http.StatusOK {
			t.Fatalf("request %d within the answer's burst → %d %s", i, st, body)
		}
	}
	if st, body := h.do(t, path, svc, `{}`, nil); st != http.StatusTooManyRequests || !strings.Contains(body, PassRateLimited) {
		t.Fatalf("3rd request over the answer's 1/2 → %d %s; want 429", st, body)
	}
	for i := 0; i < 10; i++ {
		if st, body := h.do(t, path, person, `{}`, nil); st != http.StatusOK {
			t.Fatalf("a pass with no limit of its own, request %d → %d %s", i, st, body)
		}
	}
	h.tick(1100 * time.Millisecond)
	if st, body := h.do(t, path, svc, `{}`, nil); st != http.StatusOK {
		t.Fatalf("after a second → %d %s; want 200 (refilled at the answer's rate)", st, body)
	}
}

func TestAnswerLimitBurstDefault(t *testing.T) {
	if r, b := answerLimit(Resolution{PassRate: 2.5}); r != 2.5 || b != 3 {
		t.Fatalf("no burst: %v/%v; want 2.5/3", r, b)
	}
	if r, _ := answerLimit(Resolution{PassRate: 1e-12, PassBurst: 1}); r != minAnswerRate {
		t.Fatalf("a tiny answer rate ran at %v; want the floor %v (a Duration overflows below it)", r, minAnswerRate)
	}
	if r, b := answerLimit(Resolution{}); r != 0 || b != 0 {
		t.Fatalf("no rate: %v/%v", r, b)
	}
	l := &passLimiter{b: map[string]*bucket{}}
	t0 := time.Unix(1000, 0)
	for i := 0; i < 4; i++ {
		l.takeAt("k", t0, 1, 4)
	}
	if ok, _ := l.takeAt("k", t0, 1, 4); ok {
		t.Fatal("5th take within a 4 burst went through")
	}
	// a smaller burst than the bucket holds applies at once
	l.takeAt("j", t0, 1, 10)
	l.takeAt("j", t0, 1, 1) // 9 left, capped to 1, spent
	if ok, _ := l.takeAt("j", t0, 1, 1); ok {
		t.Fatal("a lowered burst did not cap the bucket")
	}
}
