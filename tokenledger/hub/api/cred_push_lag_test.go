package api

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"encoding/base64"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"regexp"
	"strings"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate/corestore"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate/server"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// coreHas waits (≤ 3 s) until the core holds what the hub would tell it now
// for key ("budget …" or a policy key), and fails if it never does.
func coreHas(t *testing.T, srv *Server, core *store.Store, key, what string) {
	t.Helper()
	deadline := time.Now().Add(3 * time.Second)
	for {
		docs, err := srv.CredPushDocs(time.Now())
		if err != nil {
			t.Fatal(err)
		}
		var want string
		var d *corestore.Doc
		if b, ok := strings.CutPrefix(key, "budget "); ok {
			want = docs.Budgets[b]
			d, _ = core.CredgateBudget(b)
		} else {
			want = docs.Policies[key]
			d, _ = core.CredgatePolicy(key)
		}
		if want != "" && d != nil && d.Body == want {
			return
		}
		if time.Now().After(deadline) {
			t.Fatalf("%s: the core's %s is not the hub's after 3 s (core %v, hub %q)", what, key, d, want)
		}
		time.Sleep(20 * time.Millisecond)
	}
}

// restartableCore is a credential gateway core on one address that can be
// stopped and started again on its database (the hub's Remote keeps working).
type restartableCore struct {
	st   *store.Store
	addr string
	srv  *httptest.Server
	t    *testing.T
}

func (c *restartableCore) start() {
	ln, err := listenAgain(c.addr)
	if err != nil {
		c.t.Fatal(err)
	}
	c.addr = ln.Addr().String()
	s := httptest.NewUnstartedServer(server.New(server.Config{ID: "credgate-test", Store: c.st, SessionKey: make([]byte, 32), Logf: c.t.Logf}))
	s.Listener.Close()
	s.Listener = ln
	s.Start()
	c.srv = s
}

func (c *restartableCore) stop() { c.srv.Close() }

// newRestartableCore is remoteCore's core and client, for a Server that is
// not a harness's (srv's handler is not rebuilt: the caller serves it).
func newRestartableCore(t *testing.T, sessKey []byte) (*restartableCore, *credgate.Remote) {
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
		Scopes: credgate.AllScopes, Subjects: credgate.FullRangeSubjects, Enabled: true}, now); err != nil {
		t.Fatal(err)
	}
	key, _, err := credgate.MintCallerKey(st, "hub", nil, now)
	if err != nil {
		t.Fatal(err)
	}
	c := &restartableCore{st: st, addr: "127.0.0.1:0", t: t}
	c.start()
	t.Cleanup(func() { c.srv.Close() })
	rem, err := credgate.NewRemote(credgate.RemoteConfig{URL: "http://" + c.addr, Key: key, CallerID: "hub", SignKey: priv,
		Audience: "credgate-test", Retries: -1, Timeout: time.Second, Logf: t.Logf})
	if err != nil {
		t.Fatal(err)
	}
	return c, rem
}

// TestCredPushWakes (BREAK-IT credgate-push-lag): with a remote core, a
// write on any route wakes the pusher and the core holds the new documents
// within a moment — an organization's budget, a member's limits written
// outside any request, a machine joining — and the write is answered as it
// would be embedded: no request waits for the core, none is refused or undone
// for it. With the core gone the writes still stand — one outside the gate
// that changed a document answers 202 with credgate_warning (§5.8 M1) —
// /healthz says how far behind the pusher is, and the core back gets them all.
func TestCredPushWakes(t *testing.T) {
	h, _, _ := policyRig(t)
	onList(t, h, pBob, "bob")
	if code, out := h.post(t, OrgsPath, map[string]any{"org_id": "acme"}); code != 200 {
		t.Fatal(code, out)
	}
	if code, out := h.post(t, OrgMembersPath, map[string]any{"principal": pBob, "org_id": "acme"}); code != 200 {
		t.Fatal(code, out)
	}
	core, _ := remoteCore(t, h)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go h.srv.RunCredPush(ctx)

	if code, out := h.post(t, OrgBudgetPath, map[string]any{"org_id": "acme", "budget": "5h=1k"}); code != 200 {
		t.Fatal(code, out)
	}
	coreHas(t, h.srv, core, "budget org:acme", "org budget")
	jc := mintJoinCode(t, h, "lag")
	if code, _ := joinWith(t, h, jc.Code, "mac-lag", "lagger"); code != 200 {
		t.Fatalf("join: %d", code)
	}
	coreHas(t, h.srv, core, credgate.PolicyMachineNS+"mac-lag", "join")
	if err := h.srv.Store.SetFleetSetting(MemberLimitsPrefix+pBob, "sessions=3", time.Now()); err != nil {
		t.Fatal(err)
	}
	coreHas(t, h.srv, core, "budget p:"+pBob, "a write outside any request")
}

