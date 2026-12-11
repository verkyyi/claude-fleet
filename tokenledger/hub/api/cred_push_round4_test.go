package api

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate/corestore"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate/server"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/control"
)

// The fourth review of #5881 (N1-N6): the pushed documents' version moves
// only for writes that change a document, at their commit, on any replica;
// a call's ensure translates its own documents alone, once for all who want
// them, and fails only when the core cannot be told; a key the core refuses
// is that key's, not the core being down; a drop leaves a tombstone.

// coreFront stands in front of a test core: hang = it takes the connection
// and never answers; refuse = it answers 400 to a push of that key.
type coreFront struct {
	hang       atomic.Bool
	refuse     atomic.Value // string
	refusedN   atomic.Int64 // pushes refused
	delay      atomic.Int64 // each answer this late (ns)
	calls      atomic.Int64 // requests seen
	oldStamps  atomic.Bool  // a core older than the keyed stamps read: it refuses one
	stampsOf   atomic.Int64 // keyed stamps reads seen
	refuseAll  atomic.Bool  // every push of a body refused
	holds      atomic.Int64 // hold-stale calls seen
	failPush   atomic.Int64 // each push of a body answered with this status (no core code)
	ingress    atomic.Value // string: a push of this key's body answered 400 with no core code (an ingress)
	oldLogins  atomic.Bool  // a core older than the §2.16 login routes: they answer 404
	downLogins atomic.Bool  // the §2.16 routes answered 503 by what stands in front (no core code)
	holdHang   atomic.Value // string: a hold call naming it hangs until the caller gives up
	oldBump    atomic.Bool  // a core older than the bump routes: they answer 404
	forgetHang atomic.Bool  // a ForgetPass call hangs until the caller gives up
	forgets    atomic.Int64 // ForgetPass calls answered (not hung)
	bumps      atomic.Int64 // bump calls seen
	floors     atomic.Int64 // floor calls seen
	putWatch   atomic.Value // []string: puts naming one of these keys are counted in watchedPuts
	before     atomic.Value // func(path string): run before a request is answered (once set, every request)
	bumpHang   atomic.Bool  // a bump or floor call hangs until the caller gives up
	floorZero0 atomic.Bool  // a core before #5919: a floor read at 0 is refused (400 args)
	watched    atomic.Int64
	holdMu     sync.Mutex
	holdArgs   []string // each hold-stale call's arguments, as sent
}

// holdCalls is each hold-stale call's arguments since the last call.
func (f *coreFront) holdCalls() []string {
	f.holdMu.Lock()
	defer f.holdMu.Unlock()
	out := f.holdArgs
	f.holdArgs = nil
	return out
}

