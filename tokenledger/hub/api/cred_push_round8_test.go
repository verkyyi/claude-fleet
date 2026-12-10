package api

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net/http"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// The review of #5894 after its merge (docs/dev/CRED-GATEWAY.md §5.8, M1's
// live passes and R1–R7): a refusal past the window revokes the live passes
// it judges, once, in the scope a new call's fail-closed has; the refusal
// clock keeps the earliest time and is written again when its write failed;
// an ensure clears only a refusal recorded before it read; the ack path's
// "before" is read before the write; a hung core ends a dispatch tick early;
// the shared record is read at most once a second, once at a time. The api
// tests run on Postgres too (the tokenledger-pg leg, CCQUOTA_DB_URL).

// TestCredRefusedMarkKeepsEarliest (R4): the record keeps the earliest time
// any replica saw — a later mark leaves it, an earlier one lowers it.
func TestCredRefusedMarkKeepsEarliest(t *testing.T) {
	h, _, _, _, _ := sessHarness(t)
	remoteCore(t, h)
	if err := h.srv.CredRemoteInit(); err != nil {
		t.Fatal(err)
	}
	st := h.srv.Store
	t0 := time.Now().Truncate(time.Microsecond)
	const hk = "policy " + credgate.PolicyModeKey
	for i, c := range []struct{ at, want time.Time }{
		{t0, t0},
		{t0.Add(time.Minute), t0},
		{t0.Add(-time.Minute), t0.Add(-time.Minute)},
		{t0, t0.Add(-time.Minute)},
	} {
		got, err := st.CredRefusedMark(hk, c.at)
		if err != nil {
			t.Fatal(err)
		}
		if !got.Equal(c.want) {
			t.Fatalf("mark %d at %s: the record says %s; want %s", i, c.at, got, c.want)
		}
	}
	all, err := st.CredRefusedAll()
	if err != nil || !all[hk].Equal(t0.Add(-time.Minute)) {
		t.Fatalf("the record: %v %v", all, err)
	}
}

// failMarkDB is the shared record whose first fails marks fail.
type failMarkDB struct {
	credRefusedDB
	fails atomic.Int64
	reads atomic.Int64
	gate  chan struct{} // when set, each read waits for it
}

func (f *failMarkDB) CredRefusedMark(hk string, at time.Time) (time.Time, error) {
	if f.fails.Add(-1) >= 0 {
		return at, errors.New("the database is away (test)")
	}
	return f.credRefusedDB.CredRefusedMark(hk, at)
}

func (f *failMarkDB) CredRefusedAll() (map[string]time.Time, error) {
	f.reads.Add(1)
	if f.gate != nil {
		<-f.gate
	}
	return f.credRefusedDB.CredRefusedAll()
}

// TestCredRefusedClockWriteFailed (R1): the refusal's write fails; this
// replica still sees the key refused, so the next call past the record
// writes it again with this replica's start — the window runs from the
// first refusal, the clock never restarts — and fails closed on time.
func TestCredRefusedClockWriteFailed(t *testing.T) {
	h, _, _, _, _ := sessHarness(t)
	front := &coreFront{}
	remoteCoreFront(t, h, front)
	const window = 600 * time.Millisecond
	h.srv.CredRefusedWindow = window
	db := &failMarkDB{credRefusedDB: h.srv.Store}
	db.fails.Store(1)
	h.srv.credEnsured.mu.Lock()
	h.srv.credEnsured.db = db
	h.srv.credEnsured.mu.Unlock()
	front.refuse.Store(credgate.PolicyModeKey)
	ctx := context.Background()
	t0 := time.Now()
	if err := h.srv.credDocsEnsure(ctx, "gh:1005", "mac-d"); err != nil {
		t.Fatalf("within the window: %v", err)
	}
	if all, _ := h.srv.Store.CredRefusedAll(); len(all) != 0 {
		t.Fatalf("the failed write recorded %v", all)
	}
	time.Sleep(time.Until(t0.Add(window + 150*time.Millisecond)))
	var stale *credStaleRefused
	if err := h.srv.credDocsEnsure(ctx, "gh:1005", "mac-d"); !errors.As(err, &stale) {
		t.Fatalf("past the first refusal's window, its write failed: %v; want refused_stale", err)
	}
	all, _ := h.srv.Store.CredRefusedAll()
	since, ok := all["policy "+credgate.PolicyModeKey]
	if !ok || since.After(t0.Add(100*time.Millisecond)) {
		t.Fatalf("written again at %v (ok %v); want this replica's start, about %v", since, ok, t0)
	}
}