// TestCredPushCoreDown: the core gone, every write still answers as embedded
// and stands; /healthz counts the failed pushes and how long the oldest change
// has waited (counts only); the core back on its database gets every change
// from the pusher, nothing done by hand.
func TestCredPushCoreDown(t *testing.T) {
	h, _, _ := policyRig(t)
	onList(t, h, pBob, "bob")
	if code, out := h.post(t, OrgsPath, map[string]any{"org_id": "acme"}); code != 200 {
		t.Fatal(code, out)
	}
	if code, out := h.post(t, OrgMembersPath, map[string]any{"principal": pBob, "org_id": "acme"}); code != 200 {
		t.Fatal(code, out) // a member: the organization's budget is a document someone is judged by
	}
	c, rem := newRestartableCore(t, nil)
	rehandle(t, h, func() { h.srv.CredRemote = rem })
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go h.srv.RunCredPush(ctx)
	coreHas(t, h.srv, c.st, credgate.PolicyModeKey, "start")

	c.stop()
	// the write stands, and says the core does not have it yet (§5.8 M1: a
	// tightening outside the gate is never a plain 200 while not at the core)
	if code, out := h.post(t, OrgBudgetPath, map[string]any{"org_id": "acme", "budget": "5h=2k"}); code != http.StatusAccepted || out[CredgateWarning] == nil {
		t.Fatalf("org budget with the core gone: %d %v; want 202 with %s", code, out, CredgateWarning)
	}
	if settings, _ := h.srv.Store.FleetSettings(); settings[OrgBudgetPrefix+"acme"] != "5h=2000" {
		t.Fatalf("the write did not stand: %q", settings[OrgBudgetPrefix+"acme"])
	}
	jc := mintJoinCode(t, h, "down")
	if code, _ := joinWith(t, h, jc.Code, "mac-down", "lagger"); code != 200 {
		t.Fatalf("join with the core gone: %d", code)
	}
	var hz map[string]string
	waitFor(t, 5*time.Second, "/healthz to say the pusher is behind", func() bool {
		res, err := http.Get(h.http.URL + "/healthz")
		if err != nil {
			return false
		}
		defer res.Body.Close()
		hz = nil
		_ = json.NewDecoder(res.Body).Decode(&hz)
		return hz["credgate_push"] == "behind" && hz["credgate_push_failures"] != "0"
	})
	for k := range hz {
		if k != "status" && !strings.HasPrefix(k, "credgate_push") {
			t.Errorf("/healthz says %s", k)
		}
	}

	c.start() // the same address and database
	coreHas(t, h.srv, c.st, credgate.PolicyMachineNS+"mac-down", "the core back")
	coreHas(t, h.srv, c.st, credgate.PolicyPersonTemplate, "the core back")
	waitFor(t, 3*time.Second, "/healthz back to ok", func() bool {
		res, err := http.Get(h.http.URL + "/healthz")
		if err != nil {
			return false
		}
		defer res.Body.Close()
		_ = json.NewDecoder(res.Body).Decode(&hz)
		return hz["credgate_push"] == "ok" && hz["credgate_push_failures"] == "0"
	})
}

// TestCredEnsureBeforeUse: a pass issued through the hub is judged by
// documents the core holds as the hub has them at that moment — no
// reconcile ran, the pusher is not running — and a core that cannot be told
// answers the call 503 credgate_unavailable (the core down), undoing nothing.
func TestCredEnsureBeforeUse(t *testing.T) {
	h, node, _, fleet, _ := sessHarness(t)
	core, srv := remoteCore(t, h) // no push yet: the core holds nothing
	if d, _ := core.CredgatePolicy(credgate.PolicyMachineNS + "mac-d"); d != nil {
		t.Fatal("the core already holds m:mac-d")
	}
	issued := sessIssue(t, h, node, fleet, map[string]any{"providers": []string{"claude"}})
	if issued["cred"] == nil {
		t.Fatalf("issue with nothing pushed beforehand: %v", issued)
	}
	if d, _ := core.CredgatePolicy(credgate.PolicyMachineNS + "mac-d"); d == nil {
		t.Fatal("the issue did not push the machine's document first")
	}
	if d, _ := core.CredgatePolicy(credgate.PolicyPersonNS + "gh:1005"); d == nil {
		t.Fatal("the issue did not push the person's document first")
	}
	// the core gone and a change waiting: the call says the core is unavailable
	if err := h.srv.Store.SetFleetSetting(PersonBudgetPrefix+"gh:1005", "5h=1k", time.Now()); err != nil {
		t.Fatal(err)
	}
	srv.Close()
	a := signWorkerAssertion(assertClaims(fleet, time.Now()), HashToken(node))
	st, out := sessDo(t, h, http.MethodPost, "/v1/fleet/session-cred", node, a, map[string]any{"providers": []string{"claude"}})
	if st != http.StatusServiceUnavailable || out["error"] != credgate.UnavailableReason {
		t.Fatalf("issue with the core gone: %d %v; want 503 %s", st, out, credgate.UnavailableReason)
	}
	if settings, _ := h.srv.Store.FleetSettings(); settings[PersonBudgetPrefix+"gh:1005"] != "5h=1k" {
		t.Fatal("the budget write was undone")
	}
}