func (f *coreFront) wrap(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		f.calls.Add(1)
		if f.oldLogins.Load() && (strings.HasPrefix(r.URL.Path, "/v1/gw/logins") && !strings.Contains(r.URL.Path, "/logins/") ||
			strings.HasSuffix(r.URL.Path, "/logins/finish") || strings.HasSuffix(r.URL.Path, "/logins/token") || strings.HasSuffix(r.URL.Path, "/put-checked")) {
			http.NotFound(w, r)
			return
		}
		if f.downLogins.Load() && (strings.Contains(r.URL.Path, "/v1/gw/logins") || strings.HasSuffix(r.URL.Path, "/put-checked")) {
			http.Error(w, "upstream connect error", http.StatusServiceUnavailable)
			return
		}
		if strings.HasSuffix(r.URL.Path, "/passes/forget") {
			if f.forgetHang.Load() {
				_, _ = io.Copy(io.Discard, r.Body)
				<-r.Context().Done()
				return
			}
			f.forgets.Add(1)
		}
		if fn, _ := f.before.Load().(func(string)); fn != nil {
			fn(r.URL.Path)
		}
		if keys, _ := f.putWatch.Load().([]string); len(keys) > 0 && strings.HasSuffix(r.URL.Path, "/put") {
			body, _ := io.ReadAll(r.Body)
			r.Body = io.NopCloser(bytes.NewReader(body))
			for _, k := range keys {
				if bytes.Contains(body, []byte(`"key":"`+k+`"`)) {
					f.watched.Add(1)
				}
			}
		}
		if strings.HasSuffix(r.URL.Path, "/floor") {
			f.floors.Add(1) // a hung one too (#5916 review L-D)
		}
		if f.floorZero0.Load() && strings.HasSuffix(r.URL.Path, "/floor") {
			// the old core's answer to 0: «a floor is a version > 0»
			body, _ := io.ReadAll(r.Body)
			r.Body = io.NopCloser(bytes.NewReader(body))
			if bytes.Contains(body, []byte("[0]")) {
				w.Header().Set("Content-Type", "application/json")
				w.WriteHeader(http.StatusBadRequest)
				_, _ = io.WriteString(w, `{"code":"args","error":"a floor is a version > 0"}`)
				return
			}
		}
		if strings.HasSuffix(r.URL.Path, "/bump") {
			f.bumps.Add(1)
		}
		if f.bumpHang.Load() && (strings.HasSuffix(r.URL.Path, "/floor") || strings.HasSuffix(r.URL.Path, "/bump")) {
			_, _ = io.Copy(io.Discard, r.Body)
			<-r.Context().Done()
			return
		}
		if strings.HasSuffix(r.URL.Path, "/floor") {
			if f.oldBump.Load() {
				http.NotFound(w, r)
				return
			}
		}
		if strings.HasSuffix(r.URL.Path, "/bump") {
			if f.oldBump.Load() {
				http.NotFound(w, r)
				return
			}
		}
		if strings.HasSuffix(r.URL.Path, "/passes/hold-stale") {
			f.holds.Add(1)
			body, _ := io.ReadAll(r.Body)
			r.Body = io.NopCloser(bytes.NewReader(body))
			f.holdMu.Lock()
			f.holdArgs = append(f.holdArgs, string(body))
			f.holdMu.Unlock()
			if k, _ := f.holdHang.Load().(string); k != "" && bytes.Contains(body, []byte(k)) {
				<-r.Context().Done()
				return
			}
		}
		if d := time.Duration(f.delay.Load()); d > 0 {
			time.Sleep(d)
		}
		if strings.HasSuffix(r.URL.Path, "/keys") {
			body, _ := io.ReadAll(r.Body)
			r.Body = io.NopCloser(bytes.NewReader(body))
			if bytes.Contains(body, []byte(`"args":[[`)) {
				f.stampsOf.Add(1)
				if f.oldStamps.Load() {
					w.Header().Set("Content-Type", "application/json")
					w.WriteHeader(http.StatusBadRequest)
					_, _ = w.Write([]byte(`{"error":"invalid_argument","code":"args"}`))
					return
				}
			}
		}
		if f.hang.Load() {
			_, _ = io.Copy(io.Discard, r.Body) // read, so the server sees the caller give up
			<-r.Context().Done()               // connected; no answer until the caller gives up
			return
		}
		if st := int(f.failPush.Load()); st != 0 {
			body, _ := io.ReadAll(r.Body)
			r.Body = io.NopCloser(bytes.NewReader(body))
			if bytes.Contains(body, []byte(`"body":`)) {
				w.WriteHeader(st)
				_, _ = w.Write([]byte("not the core's answer"))
				return
			}
		}
		if f.refuseAll.Load() {
			body, _ := io.ReadAll(r.Body)
			r.Body = io.NopCloser(bytes.NewReader(body))
			if bytes.Contains(body, []byte(`"body":`)) {
				f.refusedN.Add(1)
				w.Header().Set("Content-Type", "application/json")
				w.WriteHeader(http.StatusBadRequest)
				_, _ = w.Write([]byte(`{"error":"invalid_argument","code":"args"}`))
				return
			}
		}
		if k, _ := f.ingress.Load().(string); k != "" {
			body, _ := io.ReadAll(r.Body)
			r.Body = io.NopCloser(bytes.NewReader(body))
			if bytes.Contains(body, []byte(`"key":"`+k+`"`)) && bytes.Contains(body, []byte(`"body":`)) {
				w.WriteHeader(http.StatusBadRequest)
				_, _ = w.Write([]byte("<html>request blocked</html>"))
				return
			}
		}
		if k, _ := f.refuse.Load().(string); k != "" {
			body, _ := io.ReadAll(r.Body)
			r.Body = io.NopCloser(bytes.NewReader(body))
			if bytes.Contains(body, []byte(`"key":"`+k+`"`)) && bytes.Contains(body, []byte(`"body":`)) {
				f.refusedN.Add(1)
				w.Header().Set("Content-Type", "application/json")
				w.WriteHeader(http.StatusBadRequest)
				_, _ = w.Write([]byte(`{"error":"invalid_argument","code":"args"}`))
				return
			}
		}
		next.ServeHTTP(w, r)
	})
}

// remoteCoreFront is remoteCore behind front.
func remoteCoreFront(t *testing.T, h *harness, front *coreFront) *store.Store {
	t.Helper()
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
		Scopes: credgate.AllScopes, Subjects: []string{"p:*", "svc:*", "m:*", "org:*"}, Enabled: true}, now); err != nil {
		t.Fatal(err)
	}
	key, _, err := credgate.MintCallerKey(st, "hub", nil, now)
	if err != nil {
		t.Fatal(err)
	}
	core := httptest.NewServer(front.wrap(server.New(server.Config{ID: "credgate-test", Store: st, SessionKey: make([]byte, 32), Logf: t.Logf})))
	t.Cleanup(core.Close)
	rem, err := credgate.NewRemote(credgate.RemoteConfig{URL: core.URL, Key: key, CallerID: "hub", SignKey: priv, Audience: "credgate-test",
		Retries: -1, Timeout: 2 * time.Second, Logf: t.Logf})
	if err != nil {
		t.Fatal(err)
	}
	h.http.Close()
	h.srv.CredRemote = rem
	h.http = httptest.NewServer(h.srv.Handler())
	return st
}