// TestCredTookKeepsNewerRefusal (R2): an ensure that read before another
// replica recorded a refusal (of a newer body) and saw the core hold the
// body it read clears only what was recorded before its read.
func TestCredTookKeepsNewerRefusal(t *testing.T) {
	h, _, _, _, _ := sessHarness(t)
	remoteCore(t, h)
	if err := h.srv.CredRemoteInit(); err != nil {
		t.Fatal(err)
	}
	const hk = "policy " + credgate.PolicyModeKey
	e := &h.srv.credEnsured
	read := time.Now()
	e.mu.Lock()
	e.sinceLocked(hk, read.Add(-time.Minute)) // this replica's own older refusal
	e.mu.Unlock()
	time.Sleep(2 * time.Millisecond)
	other := time.Now()
	if _, err := h.srv.Store.CredRefusedMark(hk, other); err != nil { // the other replica, after the read
		t.Fatal(err)
	}
	e.took(hk, read)
	all, _ := h.srv.Store.CredRefusedAll()
	if _, ok := all[hk]; !ok {
		t.Fatal("an ensure that read before it cleared the other replica's newer refusal")
	}
	e.mu.Lock()
	e.sinceLocked(hk, read)
	e.mu.Unlock()
	e.took(hk, time.Now())
	if all, _ := h.srv.Store.CredRefusedAll(); len(all) != 0 {
		t.Fatalf("an ensure that read after it left %v", all)
	}
}

// TestCredAckRacesPusher (R3): with the pusher running — woken by each write
// — every ack write the core refuses answers 202: the refused bodies are
// read before the write, so a pass landing between the commit and the
// answer does not make the write's own refusal look older than it.
func TestCredAckRacesPusher(t *testing.T) {
	h, _, _ := policyRig(t)
	onList(t, h, pBob, "bob")
	if code, out := h.post(t, OrgsPath, map[string]any{"org_id": "acme"}); code != 200 {
		t.Fatal(code, out)
	}
	if code, out := h.post(t, OrgMembersPath, map[string]any{"principal": pBob, "org_id": "acme"}); code != 200 {
		t.Fatal(code, out)
	}
	front := &coreFront{}
	remoteCoreFront(t, h, front)
	if _, err := h.srv.pushPass(context.Background()); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() { defer close(done); h.srv.RunCredPush(ctx) }()
	defer func() { cancel(); <-done }()
	front.refuse.Store("org:acme")
	for i := 0; i < 8; i++ {
		code, out := h.post(t, OrgBudgetPath, map[string]any{"org_id": "acme", "budget": fmt.Sprintf("5h=%dk", i+1)})
		if code != http.StatusAccepted || out[CredgateWarning] == nil {
			t.Fatalf("write %d, the core refusing it, the pusher running: %d %v; want 202 with %s", i, code, out, CredgateWarning)
		}
		time.Sleep(time.Duration(i*15) * time.Millisecond) // the pusher's debounce lands at different points
	}
}

// TestCredGateNonAdminTranslatesNothing (M-c): a signed-in person who is not
// an admin is refused by the gated and the ack paths' own authorisation
// before anything is translated.
func TestCredGateNonAdminTranslatesNothing(t *testing.T) {
	gh, _, user := rolesHarness(t)
	h := &harness{srv: gh.srv, http: gh.http}
	front := &coreFront{}
	remoteCoreFront(t, h, front)
	gh.http = h.http
	if _, err := h.srv.pushPass(context.Background()); err != nil {
		t.Fatal(err)
	}
	n0 := h.srv.credPushed.translations.Load()
	for _, path := range []string{"/v1/fleet/settings", CredPolicyPath, MachinePolicyPath, OrgsPath, OrgMembersPath, OrgBudgetPath, PoolsPath, PoolMovePath} {
		body, _ := json.Marshal(map[string]any{"key": credgate.PolicyModeKey, "value": "on", "org_id": "acme", "principal": "gh:1", "budget": "5h=1k"})
		req, _ := http.NewRequest(http.MethodPost, h.http.URL+path, bytes.NewReader(body))
		req.Header.Set("Content-Type", "application/json")
		req.Header.Set("Sec-Fetch-Site", "same-origin")
		req.AddCookie(user)
		res, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		res.Body.Close()
		if res.StatusCode < 400 {
			t.Fatalf("a non-admin POST %s: %d; want refused", path, res.StatusCode)
		}
	}
	if n := h.srv.credPushed.translations.Load(); n != n0 {
		t.Fatalf("non-admin POSTs cost %d translation(s); want none", n-n0)
	}
}