// TestCredPushTwoReplicas (H1 of #5881's review): two hub replicas, each
// with its own connections to one database, one core. A writes a tightening
// and pushes; B — whose settings cache still holds the old value, and which
// read the old state before A's write — pushes afterwards: the core keeps the
// tightening, and a key A just made (org:<id>) is not dropped. A version is
// the database's: same state, same version on both; a pass that read earlier
// never lands over one that read later.
func TestCredPushTwoReplicas(t *testing.T) {
	h, _, _ := policyRig(t)
	onList(t, h, pBob, "bob")
	if code, out := h.post(t, OrgsPath, map[string]any{"org_id": "acme"}); code != 200 {
		t.Fatal(code, out)
	}
	if code, out := h.post(t, OrgMembersPath, map[string]any{"principal": pBob, "org_id": "acme"}); code != 200 {
		t.Fatal(code, out)
	}
	core, _ := remoteCore(t, h)
	a := h.srv
	st2, err := a.Store.AnotherReplica()
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { st2.Close() })
	b := &Server{Store: st2, CredRemote: a.CredRemote}
	ctx := context.Background()
	if err := a.PushCredDocs(ctx); err != nil {
		t.Fatal(err)
	}
	if err := b.PushCredDocs(ctx); err != nil {
		t.Fatal(err)
	}
	seqA, _ := a.Store.CredDocsSeq()
	seqB, _ := st2.CredDocsSeq()
	if seqA != seqB {
		t.Fatalf("one database, two versions: %d / %d", seqA, seqB)
	}

	// B reads (its cache warm, its translation done) before A's write
	if _, err := st2.FleetSettings(); err != nil {
		t.Fatal(err)
	}
	staleDocs, err := b.CredPushDocs(time.Now())
	if err != nil {
		t.Fatal(err)
	}
	staleSeq, _ := st2.CredDocsSeq()

	// A tightens: a member limit, and a new organization budget key
	if err := a.Store.SetFleetSetting(PersonBudgetPrefix+pBob, "5h=1k", time.Now()); err != nil {
		t.Fatal(err)
	}
	if err := a.Store.SetFleetSetting(OrgBudgetPrefix+"acme", "5h=2k", time.Now()); err != nil {
		t.Fatal(err)
	}
	if err := a.PushCredDocs(ctx); err != nil {
		t.Fatal(err)
	}
	coreHas(t, a, core, "budget p:"+pBob, "A's tightening")
	coreHas(t, a, core, "budget org:acme", "A's new key")
	tight, _ := core.CredgateBudget("p:" + pBob)

	// B's stale read lands late, at the version it read at: refused, nothing changed
	if r := b.pushDocsWire(ctx, staleDocs, staleSeq); r.stale == 0 || r.down != nil || len(r.refused) > 0 {
		t.Fatalf("a pass that read before the write was not held off: %+v", r)
	}
	if d, _ := core.CredgateBudget("p:" + pBob); d == nil || d.Body != tight.Body {
		t.Fatal("B's earlier read overwrote A's tightening")
	}
	if d, _ := core.CredgateBudget("org:acme"); d == nil {
		t.Fatal("B's earlier read dropped A's new org:acme")
	}
	// B's reconcile (its cache still within its 2 s) reads the database and agrees
	if err := b.PushCredDocs(ctx); err != nil {
		t.Fatal(err)
	}
	if d, _ := core.CredgateBudget("p:" + pBob); d == nil || d.Body != tight.Body {
		t.Fatal("B's reconcile put the old budget back")
	}
	if d, _ := core.CredgateBudget("org:acme"); d == nil {
		t.Fatal("B's reconcile dropped org:acme")
	}
	// both at once, many times: the core ends at the database's state
	done := make(chan error, 2)
	for i := 0; i < 5; i++ {
		go func() { done <- a.PushCredDocs(ctx) }()
		go func() { done <- b.PushCredDocs(ctx) }()
		for j := 0; j < 2; j++ {
			if err := <-done; err != nil {
				t.Fatalf("concurrent pushes: %v", err)
			}
		}
	}
	coreHas(t, a, core, "budget p:"+pBob, "after concurrent pushes")
	coreHas(t, b, core, "budget org:acme", "after concurrent pushes")
}