// secondReplica is another hub replica on h's database and core.
func secondReplica(t *testing.T, h *harness) *Server {
	t.Helper()
	st2, err := h.srv.Store.AnotherReplica()
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { st2.Close() })
	b := &Server{Store: st2, CredRemote: h.srv.CredRemote}
	if err := b.CredRemoteInit(); err != nil {
		t.Fatal(err)
	}
	return b
}

func healthz(t *testing.T, h *harness) map[string]string {
	t.Helper()
	res, err := http.Get(h.http.URL + "/healthz")
	if err != nil {
		return nil
	}
	defer res.Body.Close()
	out := map[string]string{}
	_ = json.NewDecoder(res.Body).Decode(&out)
	return out
}

// TestCredDocsQuietKeys (N1 a): the settings a background loop writes —
// the events and retire cursors, the pod channel's state, the release hold —
// change no pushed document, so writing one moves no version, no
// generation, wakes no pusher. Any other document write moves the version.
func TestCredDocsQuietKeys(t *testing.T) {
	h, _, _ := policyRig(t)
	remoteCore(t, h)
	if err := h.srv.CredRemoteInit(); err != nil {
		t.Fatal(err)
	}
	st := h.srv.Store
	before, err := h.srv.CredPushDocs(time.Now())
	if err != nil {
		t.Fatal(err)
	}
	seq0, _ := st.CredDocsSeq()
	gen0 := st.CredDocsGen()
	select {
	case <-st.CredDocsWake():
	default:
	}
	for i, k := range []string{credgateEventsCursor, credgateRetireCursor, podChannelStateKey, releaseHoldKey, credgateQuotaEveryKey} {
		if !credDocsQuiet(k) || credgate.IsPolicyKey(k) {
			t.Fatalf("%s: quiet %v, policy %v", k, credDocsQuiet(k), credgate.IsPolicyKey(k))
		}
		if err := st.SetFleetSetting(k, `{"n":`+strconv.Itoa(i+1)+`}`, time.Now()); err != nil {
			t.Fatal(err)
		}
	}
	after, err := h.srv.CredPushDocs(time.Now())
	if err != nil {
		t.Fatal(err)
	}
	if pushJSON(before) != pushJSON(after) {
		t.Fatal("a quiet setting changed the pushed documents")
	}
	if seq, _ := st.CredDocsSeq(); seq != seq0 || st.CredDocsGen() != gen0 {
		t.Fatalf("a quiet setting moved the version %d → %d / generation %d → %d", seq0, seq, gen0, st.CredDocsGen())
	}
	select {
	case <-st.CredDocsWake():
		t.Fatal("a quiet setting woke the pusher")
	default:
	}
	if err := st.SetFleetSetting(PersonBudgetPrefix+pBob, "5h=1k", time.Now()); err != nil {
		t.Fatal(err)
	}
	if seq, _ := st.CredDocsSeq(); seq <= seq0 {
		t.Fatal("a document write did not move the version at its commit")
	}
}