// TestSvcDispatchHungCoreEndsTick (R5): three services queued, the core
// hung — the tick ends after two ensure timeouts, not one 2 s wait per
// service; with the pusher's last pass also finding the core down, after
// the first.
func TestSvcDispatchHungCoreEndsTick(t *testing.T) {
	h, _, tok := svcEnvRig(t)
	// each service may run nothing: the runs stay queued and every tick asks
	// the core for each service before its (empty) claim
	for _, p := range []string{"svc:livepage", "svc:second", "svc:third"} {
		if err := h.srv.Store.SetFleetSetting(SvcMaxRunningKey(p), "0", time.Now()); err != nil {
			t.Fatal(err)
		}
	}
	svcSubmit(t, h, tok, svcReq("space:ws:1", "e1"))
	for _, name := range []string{"second", "third"} {
		tk := svcSetup(t, h, name, "runs:write runs:read templates:write")
		if err := h.srv.Store.PutSvcTemplate(store.SvcTemplate{Principal: "svc:" + name, Digest: svcTestDigest,
			Name: "daily", AgentMD: svcTestAgent}, time.Now()); err != nil {
			t.Fatal(err)
		}
		svcSubmit(t, h, tk, svcReq("space:ws:1", "e-"+name))
	}
	front := &coreFront{}
	remoteCoreVaultFront(t, h, svcCoreAccount(t), front)
	if _, err := h.srv.pushPass(context.Background()); err != nil {
		t.Fatal(err)
	}
	moveVersion(t, h.srv.Store, 1)
	front.hang.Store(true)
	logs := captureLogLines(t)
	first := func() string { // the service the tick asked first
		t.Helper()
		out := logs.buf.String()
		i := strings.LastIndex(out, "\n--tick--\n")
		if i < 0 {
			t.Fatal("no tick mark")
		}
		rest := out[i:]
		j := strings.Index(rest, "svc runs: ")
		if j < 0 {
			t.Fatalf("no service asked:\n%s", rest)
		}
		w, _, _ := strings.Cut(rest[j+len("svc runs: "):], ": not started")
		return w
	}
	log.Print("\n--tick--")
	t0 := time.Now()
	h.srv.svcDispatch(context.Background(), time.Now())
	if d := time.Since(t0); d > 5*time.Second || d < 3*time.Second {
		t.Fatalf("a tick against a hung core took %s for three services; want two waits", d)
	}
	firstA := first()
	// the pusher finds the core down while the tick waits on its first
	// service: that one timeout ends the tick
	moveVersion(t, h.srv.Store, 2)
	go func() {
		time.Sleep(500 * time.Millisecond)
		h.srv.credPushed.mu.Lock()
		h.srv.credPushed.failRun, h.srv.credPushed.down = 1, true
		h.srv.credPushed.mu.Unlock()
	}()
	log.Print("\n--tick--")
	t0 = time.Now()
	h.srv.svcDispatch(context.Background(), time.Now())
	if d := time.Since(t0); d > 3500*time.Millisecond {
		t.Fatalf("a tick with the pusher finding the core down took %s; want one wait", d)
	}
	if firstB := first(); firstA == firstB {
		t.Fatalf("both ticks began with %s: the order does not turn (later services starve)", firstA)
	}
}

// TestCredRemoteInitConcurrent (R6): replicas starting at once on one
// database each make the refusal tables (CREATE TABLE racing on Postgres is
// retried) and share the record.
func TestCredRemoteInitConcurrent(t *testing.T) {
	h, _, _, _, _ := sessHarness(t)
	remoteCore(t, h)
	const n = 4
	srvs := make([]*Server, n)
	for i := range srvs {
		st, err := h.srv.Store.AnotherReplica()
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { st.Close() })
		srvs[i] = &Server{Store: st, CredRemote: h.srv.CredRemote}
	}
	var wg sync.WaitGroup
	errs := make([]error, n)
	for i, s := range srvs {
		wg.Add(1)
		go func(i int, s *Server) { defer wg.Done(); errs[i] = s.CredRemoteInit() }(i, s)
	}
	wg.Wait()
	for i, err := range errs {
		if err != nil {
			t.Fatalf("replica %d: %v", i, err)
		}
	}
	at := time.Now().Truncate(time.Microsecond)
	if _, err := srvs[0].Store.CredRefusedMark("policy "+credgate.PolicyModeKey, at); err != nil {
		t.Fatal(err)
	}
	all, err := srvs[n-1].Store.CredRefusedAll()
	if err != nil || !all["policy "+credgate.PolicyModeKey].Equal(at) {
		t.Fatalf("the last replica reads %v %v", all, err)
	}
}