// TestCredPushEmbeddedNothing: embedded the pusher does nothing, the
// documents' version table is never made, /healthz says what it always said.
func TestCredPushEmbeddedNothing(t *testing.T) {
	h, _, _ := policyRig(t)
	if code, out := h.post(t, OrgsPath, map[string]any{"org_id": "acme"}); code != 200 {
		t.Fatal(code, out)
	}
	if code, out := h.post(t, OrgBudgetPath, map[string]any{"org_id": "acme", "budget": "5h=1k"}); code != 200 {
		t.Fatal(code, out)
	}
	if err := h.srv.PushCredDocs(context.Background()); err != nil {
		t.Fatal(err)
	}
	h.srv.RunCredPush(context.Background()) // returns at once
	if _, err := h.srv.Store.CredDocsSeq(); err == nil {
		t.Fatal("embedded made credgate_push_seq")
	}
	res, err := http.Get(h.http.URL + "/healthz")
	if err != nil {
		t.Fatal(err)
	}
	defer res.Body.Close()
	var b bytes.Buffer
	_, _ = b.ReadFrom(res.Body)
	if got := strings.TrimSpace(b.String()); got != `{"status":"ok"}` {
		t.Fatalf("embedded /healthz: %s", got)
	}
}

// TestCredPushPayNotify (H3 of #5881's review): WeChat's payment notice with
// the core unreachable is answered as embedded (204), the order is paid, the
// trial's limits are lifted — and the core back gets the lifted documents
// from the pusher.
func TestCredPushPayNotify(t *testing.T) {
	s, f := newTmHarness(t, "on")
	pid := "p:buyer"
	now := time.Now()
	_ = s.Store.SetFleetSetting(MemberLimitsPrefix+pid, "until=2099-01-01T00:00:00Z,tokens=1000000,sessions=1", now)
	c, rem := newRestartableCore(t, nil)
	s.CredRemote = rem
	s.Fleet = true
	hs := httptest.NewServer(s.Handler())
	t.Cleanup(hs.Close)
	if err := s.PushCredDocs(context.Background()); err != nil {
		t.Fatal(err)
	}
	code, out := tmCall(t, s, s.handleTmOrders, http.MethodPost, TmOrdersPath, pid, map[string]string{"product": "basic_month"})
	if code != http.StatusOK {
		t.Fatalf("order: %d %v", code, out)
	}
	no := out["id"].(string)
	f.pay(no)
	c.stop()
	h, body := f.notify(t, no)
	req, _ := http.NewRequest(http.MethodPost, hs.URL+TmNotifyPath, bytes.NewReader(body))
	req.Header = h
	res, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	res.Body.Close()
	if res.StatusCode != http.StatusNoContent {
		t.Fatalf("notify with the core gone: %d; want 204", res.StatusCode)
	}
	if o, _ := s.Store.TmOrder(no); o.Status != store.TmOrderPaid {
		t.Fatalf("order after the notify: %s", o.Status)
	}
	if set, _ := s.Store.FleetSettings(); set[MemberLimitsPrefix+pid] != "sessions=3" {
		t.Fatalf("trial not lifted with the core gone: %q", set[MemberLimitsPrefix+pid])
	}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	c.start()
	go s.RunCredPush(ctx)
	coreHas(t, s, c.st, "budget p:"+pid, "the core back after the payment")
	coreHas(t, s, c.st, credgate.PolicyPersonNS+pid, "the core back after the payment")
}

func TestCredDocTablesPinned(t *testing.T) {
	h, cnt := countedHarness(t)
	enrollAs(t, h, "mac-a-root", "mac-a", "root")
	if code, out := h.post(t, OrgsPath, map[string]any{"org_id": "acme"}); code != 200 {
		t.Fatal(code, out)
	}
	h.srv.Store.TouchSettings()
	h.srv.Store.TouchIdentity()
	push := func() {
		if _, err := h.srv.CredPushDocs(time.Now()); err != nil {
			t.Fatal(err)
		}
	}
	if cnt == nil {
		// the Postgres leg counts no statements (and skips no test): the
		// translation runs, the SQLite leg reads what it touched
		push()
		return
	}
	q := cnt.measure(push)
	pinned := map[string]bool{"sqlite_master": true}
	for _, tb := range store.CredDocTables {
		pinned[tb] = true
	}
	re := regexp.MustCompile(`(?i)\b(?:FROM|JOIN)\s+([a-z_][a-z0-9_]*)`)
	for _, s := range q {
		for _, m := range re.FindAllStringSubmatch(s, -1) {
			if !pinned[strings.ToLower(m[1])] {
				t.Errorf("the translation reads %s, which store.CredDocTables does not list: %s", m[1], s)
			}
		}
	}
	if len(q) == 0 {
		t.Fatal("no statement counted")
	}
}