// TestCredDocsForIsTheWhole: one call's translation (credDocsFor) is the
// whole translation's bodies, and every key the whole one has in that
// call's reach is there.
func TestCredDocsForIsTheWhole(t *testing.T) {
	h, _, _ := policyRig(t)
	onList(t, h, pBob, "bob")
	if code, out := h.post(t, OrgsPath, map[string]any{"org_id": "acme"}); code != 200 {
		t.Fatal(code, out)
	}
	if code, out := h.post(t, OrgMembersPath, map[string]any{"principal": pBob, "org_id": "acme"}); code != 200 {
		t.Fatal(code, out)
	}
	if code, out := h.post(t, OrgBudgetPath, map[string]any{"org_id": "acme", "budget": "5h=1k"}); code != 200 {
		t.Fatal(code, out)
	}
	jc := mintJoinCode(t, h, "w")
	if code, _ := joinWith(t, h, jc.Code, "mac-x.lan", "xuser"); code != 200 {
		t.Fatalf("join: %d", code)
	}
	p, err := h.srv.Store.EnsurePrincipal("gh:7001", "sz", control.MaxLoginLen, control.ValidLogin, time.Now())
	if err != nil {
		t.Fatal(err)
	}
	pod, err := h.srv.Store.CreateClusterPodFor(testCluster, p, time.Now())
	if err != nil {
		t.Fatal(err)
	}
	st := h.srv.Store
	for k, v := range map[string]string{
		CredAllowUserPrefix + pBob:                    `"*"`,
		credgate.OwnPausedKey(pBob, "claude", "a1"):   "on",
		credgate.OwnPausedKey("gh:9", "claude", "a2"): "on",
		credNodeKey("mac-x"):                          `"*"`,
		SvcBudgetPrefix + "x":                         "day=1000",
		"pool.paused.acct1":                           "on",
	} {
		if err := st.SetFleetSetting(k, v, time.Now()); err != nil {
			t.Fatal(err)
		}
	}
	settings, err := st.FleetSettingsNow()
	if err != nil {
		t.Fatal(err)
	}
	full, err := h.srv.credPushDocsFrom(context.Background(), settings)
	if err != nil {
		t.Fatal(err)
	}
	for _, c := range []struct {
		principal string
		machines  []string
		must      []string
	}{
		{pBob, []string{"MAC-X.lan"}, []string{"m:mac-x", "p:" + pBob, "budget p:" + pBob, "budget org:acme", CredAllowUserPrefix + pBob,
			credgate.OwnPausedKey(pBob, "claude", "a1"), credNodeKey("mac-x"), "pool.paused.acct1"}},
		{"gh:7001", []string{pod.Hostname}, []string{"p:gh:7001", "budget p:gh:7001"}},
		{"", []string{taskRunnerMachine}, []string{"m:" + taskRunnerMachine}},
		{"svc:x", nil, []string{"budget svc:x"}},
		{"gh:nobody", []string{"mac-unknown"}, []string{credgate.PolicyPersonTemplate}},
	} {
		ms := ensureMachines(c.machines)
		part, err := h.srv.credDocsFor(settings, c.principal, ms)
		if err != nil {
			t.Fatal(err)
		}
		for k, v := range part.Policies {
			if full.Policies[k] != v {
				t.Errorf("%s: policy %s is not the whole translation's", c.principal, k)
			}
		}
		for k, v := range part.Budgets {
			if full.Budgets[k] != v {
				t.Errorf("%s: budget %s is not the whole translation's", c.principal, k)
			}
		}
		for _, k := range c.must {
			if b, ok := strings.CutPrefix(k, "budget "); ok {
				if _, there := part.Budgets[b]; !there {
					t.Errorf("%s: budget %s missing", c.principal, b)
				}
			} else if _, there := part.Policies[k]; !there {
				t.Errorf("%s: policy %s missing", c.principal, k)
			}
		}
		if _, there := part.Policies[credgate.OwnPausedKey("gh:9", "claude", "a2")]; there {
			t.Errorf("%s: another person's own pause is in this call's documents", c.principal)
		}
		mine := credEnsureDroppable(c.principal, ms)
		for k := range full.Policies {
			if _, there := part.Policies[k]; !there && mine("policy", k) {
				t.Errorf("%s: policy %s is in reach but missing", c.principal, k)
			}
		}
		for k := range full.Budgets {
			if _, there := part.Budgets[k]; !there && mine("budget", k) {
				t.Errorf("%s: budget %s is in reach but missing", c.principal, k)
			}
		}
	}
}

// countedSessHarness is sessHarness on countedHarness's counted driver (nil
// on the Postgres leg: the roads run, the counts are SQLite's).
func countedSessHarness(t *testing.T) (*harness, string, string, *countingDriver) {
	t.Helper()
	_, cnt := countedHarness(t)
	if cnt != nil {
		prev := store.SQLiteDriver
		store.SQLiteDriver = "sqlite-mpcx-counted"
		defer func() { store.SQLiteDriver = prev }()
	}
	h, node, _, fleet, _ := sessHarness(t)
	return h, node, fleet, cnt
}