// TestCredRefusedReadCached (R7): calls past the window, many at once, read
// the shared record once — later ones within a second share that read.
func TestCredRefusedReadCached(t *testing.T) {
	h, _, _, _, _ := sessHarness(t)
	front := &coreFront{}
	remoteCoreFront(t, h, front)
	h.srv.CredRefusedWindow = 200 * time.Millisecond
	front.refuse.Store(credgate.PolicyModeKey)
	ctx := context.Background()
	if err := h.srv.credDocsEnsure(ctx, "gh:1005", "mac-d"); err != nil {
		t.Fatal(err)
	}
	time.Sleep(300 * time.Millisecond)
	db := &failMarkDB{credRefusedDB: h.srv.Store, gate: make(chan struct{})}
	e := &h.srv.credEnsured
	e.mu.Lock()
	e.db = db
	e.dropAllLocked()
	e.mu.Unlock()
	const n = 16
	var wg sync.WaitGroup
	var stale atomic.Int64
	for i := 0; i < n; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			var s *credStaleRefused
			if err := h.srv.credDocsEnsure(ctx, "gh:1005", "mac-d"); errors.As(err, &s) {
				stale.Add(1)
			}
		}()
	}
	time.Sleep(200 * time.Millisecond)
	close(db.gate)
	wg.Wait()
	if stale.Load() != n {
		t.Fatalf("%d of %d calls failed closed", stale.Load(), n)
	}
	if r := db.reads.Load(); r != 1 {
		t.Fatalf("%d calls read the shared record %d times; want once", n, r)
	}
}

// TestCredHoldOnlyAfterGoodPass (M2 of #5896's review): a core answering
// 429 or 500 (an ingress page, no core code) to a push gives no answer — the
// pass fails, nothing is counted refused, no clock starts, no hold is
// asserted; a refusal past the window is held only after a good pass that
// began after it was recorded.
func TestCredHoldOnlyAfterGoodPass(t *testing.T) {
	h, _, _, _, _ := sessHarness(t)
	front := &coreFront{}
	remoteCoreFront(t, h, front)
	h.srv.CredRefusedWindow = 200 * time.Millisecond
	ctx := context.Background()
	if _, err := h.srv.pushPass(ctx); err != nil {
		t.Fatal(err)
	}
	for _, st := range []int{http.StatusTooManyRequests, http.StatusInternalServerError, http.StatusRequestEntityTooLarge} {
		front.failPush.Store(int64(st))
		moveVersion(t, h.srv.Store, st)
		if err := h.srv.Store.SetFleetSetting(PersonBudgetPrefix+"gh:1005", fmt.Sprintf("5h=%dk", st), time.Now()); err != nil {
			t.Fatal(err)
		}
		if _, err := h.srv.pushPass(ctx); err == nil {
			t.Fatalf("a pass the core answered %d: no error; want the core giving no answer", st)
		}
		if all, _ := h.srv.Store.CredRefusedAll(); len(all) != 0 {
			t.Fatalf("a %d counted as a refusal: %v", st, all)
		}
		var down *credDown
		if err := h.srv.credDocsEnsure(ctx, "gh:1005", "mac-d"); err == nil || !errors.As(err, &down) {
			t.Fatalf("an ensure the core answered %d: %v; want credDown", st, err)
		}
	}
	front.failPush.Store(0)
	// a real refusal (the core's own 400) past the window: held only after a
	// good pass that began after it was recorded
	front.refuse.Store("p:gh:1005")
	before := time.Now()
	if _, err := h.srv.pushPass(ctx); err != nil {
		t.Fatal(err)
	}
	time.Sleep(300 * time.Millisecond)
	h.srv.credHoldAfterPass(ctx, false, false, time.Now())
	h.srv.credHoldPass(ctx, before) // the pass began before the refusal was recorded
	if n := front.holds.Load(); n != 0 {
		t.Fatalf("held after a failed pass or an older one: %d", n)
	}
	h.srv.credHoldPass(ctx, time.Now())
	if n := front.holds.Load(); n != 1 {
		t.Fatalf("%d holds after a good pass past the window; want one", n)
	}
}

