package api

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"crypto/ed25519"
	"encoding/base64"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate/corestore"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate/server"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// The hold after #5896's second review (docs/dev/CRED-GATEWAY.md §5.8
// 「#5896 第二轮核对留下的」): the fleet-wide documents are held first and a
// pass over the cap holds everyone (M1); only the core's own codes are a
// refusal (L1); a write-back never brings back a record the core took, a lift
// never undoes a newer assertion (L4); the TTL has a floor (L6); the pass's
// translation stops with its context (L7); a restarted core is held again on
// the next pass. The api tests run on Postgres too (CCQUOTA_DB_URL).

type holdCall struct {
	hk    string
	scope credgate.PassScope
	ttl   time.Duration
}

func parseHolds(t *testing.T, raw []string) []holdCall {
	t.Helper()
	var out []holdCall
	for _, b := range raw {
		var req struct {
			Args []json.RawMessage `json:"args"`
		}
		if err := json.Unmarshal([]byte(b), &req); err != nil || len(req.Args) != 3 {
			t.Fatalf("a hold call: %s", b)
		}
		var c holdCall
		_ = json.Unmarshal(req.Args[0], &c.hk)
		_ = json.Unmarshal(req.Args[1], &c.scope)
		_ = json.Unmarshal(req.Args[2], &c.ttl)
		out = append(out, c)
	}
	return out
}

// markDue records hks refused since a second ago and forgets the cached read.
func markDue(t *testing.T, h *harness, hks ...string) {
	t.Helper()
	since := time.Now().Add(-time.Second)
	for _, hk := range hks {
		if _, err := h.srv.Store.CredRefusedMark(hk, since); err != nil {
			t.Fatal(err)
		}
	}
	forgetRead(h)
}

func forgetRead(h *harness) {
	h.srv.credEnsured.mu.Lock()
	h.srv.credEnsured.dropAllLocked()
	h.srv.credEnsured.mu.Unlock()
}

// TestCredHoldFleetWideFirst (M1): more due documents than a pass holds one
// by one — 70 person budgets and the mode. The first pass holds everyone
// (credHoldOverKey) and the mode, within the cap; the person budgets rotate,
// so two passes cover them all. Under the cap the fleet-wide hold is lifted.
func TestCredHoldFleetWideFirst(t *testing.T) {
	h, _, _, _, _ := sessHarness(t)
	front := &coreFront{}
	remoteCoreFront(t, h, front)
	h.srv.CredRefusedWindow = 100 * time.Millisecond
	h.srv.credHolds.par = 1 // the calls arrive in the order the pass puts them
	ctx := context.Background()
	var budgets []string
	for i := 0; i < 70; i++ {
		budgets = append(budgets, fmt.Sprintf("budget p:gh:%03d", i))
	}
	mode := "policy " + credgate.PolicyModeKey
	markDue(t, h, append([]string{mode}, budgets...)...)

	h.srv.credHoldPass(ctx, time.Now())
	first := parseHolds(t, front.holdCalls())
	if len(first) > credHoldPerPass {
		t.Fatalf("%d hold calls in one pass; at most %d", len(first), credHoldPerPass)
	}
	if len(first) < 2 || first[0].hk != credHoldOverKey || !first[0].scope.All || first[0].ttl <= 0 || first[1].hk != mode || !first[1].scope.All {
		t.Fatalf("the first pass over the cap: %+v; want the fleet-wide hold, then the mode", first[:min(3, len(first))])
	}
	covered := map[string]bool{}
	for _, c := range first {
		covered[c.hk] = true
	}
	h.srv.credHoldPass(ctx, time.Now())
	second := parseHolds(t, front.holdCalls())
	if second[0].hk != credHoldOverKey {
		t.Fatalf("the second pass: %+v; want the fleet-wide hold first", second[:2])
	}
	for _, c := range second {
		covered[c.hk] = true
	}
	for _, hk := range budgets {
		if !covered[hk] {
			t.Fatalf("%s held in neither of two passes: the order does not rotate", hk)
		}
	}
	// under the cap: no fleet-wide hold, and the one asserted is lifted
	for _, hk := range budgets[:20] {
		if err := h.srv.Store.CredRefusedClear(hk, time.Now().Add(time.Second)); err != nil {
			t.Fatal(err)
		}
	}
	forgetRead(h)
	h.srv.credHoldPass(ctx, time.Now())
	var lifted bool
	for _, c := range parseHolds(t, front.holdCalls()) {
		if c.hk == credHoldOverKey {
			if c.ttl > 0 {
				t.Fatalf("under the cap the fleet-wide hold is asserted again: %+v", c)
			}
			lifted = true
		}
	}
	if !lifted {
		t.Fatal("under the cap the fleet-wide hold is never lifted")
	}
	h.srv.credHolds.mu.Lock()
	defer h.srv.credHolds.mu.Unlock()
	if h.srv.credHolds.held[credHoldOverKey] {
		t.Fatal("the fleet-wide hold is still on this replica's books")
	}
}