// TestCredEnsureUnderLoad (N1 e; round 5): two replicas with their pushers
// running, the events cursor written all the time on both, another person
// toggling their own pause on the other replica, and the person issuing
// toggling theirs between calls: every issue and renew goes through, each
// issue is judged by the person's pause as it was set (A-B-A, F1), the
// documents that did not change are not pushed again, and an ensure — and
// a whole issue through its handler — costs the same number of queries with
// 3 people or 43.
func TestCredEnsureUnderLoad(t *testing.T) {
	h, node, fleet, cnt := countedSessHarness(t)
	front := &coreFront{}
	core := remoteCoreFront(t, h, front)
	a := h.srv
	b := secondReplica(t, h)
	issued := sessIssue(t, h, node, fleet, map[string]any{"providers": []string{"claude"}})
	cred, _ := issued["cred"].(string)
	if cred == "" {
		t.Fatalf("issue: %v", issued)
	}
	// what the core holds of this person's documents: the bodies, and the
	// versions, which only a bump moves (L1: the same text raised to a newer
	// read); the fast path is told by no put of them at all (front.watched)
	held := func() (bodies string, vers []int64) {
		var out []string
		for _, k := range []string{credgate.PolicyPersonNS + "gh:1005", credgate.PolicyMachineNS + "mac-d"} {
			d, _ := core.CredgatePolicy(k)
			if d == nil {
				t.Fatalf("the core has no %s", k)
			}
			out, vers = append(out, k+"="+docSHA(d.Body)), append(vers, d.Version)
		}
		d, _ := core.CredgateBudget("p:gh:1005")
		if d == nil {
			t.Fatal("the core has no budget p:gh:1005")
		}
		return strings.Join(append(out, "b="+docSHA(d.Body)), " "), append(vers, d.Version)
	}
	v0, vers0 := held()
	front.putWatch.Store([]string{credgate.PolicyPersonNS + "gh:1005", credgate.PolicyMachineNS + "mac-d", "p:gh:1005"})
	seq0, _ := a.Store.CredDocsSeq()

	// cursor writes alone move nothing
	for i := 0; i < 5; i++ {
		_ = a.Store.SetFleetSetting(credgateEventsCursor, strconv.Itoa(i), time.Now())
		_ = b.Store.SetFleetSetting(credgateEventsCursor, strconv.Itoa(i), time.Now())
	}
	if seq, _ := a.Store.CredDocsSeq(); seq != seq0 {
		t.Fatalf("cursor writes moved the version %d → %d", seq0, seq)
	}

	pctx, stopPushers := context.WithCancel(context.Background())
	defer stopPushers()
	go a.RunCredPush(pctx)
	go b.RunCredPush(pctx)
	stop := make(chan struct{})
	var wg sync.WaitGroup
	wg.Add(2)
	go func() { // the events cursor, on both replicas
		defer wg.Done()
		for i := 0; ; i++ {
			select {
			case <-stop:
				return
			case <-time.After(2 * time.Millisecond):
			}
			st := a.Store
			if i%2 == 1 {
				st = b.Store
			}
			_ = st.SetFleetSetting(credgateEventsCursor, strconv.Itoa(i), time.Now())
			_ = st.SetFleetSetting(credgateRetireCursor, strconv.Itoa(i), time.Now())
		}
	}()
	pause := credgate.OwnPausedKey("gh:2000", "claude", "theirs")
	go func() { // another person pausing and resuming their own subscription
		defer wg.Done()
		for i := 0; ; i++ {
			select {
			case <-stop:
				return
			case <-time.After(5 * time.Millisecond):
			}
			v := ""
			if i%2 == 0 {
				v = "on"
			}
			_ = b.Store.SetFleetSetting(pause, v, time.Now())
		}
	}()
	assertion := func() string { return signWorkerAssertion(assertClaims(fleet, time.Now()), HashToken(node)) }
	mine := credgate.OwnPausedKey("gh:1005", "claude", "mine")
	for i := 0; i < 25; i++ {
		on := ""
		if i%2 == 0 {
			on = "on"
		}
		if err := b.Store.SetFleetSetting(mine, on, time.Now()); err != nil { // on the other replica
			t.Fatal(err)
		}
		if st, out := sessDo(t, h, http.MethodPost, "/v1/fleet/session-cred", node, assertion(), map[string]any{"providers": []string{"claude"}}); st != 200 {
			close(stop)
			wg.Wait()
			t.Fatalf("issue %d under load: %d %v", i, st, out)
		}
		if d, _ := core.CredgatePolicy(mine); (d != nil) != (on == "on") {
			close(stop)
			wg.Wait()
			t.Fatalf("issue %d judged without the person's own pause as set (%q): core %+v", i, on, d)
		}
		if st, out := sessDo(t, h, http.MethodPost, "/v1/fleet/session-cred/renew", node, "", map[string]any{"cred": cred}); st != 200 {
			close(stop)
			wg.Wait()
			t.Fatalf("renew %d under load: %d %v", i, st, out)
		}
		if err := b.credDocsEnsure(context.Background(), "gh:1005", "mac-d"); err != nil {
			close(stop)
			wg.Wait()
			t.Fatalf("the other replica's ensure %d under load: %v", i, err)
		}
	}
	close(stop)
	wg.Wait()
	stopPushers()
	if seq, _ := a.Store.CredDocsSeq(); seq == seq0 {
		t.Fatal("the pause toggles did not move the version: the load did not load")
	}
	if n := front.watched.Load(); n != 0 {
		t.Fatalf("this person's documents were put again %d times under load: the fast path missed", n)
	}
	if v, vers := held(); v != v0 {
		t.Fatalf("this person's documents changed under load (%s → %s)", v0, v)
	} else {
		for i := range vers {
			if vers[i] < vers0[i] {
				t.Fatalf("a version went back under load: %v → %v", vers0, vers)
			}
		}
	}

	if cnt == nil {
		return // Postgres: the counts are SQLite's
	}
	toggle := func() {
		if err := b.Store.SetFleetSetting(pause, "on", time.Now()); err != nil {
			t.Fatal(err)
		}
		if err := b.Store.SetFleetSetting(pause, "", time.Now()); err != nil {
			t.Fatal(err)
		}
	}
	ensure := func() int {
		var err error
		n := len(cnt.measure(func() { err = a.credDocsEnsure(context.Background(), "gh:1005", "mac-d") }))
		if err != nil {
			t.Fatal(err)
		}
		return n
	}
	issue := func() int {
		var st int
		var out map[string]any
		n := len(cnt.measure(func() {
			st, out = sessDo(t, h, http.MethodPost, "/v1/fleet/session-cred", node, assertion(), map[string]any{"providers": []string{"claude"}})
		}))
		if st != 200 {
			t.Fatalf("issue: %d %v", st, out)
		}
		return n
	}
	toggle()
	few := ensure()
	if same := ensure(); same != 1 {
		t.Fatalf("nothing moved since: %d queries, want 1 (the version)", same)
	}
	toggle()
	fewIssue := issue()
	for i := 0; i < 40; i++ {
		pid := "gh:" + strconv.Itoa(30000+i)
		if _, err := a.Store.EnsurePrincipal(pid, "load"+strconv.Itoa(i), control.MaxLoginLen, control.ValidLogin, time.Now()); err != nil {
			t.Fatal(err)
		}
		if err := a.Store.SetFleetSetting(PersonBudgetPrefix+pid, "5h=1k", time.Now()); err != nil {
			t.Fatal(err)
		}
	}
	jc := mintJoinCode(t, h, "more")
	if code, _ := joinWith(t, h, jc.Code, "mac-more", "more"); code != 200 {
		t.Fatalf("join: %d", code)
	}
	toggle()
	many := ensure()
	if few != many || few > 40 {
		t.Fatalf("an ensure after others' writes: %d queries with 3 people, %d with 43 — want the same, small", few, many)
	}
	toggle()
	manyIssue := issue()
	if fewIssue != manyIssue {
		t.Fatalf("an issue through its handler after others' writes: %d queries with 3 people, %d with 43 — want the same", fewIssue, manyIssue)
	}
	t.Logf("ensure: %d queries after others' writes, 1 when nothing moved; a whole issue: %d", few, fewIssue)
}