// TestCredHoldMarkRecovered (M1 of #5896's review): an own document's
// refusal whose clock write failed on every replica is written back by the
// next hold pass with this replica's start — own keys never reach
// credStaleFor's rewrite.
func TestCredHoldMarkRecovered(t *testing.T) {
	h, _, _, _, _ := sessHarness(t)
	front := &coreFront{}
	remoteCoreFront(t, h, front)
	db := &failMarkDB{credRefusedDB: h.srv.Store}
	db.fails.Store(100) // every write in the incident
	h.srv.credEnsured.mu.Lock()
	h.srv.credEnsured.db = db
	h.srv.credEnsured.mu.Unlock()
	const own = "p:gh:1005"
	front.refuse.Store(own)
	t0 := time.Now()
	if err := h.srv.credDocsEnsure(context.Background(), "gh:1005", "mac-d"); err == nil {
		t.Fatal("an own document refused: the call went through")
	}
	if all, _ := h.srv.Store.CredRefusedAll(); len(all) != 0 {
		t.Fatalf("the failed writes recorded %v", all)
	}
	db.fails.Store(0) // the database is back
	h.srv.credHoldPass(context.Background(), time.Now())
	all, _ := h.srv.Store.CredRefusedAll()
	var found bool
	for hk, since := range all {
		if strings.HasSuffix(hk, " "+own) {
			found = true
			if since.After(t0.Add(100*time.Millisecond)) || since.Before(t0.Add(-time.Second)) {
				t.Fatalf("%s written back at %v; want this replica's start, about %v", hk, since, t0)
			}
		}
	}
	if !found {
		t.Fatalf("an own refusal whose write failed is never recorded: %v", all)
	}
}

// TestCredPassScopeMatches (M1): the sweep's scope of each refused document
// covers whom a new call's fail-closed covers (credStaleScope), for the
// principals and machines of the fixture.
func TestCredPassScopeMatches(t *testing.T) {
	h, _, _, _, _ := sessHarness(t)
	remoteCore(t, h)
	onList(t, h, "gh:1005", "frank")
	if code, out := h.post(t, OrgsPath, map[string]any{"org_id": "acme"}); code != 200 {
		t.Fatal(code, out)
	}
	if code, out := h.post(t, OrgMembersPath, map[string]any{"principal": "gh:1005", "org_id": "acme"}); code != 200 {
		t.Fatal(code, out)
	}
	now := time.Now()
	for k, v := range map[string]string{OrgBudgetPrefix + "acme": "5h=1k", PersonBudgetPrefix + "gh:2000": "5h=1k"} {
		if err := h.srv.Store.SetFleetSetting(k, v, now); err != nil {
			t.Fatal(err)
		}
	}
	full, err := h.srv.CredPushDocs(now)
	if err != nil {
		t.Fatal(err)
	}
	cases := []struct {
		hk      string
		in, out [][2]string // principal, machine
	}{
		{"policy " + credgate.PolicyModeKey, [][2]string{{"gh:1005", "mac-d"}, {"svc:livepage", "x"}}, nil},
		{"budget org:acme", [][2]string{{"gh:1005", "mac-d"}}, [][2]string{{"gh:2000", "mac-d"}}},
		{"budget p:gh:2000", [][2]string{{"gh:2000", "mac-e"}}, [][2]string{{"gh:1005", "mac-e"}}},
		{"policy " + credgate.PolicyMachineNS + "mac-d", [][2]string{{"gh:2000", "mac-d.local"}}, [][2]string{{"gh:2000", "mac-e"}}},
	}
	for _, c := range cases {
		scope, ok := credPassScope(c.hk, full)
		if !ok {
			t.Fatalf("%s: no scope", c.hk)
		}
		for _, pm := range c.in {
			if !scope.Matches(pm[0], pm[1]) {
				t.Fatalf("%s: %v not in %+v", c.hk, pm, scope)
			}
		}
		for _, pm := range c.out {
			if scope.Matches(pm[0], pm[1]) {
				t.Fatalf("%s: %v in %+v", c.hk, pm, scope)
			}
		}
	}
	if _, ok := credPassScope("policy fleet.trial.x", full); ok {
		t.Fatal("a folded key judges no pass at the core")
	}
}