// TestCredKeyRefusedCoreCodesOnly (L1): a 400 or a 413 is a refusal only with
// the core's own code; an ingress's (no code) is no answer.
func TestCredKeyRefusedCoreCodesOnly(t *testing.T) {
	for _, c := range []struct {
		u    credgate.Unavailable
		want bool
	}{
		{credgate.Unavailable{Status: http.StatusBadRequest, Code: "args"}, true},
		{credgate.Unavailable{Status: http.StatusBadRequest, Code: "body"}, true},
		{credgate.Unavailable{Status: http.StatusBadRequest}, false},
		{credgate.Unavailable{Status: http.StatusBadRequest, Code: "waf"}, false},
		{credgate.Unavailable{Status: http.StatusRequestEntityTooLarge, Code: "body"}, true},
		{credgate.Unavailable{Status: http.StatusRequestEntityTooLarge}, false},
		{credgate.Unavailable{Status: http.StatusServiceUnavailable, Code: "args"}, false},
	} {
		u := c.u
		if got := credKeyRefused(&u); got != c.want {
			t.Errorf("%d %q: refused %v; want %v", u.Status, u.Code, got, c.want)
		}
		if got := credCoreUnreachable(&u); got == c.want {
			t.Errorf("%d %q: unreachable %v; want %v", u.Status, u.Code, got, !c.want)
		}
	}
	h, _, _, _, _ := sessHarness(t)
	front := &coreFront{}
	remoteCoreFront(t, h, front)
	ctx := context.Background()
	if _, err := h.srv.pushPass(ctx); err != nil {
		t.Fatal(err)
	}
	front.failPush.Store(http.StatusBadRequest) // an ingress's 400: no core code
	moveVersion(t, h.srv.Store, 400)
	if err := h.srv.Store.SetFleetSetting(PersonBudgetPrefix+"gh:1005", "5h=400k", time.Now()); err != nil {
		t.Fatal(err)
	}
	if _, err := h.srv.pushPass(ctx); err == nil {
		t.Fatal("a pass an ingress answered 400: no error; want the core giving no answer")
	}
	if all, _ := h.srv.Store.CredRefusedAll(); len(all) != 0 {
		t.Fatalf("an ingress's 400 counted as a refusal: %v", all)
	}
}

// TestCredHoldWriteBackSkipsTaken (L4): this replica still sees a document
// refused, the shared record lacks it — another replica cleared it, the core
// holds the hub's current body. The hold pass does not write it back; this
// replica's own word on it ends.
func TestCredHoldWriteBackSkipsTaken(t *testing.T) {
	h, _, _, _, _ := sessHarness(t)
	front := &coreFront{}
	remoteCoreFront(t, h, front)
	ctx := context.Background()
	if _, err := h.srv.pushPass(ctx); err != nil {
		t.Fatal(err)
	}
	mode := "policy " + credgate.PolicyModeKey
	// took normally sends the lift in a goroutine. Complete the same RPC
	// here before checking the request log, regardless of scheduling.
	h.srv.credEnsured.mu.Lock()
	h.srv.credEnsured.lift = func(hk string, seen time.Time) { h.srv.credHoldLift(ctx, hk, seen) }
	h.srv.credEnsured.mu.Unlock()
	h.srv.credEnsured.refuse(mode, "an older body", "refused by the test", time.Now().Add(-time.Minute))
	if err := h.srv.Store.CredRefusedClear(mode, time.Now().Add(time.Second)); err != nil { // another replica: the core took it
		t.Fatal(err)
	}
	forgetRead(h)
	h.srv.credHoldPass(ctx, time.Now())
	if all, _ := h.srv.Store.CredRefusedAll(); len(all) != 0 {
		t.Fatalf("a record another replica cleared was written back: %v", all)
	}
	if _, still := h.srv.credEnsured.stillRefused(mode); still {
		t.Fatal("this replica still sees the document refused after the core was seen to take it")
	}
	// Holds and lifts use the same endpoint. Only a negative TTL on the
	// document the core took is a lift.
	calls := parseHolds(t, front.holdCalls())
	if len(calls) != 1 || calls[0].hk != mode || calls[0].ttl >= 0 {
		t.Fatalf("hold calls for a document the core takes: %+v; want one lift of %s", calls, mode)
	}
}

// TestCredHoldLiftKeepsNewer (L4): a lift that saw the core take the document
// before the latest assertion leaves the hold — at the core and on this
// replica's books; a lift that saw it after lifts it.
func TestCredHoldLiftKeepsNewer(t *testing.T) {
	h, _, _, _, _ := sessHarness(t)
	front := &coreFront{}
	remoteCoreFront(t, h, front)
	h.srv.CredRefusedWindow = 100 * time.Millisecond
	ctx := context.Background()
	const hk = "budget p:gh:1005"
	seen := time.Now().Add(-time.Second) // the lifter's look, before the assertion
	markDue(t, h, hk)
	h.srv.credHoldPass(ctx, time.Now())
	held := func() bool {
		h.srv.credHolds.mu.Lock()
		defer h.srv.credHolds.mu.Unlock()
		return h.srv.credHolds.held[hk]
	}
	if !held() {
		t.Fatal("not held past the window")
	}
	front.holdCalls()
	h.srv.credHoldLift(ctx, hk, seen)
	if !held() {
		t.Fatal("a lift older than the assertion forgot the hold")
	}
	h.srv.credHoldLift(ctx, hk, time.Now())
	if held() {
		t.Fatal("a lift newer than the assertion left the hold")
	}
	for _, c := range parseHolds(t, front.holdCalls()) {
		if c.ttl >= 0 {
			t.Fatalf("a lift sent ttl %v; want the negative «seen this long ago»", c.ttl)
		}
	}
}