// TestCredEnsureOtherReplicaWrite (N2; round 5): W writes a tightening
// while its pusher is stuck in the middle of a pass (its core calls hang);
// the very next issue through the other replica's handler is judged by the
// tightened document — the write moved the shared version at its commit.
func TestCredEnsureOtherReplicaWrite(t *testing.T) {
	h, node, _, fleet, _ := sessHarness(t)
	core, _ := remoteCore(t, h)
	if err := h.srv.CredRemoteInit(); err != nil {
		t.Fatal(err)
	}
	w := secondReplica(t, h)
	hung := httptest.NewServer(http.HandlerFunc(func(rw http.ResponseWriter, r *http.Request) {
		_, _ = io.Copy(io.Discard, r.Body)
		<-r.Context().Done() // connected, never answers
	}))
	t.Cleanup(hung.Close)
	_, priv, _ := ed25519.GenerateKey(nil)
	stuck, err := credgate.NewRemote(credgate.RemoteConfig{URL: hung.URL, Key: "fgk_stuck", CallerID: "hub", SignKey: priv,
		Audience: "credgate-test", Retries: -1, Timeout: 2 * time.Second, Logf: t.Logf})
	if err != nil {
		t.Fatal(err)
	}
	w.CredRemote = stuck
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go w.RunCredPush(ctx)
	sessIssue(t, h, node, fleet, map[string]any{"providers": []string{"claude"}})
	loose, _ := core.CredgateBudget("p:gh:1005")
	if loose == nil {
		t.Fatal("no budget pushed")
	}
	if err := w.Store.SetFleetSetting(PersonBudgetPrefix+"gh:1005", "5h=1k", time.Now()); err != nil {
		t.Fatal(err)
	}
	sessIssue(t, h, node, fleet, map[string]any{"providers": []string{"claude"}})
	docs, _ := h.srv.CredPushDocs(time.Now())
	tight, _ := core.CredgateBudget("p:gh:1005")
	if tight == nil || tight.Body == loose.Body || tight.Body != docs.Budgets["p:gh:1005"] {
		t.Fatalf("the next issue is judged by the old budget: core %v, hub %q", tight, docs.Budgets["p:gh:1005"])
	}
	if st := w.CredPushState(time.Now()); !st.LastGood.IsZero() {
		t.Fatalf("the writer's pusher got a pass through: %+v", st)
	}
}

// TestCredPushKeyRefused (N3): the core refuses one key — that key is kept
// and counted (/healthz credgate_push_refused), every other key still goes,
// the pusher does not back off, and the core is not down (service runs keep
// starting).
func TestCredPushKeyRefused(t *testing.T) {
	h, node, _, fleet, _ := sessHarness(t)
	front := &coreFront{}
	core := remoteCoreFront(t, h, front)
	front.refuse.Store(TrialCredAllowKey)
	if err := h.srv.Store.SetFleetSetting(TrialCredAllowKey, `"*"`, time.Now()); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go h.srv.RunCredPush(ctx)
	coreHas(t, h.srv, core, credgate.PolicyPersonTemplate, "the other documents")
	waitFor(t, 3*time.Second, "/healthz to count the refused key", func() bool {
		hz := healthz(t, h)
		return hz["credgate_push_refused"] == "1" && hz["credgate_push_failures"] == "0"
	})
	if h.srv.credCoreDown() {
		t.Fatal("one refused key holds the service runs")
	}
	// an issue while the key is refused: judged by what the core holds (F2)
	sessIssue(t, h, node, fleet, map[string]any{"providers": []string{"claude"}})
	if d, _ := core.CredgatePolicy(TrialCredAllowKey); d != nil {
		t.Fatal("the refused key is on the core")
	}
	// a write still goes out at once: no backoff
	if err := h.srv.Store.SetFleetSetting("pool.paused.acct1", "on", time.Now()); err != nil {
		t.Fatal(err)
	}
	coreHas(t, h.srv, core, "pool.paused.acct1", "a write after a refused key")
	// the core takes it again: nothing wakes the pusher, so the next reconcile
	// (CredPushEvery) carries it — a refused key is retried there, not per call
	front.refuse.Store("")
	waitFor(t, CredPushEvery+5*time.Second, "the key the core takes again", func() bool {
		docs, err := h.srv.CredPushDocs(time.Now())
		d, _ := core.CredgatePolicy(TrialCredAllowKey)
		return err == nil && d != nil && d.Body == docs.Policies[TrialCredAllowKey]
	})
	waitFor(t, CredPushEvery+5*time.Second, "/healthz back to no refused key", func() bool {
		return healthz(t, h)["credgate_push_refused"] == "0"
	})
}

// TestCredPushTombstone (N4): a pass that read at the version a newer
// document was pushed at does not drop it; a dropped document's tombstone
// keeps out a push no newer than the drop, and only a newer one brings it
// back.
func TestCredPushTombstone(t *testing.T) {
	h, _, _ := policyRig(t)
	core, _ := remoteCore(t, h)
	ctx := context.Background()
	if err := h.srv.PushCredDocs(ctx); err != nil {
		t.Fatal(err)
	}
	rem := h.srv.CredRemote
	v, _ := h.srv.Store.CredDocsSeq()
	const key = "pool.paused.acct9"
	if _, err := rem.PushPolicy(ctx, key, []byte("on"), v); err != nil { // a read just after the write, same version
		t.Fatal(err)
	}
	docs, err := h.srv.CredPushDocs(time.Now()) // the hub's read without it
	if err != nil {
		t.Fatal(err)
	}
	if r := h.srv.pushDocsWire(ctx, docs, v); r.stale < v || r.down != nil {
		t.Fatalf("an equal-version drop was not held off: %+v", r)
	}
	if d, _ := core.CredgatePolicy(key); d == nil {
		t.Fatal("a pass dropped a document pushed at its own version")
	}
	if _, err := rem.DropPolicy(ctx, key, v+1); err != nil {
		t.Fatal(err)
	}
	for _, late := range []int64{v, v + 1} {
		if _, err := rem.PushPolicy(ctx, key, []byte("on"), late); !errors.Is(err, corestore.ErrStaleDoc) {
			t.Fatalf("a push at %d after a drop at %d: %v; want stale", late, v+1, err)
		}
		if d, _ := core.CredgatePolicy(key); d != nil {
			t.Fatalf("a late push at %d brought the dropped document back", late)
		}
	}
	if _, err := rem.PushPolicy(ctx, key, []byte("on"), v+2); err != nil {
		t.Fatal(err)
	}
	if d, _ := core.CredgatePolicy(key); d == nil || d.Body != "on" {
		t.Fatal("a newer push did not bring it back")
	}
}