// TestCredHoldTTLFloor (L6): twice the window, never under three push
// periods.
func TestCredHoldTTLFloor(t *testing.T) {
	s := &Server{}
	for _, c := range []struct{ window, want time.Duration }{
		{time.Second, 3 * CredPushEvery},
		{10 * time.Second, 3 * CredPushEvery},
		{5 * time.Minute, 10 * time.Minute},
		{time.Hour, 2 * time.Hour},
	} {
		s.CredRefusedWindow = c.window
		if got := s.credHoldTTL(); got != c.want {
			t.Errorf("window %s: TTL %s; want %s", c.window, got, c.want)
		}
	}
}

// TestCredHoldPassCancelled (L7): a hold pass whose context is done stops in
// its translation and holds nothing.
func TestCredHoldPassCancelled(t *testing.T) {
	h, _, _, _, _ := sessHarness(t)
	front := &coreFront{}
	remoteCoreFront(t, h, front)
	h.srv.CredRefusedWindow = 100 * time.Millisecond
	markDue(t, h, "budget p:gh:1005")
	logs := captureLogLines(t)
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	h.srv.credHoldPass(ctx, time.Now())
	if n := front.holds.Load(); n != 0 {
		t.Fatalf("%d holds from a cancelled pass", n)
	}
	if logs.count("credgate hold: translate: context canceled") != 1 {
		t.Fatalf("a cancelled pass did not stop in its translation:\n%s", logs.buf.String())
	}
}

// TestCredHoldAfterCoreRestart: a core keeps its holds in memory; a restarted
// one has none, and the hub's next pass holds it again.
func TestCredHoldAfterCoreRestart(t *testing.T) {
	h, _, _, _, _ := sessHarness(t)
	st, err := store.Open(filepath.Join(t.TempDir(), "core.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { st.Close() })
	if err := st.EnsureNodes(); err != nil {
		t.Fatal(err)
	}
	pub, priv, _ := ed25519.GenerateKey(nil)
	now := time.Now()
	if err := st.PutCredgateCaller(corestore.Caller{ID: "hub", PublicKey: base64.StdEncoding.EncodeToString(pub),
		Scopes: credgate.AllScopes, Subjects: credgate.FullRangeSubjects, Enabled: true}, now); err != nil {
		t.Fatal(err)
	}
	key, _, err := credgate.MintCallerKey(st, "hub", nil, now)
	if err != nil {
		t.Fatal(err)
	}
	var mu sync.Mutex
	var lines []string
	logf := func(f string, a ...any) { mu.Lock(); lines = append(lines, fmt.Sprintf(f, a...)); mu.Unlock() }
	held := func() int {
		mu.Lock()
		defer mu.Unlock()
		n := 0
		for _, l := range lines {
			if strings.HasPrefix(l, "credgate: hold budget p:gh:1005") {
				n++
			}
		}
		return n
	}
	var cur atomic.Pointer[server.Server]
	start := func() {
		cur.Store(server.New(server.Config{ID: "credgate-test", Store: st, SessionKey: make([]byte, 32), Logf: logf}))
	}
	start()
	core := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { cur.Load().ServeHTTP(w, r) }))
	t.Cleanup(core.Close)
	rem, err := credgate.NewRemote(credgate.RemoteConfig{URL: core.URL, Key: key, CallerID: "hub", SignKey: priv, Audience: "credgate-test",
		Retries: -1, Timeout: 2 * time.Second, Logf: t.Logf})
	if err != nil {
		t.Fatal(err)
	}
	h.srv.CredRemote = rem
	if err := h.srv.CredRemoteInit(); err != nil {
		t.Fatal(err)
	}
	h.srv.CredRefusedWindow = 100 * time.Millisecond
	ctx := context.Background()
	markDue(t, h, "budget p:gh:1005")
	h.srv.credHoldPass(ctx, time.Now())
	h.srv.credHoldPass(ctx, time.Now())
	if n := held(); n != 1 {
		t.Fatalf("%d fresh holds at the core; want one (asserted again quietly)", n)
	}
	start() // the core restarts: its holds are gone
	h.srv.credHoldPass(ctx, time.Now())
	if n := held(); n != 2 {
		t.Fatalf("after the core restarted the next pass held it %d time(s) in all; want it held again", n)
	}
}