// TestCredPushCoreHangs: a core that takes the connection and never answers
// — not a closed listener. The background pass lets go at its timeout with
// one error; meanwhile the hub's ordinary writes and the requests that do
// not go to the core answer at once; an issue answers 503 in about 2 s. The
// core answering again gets everything.
func TestCredPushCoreHangs(t *testing.T) {
	h, node, _, fleet, _ := sessHarness(t)
	front := &coreFront{}
	core := remoteCoreFront(t, h, front)
	sessIssue(t, h, node, fleet, map[string]any{"providers": []string{"claude"}})
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go h.srv.RunCredPush(ctx)
	coreHas(t, h.srv, core, credgate.PolicyModeKey, "start")

	front.hang.Store(true)
	if err := h.srv.Store.SetFleetSetting(PersonBudgetPrefix+"gh:1005", "5h=1k", time.Now()); err != nil {
		t.Fatal(err)
	}
	// an organization write tells the core to forget what it decided
	// (ForgetPass): it waits for the core's answer — this rig's one 2 s
	// attempt (production: 10 s, retried twice) — a revoking write never
	// returns before the core forgot (round 5, F7)
	// (it moved the documents' write generation, so with the core silent it
	// may say 202: telling a no-op apart would take a translation, M-c)
	t0 := time.Now()
	if code, out := h.post(t, OrgsPath, map[string]any{"org_id": "acme"}); code != 200 && code != 202 {
		t.Fatal(code, out)
	}
	if el := time.Since(t0); el > 3*time.Second {
		t.Fatalf("a write took %v with the core hung; want at most one call's timeout", el)
	}
	// a write that tells the core nothing answers at once
	t0 = time.Now()
	if err := h.srv.Store.SetFleetSetting(PersonBudgetPrefix+"gh:1005", "5h=2k", time.Now()); err != nil {
		t.Fatal(err)
	}
	if el := time.Since(t0); el > time.Second {
		t.Fatalf("a settings write took %v with the core hung", el)
	}
	t0 = time.Now()
	if hz := healthz(t, h); hz == nil {
		t.Fatal("no /healthz")
	}
	if el := time.Since(t0); el > time.Second {
		t.Fatalf("/healthz took %v with the core hung", el)
	}
	t1 := time.Now()
	a := signWorkerAssertion(assertClaims(fleet, time.Now()), HashToken(node))
	st, out := sessDo(t, h, http.MethodPost, "/v1/fleet/session-cred", node, a, map[string]any{"providers": []string{"claude"}})
	el := time.Since(t1)
	if st != http.StatusServiceUnavailable || out["error"] != credgate.UnavailableReason {
		t.Fatalf("issue with the core hung: %d %v; want 503", st, out)
	}
	if el < 1500*time.Millisecond || el > 4*time.Second {
		t.Fatalf("issue with the core hung answered in %v; want about 2 s", el)
	}
	waitFor(t, 3*credPushTimeout, "the background pass to let go", func() bool {
		return healthz(t, h)["credgate_push_failures"] != "0"
	})
	h.srv.credPushed.mu.Lock()
	lastErr := h.srv.credPushed.lastError
	h.srv.credPushed.mu.Unlock()
	if strings.Count(lastErr, "did not answer") > 1 || strings.Contains(lastErr, "gh:1005") {
		t.Fatalf("a timed-out pass says more than one error: %s", lastErr)
	}
	if !h.srv.credCoreDown() {
		t.Fatal("a hung core is not the core down")
	}
	front.hang.Store(false)
	waitFor(t, CredPushEvery+5*time.Second, "the core back to get the change", func() bool {
		docs, err := h.srv.CredPushDocs(time.Now())
		d, _ := core.CredgateBudget("p:gh:1005")
		return err == nil && d != nil && d.Body == docs.Budgets["p:gh:1005"]
	})
}

// TestPodClusterNowUncached (N5): what a replica's pod cache still believes
// (a miss, for 30 s) never enters a pushed document — the translation reads
// the pod's row.
func TestPodClusterNowUncached(t *testing.T) {
	h, pod := regionRig(t)
	settings := setRegion(t, h, ClustersKey, testCluster)
	db := h.srv.Store.DB()
	if _, err := db.Exec(`UPDATE fleet_cluster_pods SET pod = pod || '-away' WHERE pod = ?`, pod); err != nil {
		t.Fatal(err)
	}
	if c := h.srv.podCluster(settings, pod); c != "" {
		t.Fatalf("no row: %q", c)
	}
	if _, err := db.Exec(`UPDATE fleet_cluster_pods SET pod = ? WHERE pod = ?`, pod, pod+"-away"); err != nil {
		t.Fatal(err)
	}
	if c := h.srv.podCluster(settings, pod); c != "" {
		t.Fatalf("the cache was expected to still believe the miss: %q", c)
	}
	if c := h.srv.podClusterNow(settings, pod); c != testCluster {
		t.Fatalf("the translation's read: %q, want %q", c, testCluster)
	}
}
