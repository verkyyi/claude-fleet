package api

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"encoding/base64"
	"log"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate/corestore"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate/server"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credvault"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/leader"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/codex"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/model"
)

// remoteVaultCore is a real credential gateway core WITH a vault on its own
// store, the hub its full-range caller (remoteCore's wiring); the hub's
// handler is rebuilt so the remote-mode gates are in its chain.
func remoteVaultCore(t *testing.T, h *harness, ref credvault.Refresher) (*store.Store, *server.Server, *httptest.Server) {
	t.Helper()
	return remoteVaultCoreVia(t, h, ref, nil)
}

// remoteVaultCoreVia is remoteVaultCore with the core's handler wrapped (nil:
// as is) — an older core, a core that answers oddly.
func remoteVaultCoreVia(t *testing.T, h *harness, ref credvault.Refresher, wrap func(http.Handler) http.Handler) (*store.Store, *server.Server, *httptest.Server) {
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
	sealer, err := credvault.NewSealer(bytes.Repeat([]byte{8}, 32))
	if err != nil {
		t.Fatal(err)
	}
	// the checked put (#5908) probes a setup token: this core accepts every one
	vault := &credvault.Vault{Store: st, Sealer: sealer, Refresher: ref, ProbeSetup: func(context.Context, string) error { return nil }}
	core := server.New(server.Config{ID: "credgate-test", Store: st, Vault: vault, SessionKey: make([]byte, 32), Logf: t.Logf})
	var hd http.Handler = core
	if wrap != nil {
		hd = wrap(core)
	}
	srv := httptest.NewServer(hd)
	t.Cleanup(srv.Close)
	rem, err := credgate.NewRemote(credgate.RemoteConfig{URL: srv.URL, Key: key, CallerID: "hub", SignKey: priv, Audience: "credgate-test",
		Retries: -1, Timeout: 5 * time.Second, Logf: t.Logf})
	if err != nil {
		t.Fatal(err)
	}
	h.http.Close()
	h.srv.CredRemote = rem
	h.http = httptest.NewServer(h.srv.Handler())
	return st, core, srv
}

// quotaUpstreams answers the two reads; claude401 refuses the Claude login.
type quotaUpstreams struct {
	srv       *httptest.Server
	mu        sync.Mutex
	claude401 bool
	auths     []string
}

func newQuotaUpstreams(t *testing.T) *quotaUpstreams {
	u := &quotaUpstreams{}
	reset := time.Now().Add(3 * time.Hour).Unix()
	week := time.Now().Add(4 * 24 * time.Hour).Unix()
	u.srv = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		u.mu.Lock()
		u.auths = append(u.auths, r.Header.Get("Authorization"))
		refuse := u.claude401
		u.mu.Unlock()
		switch r.URL.Path {
		case "/v1/messages":
			if refuse {
				http.Error(w, `{"error":{"message":"UPSTREAMBODYTEXT invalid bearer"}}`, http.StatusUnauthorized)
				return
			}
			w.Header().Set("anthropic-ratelimit-unified-5h-utilization", "0.42")
			w.Header().Set("anthropic-ratelimit-unified-5h-reset", strconv.FormatInt(reset, 10))
			w.Header().Set("anthropic-ratelimit-unified-7d-utilization", "0.91")
			w.Header().Set("anthropic-ratelimit-unified-7d-reset", strconv.FormatInt(week, 10))
			w.Write([]byte(`{}`))
		case "/backend-api" + codex.UsagePath:
			writeJSON(w, http.StatusOK, map[string]any{"plan_type": "plus",
				"rate_limit": map[string]any{"allowed": true, "limit_reached": false,
					"primary_window":   map[string]any{"used_percent": 12, "limit_window_seconds": 18000, "reset_at": reset},
					"secondary_window": map[string]any{"used_percent": 34, "limit_window_seconds": 604800, "reset_at": week}},
				"credits": map[string]any{"has_credits": false, "unlimited": false, "balance": "0"}})
		default:
			http.NotFound(w, r)
		}
	}))
	t.Cleanup(u.srv.Close)
	return u
}

// TestCredgateCoreReadsQuota (CRED-GATEWAY §5.6 末尾, P2b; 第二轮 中危 2):
// with a remote core the core reads every source's quota itself, files it
// in its own tables (its selection judges by it), and the hub files the
// reading from the core's event — the subscriptions page and the nodes'
// pool view read it, with no token and no upstream text on the wire; three
// refused reads past the span raise pool_relogin on the hub and mark the
// source on the core, and a good read clears both.
func TestCredgateCoreReadsQuota(t *testing.T) {
	h := newFleetHarness(t)
	coreSt, core, _ := remoteVaultCore(t, h, &stubRefresher{})
	h.srv.HubQuota = &HubQuota{AtCore: true}
	up := newQuotaUpstreams(t)
	ctx := context.Background()

	exp := time.Now().Add(300 * 24 * time.Hour)
	putPool(t, h, credvault.Claude, "real1", credvault.Secret{SetupToken: "sk-ant-oat01-REAL1SECRET", ExpiresAt: &exp, AccountUUID: icloudUUID})
	putPool(t, h, credvault.Codex, "codex-a", credvault.Secret{RefreshToken: "rt-CODEXSECRET", AccountID: "acct-1", IDToken: quotaIDToken("acct-1", "user-1")})

	clock := time.Now().UTC()
	var cmu sync.Mutex
	rd := core.QuotaReader(0)
	rd.ClaudeURL, rd.CodexURL = up.srv.URL+"/v1/messages", up.srv.URL+"/backend-api"+codex.UsagePath
	rd.Now = func() time.Time { cmu.Lock(); defer cmu.Unlock(); return clock }
	tick := func(d time.Duration) { cmu.Lock(); clock = clock.Add(d); cmu.Unlock() }

	if n := rd.Round(ctx); n != 2 {
		t.Fatalf("one round read %d sources, want 2", n)
	}
	// the core's own tables: what its selection reads
	cc := core.Core(nil)
	src, err := cc.Source(store.PoolPrincipal, credvault.Claude, "real1")
	if err != nil || src == nil {
		t.Fatalf("core source: %v %v", src, err)
	}
	id := cc.CredentialID(*src)
	if snap, err := coreSt.LatestLimits(id); err != nil || snap == nil || snap.SevenDay.Utilization != 91 {
		t.Fatalf("the core filed no reading: %+v %v", snap, err)
	}
	if p := cc.Peak(*src, time.Now()); p < 91 {
		t.Fatalf("the core's selection does not see its own reading: peak %v", p)
	}
	if r, err := coreSt.CredentialQuotaRead(id); err != nil || r == nil || r.Error != "" {
		t.Fatalf("read status on the core: %+v %v", r, err)
	}
	// the hub: nothing until it pulls the events
	if v, _ := h.srv.LimitsFor(id); v != nil && v.Available {
		t.Fatalf("the hub had a reading before it pulled the core's events: %+v", v)
	}
	h.srv.CredgateEventsTick(ctx)
	v, err := h.srv.LimitsFor(icloudUUID)
	if err != nil || !v.Available || v.ReadVia != HubQuotaVia || v.FiveHour.Utilization != 42 || v.SevenDay.Utilization != 91 {
		t.Fatalf("claude account view on the hub: %+v %v", v, err)
	}
	lv, err := h.srv.credentialLimits(*src)
	if err != nil || lv.ReadStatus != "ok" || !lv.Available || lv.SevenDay == nil || lv.SevenDay.Utilization != 91 {
		t.Fatalf("subscriptions page view: %+v %v", lv, err)
	}
	cv, err := h.srv.LimitsFor(codex.AccountUUID("acct-1", "user-1"))
	if err != nil || cv.Source != model.SourceCodex || len(cv.Windows) != 2 || cv.Windows[0].Utilization != 12 {
		t.Fatalf("codex view on the hub: %+v %v", cv, err)
	}
	// no token, no upstream text crossed the wire
	evs, err := coreSt.CredgateEventsAfter(0, 100)
	if err != nil {
		t.Fatal(err)
	}
	for _, e := range evs {
		if strings.Contains(e.Body, "SECRET") || strings.Contains(e.Body, "-access-") {
			t.Fatalf("a token in the core's event: %s", e.Body)
		}
	}

	// refused reads: pool_relogin on the hub, the mark on the core
	up.mu.Lock()
	up.claude401 = true
	up.mu.Unlock()
	subject := "claude/real1"
	for i := 1; i <= poolReloginAfter; i++ {
		tick(poolReloginSpan / time.Duration(poolReloginAfter-1))
		rd.Round(ctx)
		h.srv.CredgateEventsTick(ctx)
		_, _, open, _ := h.srv.Store.OpenFleetAlert(store.AlertPoolRelogin, subject)
		if open != (i == poolReloginAfter) {
			t.Fatalf("after %d refused reads: pool_relogin open=%v", i, open)
		}
	}
	c, _ := coreSt.Credential(store.PoolPrincipal, credvault.Claude, "real1")
	if c == nil || !c.ReauthRequired || !strings.Contains(c.RefreshError, "HTTP 401") {
		t.Fatalf("the core did not mark the source: %+v", c)
	}
	evs, _ = coreSt.CredgateEventsAfter(0, 100)
	for _, e := range evs {
		if strings.Contains(e.Body, "UPSTREAMBODYTEXT") {
			t.Fatalf("upstream text crossed the wire: %s", e.Body)
		}
	}
	lv, _ = h.srv.credentialLimits(*src)
	if lv.ReadStatus != "failed" || !strings.Contains(lv.ReadNote, "HTTP 401") {
		t.Fatalf("subscriptions page after refusals: %+v", lv)
	}

	// a good read clears both
	up.mu.Lock()
	up.claude401 = false
	up.mu.Unlock()
	tick(5 * time.Minute)
	rd.Round(ctx)
	h.srv.CredgateEventsTick(ctx)
	if _, _, open, _ := h.srv.Store.OpenFleetAlert(store.AlertPoolRelogin, subject); open {
		t.Fatal("pool_relogin not cleared by a good read")
	}
	if c, _ := coreSt.Credential(store.PoolPrincipal, credvault.Claude, "real1"); c == nil || c.ReauthRequired {
		t.Fatalf("the core's mark not lifted: %+v", c)
	}
}

// Without CCQUOTA_FLEET_HUB_QUOTA=core the readings are still filed (the
// pages show them) but no outcome runs; a pass the hub would sign for a
// relay read is refused, and the hub's own reader reads nothing.
func TestCredgateCoreQuotaHubSide(t *testing.T) {
	h := newFleetHarness(t)
	coreSt, core, _ := remoteVaultCore(t, h, &stubRefresher{})
	up := newQuotaUpstreams(t)
	exp := time.Now().Add(300 * 24 * time.Hour)
	putPool(t, h, credvault.Claude, "real1", credvault.Secret{SetupToken: "sk-ant-oat01-REAL1SECRET", ExpiresAt: &exp, AccountUUID: icloudUUID})
	rd := core.QuotaReader(0)
	rd.ClaudeURL = up.srv.URL + "/v1/messages"
	rd.Round(context.Background())
	h.srv.CredgateEventsTick(context.Background())
	if v, err := h.srv.LimitsFor(icloudUUID); err != nil || !v.Available || v.SevenDay.Utilization != 91 {
		t.Fatalf("hub view without HubQuota: %+v %v", v, err)
	}
	_ = coreSt

	// AtCore: the hub's own reader and its pass stay off
	h.srv.HubQuota = &HubQuota{AtCore: true}
	h.srv.SessionCredKey = bytes.Repeat([]byte{9}, 32)
	up.mu.Lock()
	before := len(up.auths)
	up.mu.Unlock()
	h.srv.ReadHubQuota(context.Background())
	up.mu.Lock()
	after := len(up.auths)
	up.mu.Unlock()
	if after != before {
		t.Fatal("a hub with the core reading read quota itself")
	}
	if _, err := h.srv.HubQuotaPass(); err == nil {
		t.Fatal("a hub with the core reading minted a quota pass")
	}
	if v := h.srv.verifyHubQuotaPass("frq1.1.x", hubQuotaClaudePath, time.Now()); v.ok {
		t.Fatal("a hub with the core reading accepted a quota pass")
	}
	if credgate.QuotaEndpoint != HubQuotaEndpoint {
		t.Fatal("the core files its readings under another endpoint than the pages prefer")
	}
}

// A node's pool reading with a remote core reaches the core AND the hub's
// own tables (the pages read the hub's): before P2b it crossed to the core
// only and the page showed nothing.
func TestCredgateNodeReadingCopied(t *testing.T) {
	h := newFleetHarness(t)
	coreSt, _, _ := remoteVaultCore(t, h, &stubRefresher{})
	snap := &model.LimitsSnapshot{AccountUUID: "cid-x", EndpointID: "ep-1", ObservedAt: time.Now().UTC(), SevenDay: model.Window{Utilization: 55}}
	if err := h.srv.cred().FileLimits(snap, credgate.ReadingByHub); err != nil {
		t.Fatal(err)
	}
	if err := h.srv.coreReadingCopy(snap, nil); err != nil {
		t.Fatal(err)
	}
	for name, st := range map[string]*store.Store{"core": coreSt, "hub": h.srv.Store} {
		if got, err := st.LatestLimits("cid-x"); err != nil || got == nil || got.SevenDay.Utilization != 55 {
			t.Fatalf("%s: %+v %v", name, got, err)
		}
	}
}

// One core replica reads (#5903 review 1): two readers on one core, each
// asking its Leader, read the sources once between them — the one that
// leads; the other reads nothing until it leads.
func TestCredgateCoreQuotaOneReader(t *testing.T) {
	h := newFleetHarness(t)
	_, core, _ := remoteVaultCore(t, h, &stubRefresher{})
	up := newQuotaUpstreams(t)
	exp := time.Now().Add(300 * 24 * time.Hour)
	putPool(t, h, credvault.Claude, "real1", credvault.Secret{SetupToken: "sk-ant-oat01-REAL1SECRET", ExpiresAt: &exp, AccountUUID: icloudUUID})
	ctx := context.Background()
	reads := func() int { up.mu.Lock(); defer up.mu.Unlock(); return len(up.auths) }
	reader := func(lead func(context.Context) bool) *credgate.QuotaReader {
		rd := core.QuotaReader(0)
		rd.ClaudeURL, rd.Leader = up.srv.URL+"/v1/messages", lead
		return rd
	}
	// real electors on Postgres (the tokenledger-pg leg), else the hook alone
	var leadA, leadB func(context.Context) bool
	var ea *leader.Elector
	if u := os.Getenv("CCQUOTA_DB_URL"); u != "" && store.UsesPostgres() {
		var err error
		if ea, err = leader.New(u, "core-a"); err != nil {
			t.Fatal(err)
		}
		eb, err := leader.New(u, "core-b")
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { ea.Close(); eb.Close() })
		// as ccquota credgate serve wires them: the real job, the vaults open
		ra, rb := &credgate.QuotaReader{}, &credgate.QuotaReader{}
		credgate.WireReplicas(ea, nil, ra)
		credgate.WireReplicas(eb, nil, rb)
		leadA, leadB = ra.Leader, rb.Leader
	} else {
		var mu sync.Mutex
		holder := ""
		take := func(name string) func(context.Context) bool {
			return func(context.Context) bool {
				mu.Lock()
				defer mu.Unlock()
				if holder == "" {
					holder = name
				}
				return holder == name
			}
		}
		leadA, leadB = take("a"), take("b")
	}
	a, b := reader(leadA), reader(leadB)
	if n := a.Round(ctx); n != 1 {
		t.Fatalf("the leading replica read %d sources, want 1", n)
	}
	before := reads()
	if n := b.Round(ctx); n != 0 || reads() != before {
		t.Fatalf("the other replica read too: %d sources, %d upstream calls", n, reads()-before)
	}
	if ea != nil { // the leader goes: the other takes over
		ea.Close()
		deadline := time.Now().Add(10 * time.Second)
		for b.Round(ctx) == 0 {
			if time.Now().After(deadline) {
				t.Fatal("the other replica never took the reader over")
			}
			time.Sleep(200 * time.Millisecond)
		}
	}
}

// One hub replica files the core's events (#5903 review 2): with two hub
// replicas on Postgres, only the one leading the alerts sweep pulls — so a
// quota_read's failure streak is counted in one place and the third refused
// read raises pool_relogin wherever the pulls land. On SQLite there is one
// hub (it always leads): the streak half runs, the replica half is skipped.
func TestCredgateEventsOneHubReplica(t *testing.T) {
	h := newFleetHarness(t)
	_, core, _ := remoteVaultCore(t, h, &stubRefresher{})
	up := newQuotaUpstreams(t)
	exp := time.Now().Add(300 * 24 * time.Hour)
	putPool(t, h, credvault.Claude, "real1", credvault.Secret{SetupToken: "sk-ant-oat01-REAL1SECRET", ExpiresAt: &exp, AccountUUID: icloudUUID})
	ctx := context.Background()
	h.srv.HubQuota = &HubQuota{AtCore: true}
	hubs := []*Server{h.srv}
	if u := os.Getenv("CCQUOTA_DB_URL"); u != "" && store.UsesPostgres() {
		b := secondReplica(t, h)
		b.HubQuota = &HubQuota{AtCore: true}
		ea, err := leader.New(u, "hub-a")
		if err != nil {
			t.Fatal(err)
		}
		eb, err := leader.New(u, "hub-b")
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { ea.Close(); eb.Close() })
		h.srv.Elector, b.Elector = ea, eb
		if !ea.Leader(ctx, credgateEventsJob) {
			t.Skip("another process holds the alerts job on this database")
		}
		hubs = []*Server{b, h.srv} // the follower pulls first each time
	}
	clock := time.Now().UTC()
	rd := core.QuotaReader(0)
	rd.ClaudeURL = up.srv.URL + "/v1/messages"
	rd.Now = func() time.Time { return clock }
	up.mu.Lock()
	up.claude401 = true
	up.mu.Unlock()
	for i := 1; i <= poolReloginAfter; i++ {
		clock = clock.Add(poolReloginSpan / time.Duration(poolReloginAfter-1))
		rd.Round(ctx)
		for _, x := range hubs {
			x.CredgateEventsTick(ctx)
		}
		_, _, open, _ := h.srv.Store.OpenFleetAlert(store.AlertPoolRelogin, "claude/real1")
		if open != (i == poolReloginAfter) {
			t.Fatalf("after %d refused reads: pool_relogin open=%v", i, open)
		}
	}
	if len(hubs) == 2 && len(hubs[0].HubQuota.Reads()) != 0 {
		t.Fatalf("the follower filed quota events: %+v", hubs[0].HubQuota.Reads())
	}
}

// The hub's «fresh» follows the core's interval (#5903 review 3): a core
// that reads every 30 minutes keeps a reading fresh for an hour on a hub
// whose own interval is 5 minutes; an embedded hub's Fresh is unchanged.
func TestCredgateQuotaFreshFollowsCore(t *testing.T) {
	h := newFleetHarness(t)
	hq := &HubQuota{AtCore: true, Interval: 5 * time.Minute}
	h.srv.HubQuota = hq
	if got := hq.Fresh(); got != 10*time.Minute {
		t.Fatalf("before any event: %s", got)
	}
	h.srv.fileCoreQuotaRead(credgate.QuotaReadEvent{Provider: "claude", Account: "a", CredentialID: "cid", At: time.Now(), OK: false,
		Error: "HTTP 500", Interval: 30 * time.Minute})
	if got := hq.Fresh(); got != time.Hour {
		t.Fatalf("with the core at 30m: %s, want 1h", got)
	}
	h.srv.fileCoreQuotaRead(credgate.QuotaReadEvent{Provider: "claude", Account: "a", CredentialID: "cid", At: time.Now(), OK: false,
		Error: "HTTP 500", Interval: 2 * time.Minute})
	if got := hq.Fresh(); got != 10*time.Minute {
		t.Fatalf("with the core faster than the hub: %s, want the hub's 10m", got)
	}
	if got := (&HubQuota{Interval: 20 * time.Minute}).Fresh(); got != 40*time.Minute {
		t.Fatalf("embedded Fresh moved: %s", got)
	}
}

// Half configured (#5903 review, low): a hub at core with no event from the
// core says so once; one that hears from it says nothing.
func TestCredgateQuotaSilentWarning(t *testing.T) {
	h := newFleetHarness(t)
	remoteVaultCore(t, h, &stubRefresher{})
	hq := &HubQuota{AtCore: true, Interval: 5 * time.Minute}
	h.srv.HubQuota = hq
	var buf bytes.Buffer
	log.SetOutput(&buf)
	t.Cleanup(func() { log.SetOutput(os.Stderr) })
	start := time.Now()
	h.srv.CoreQuotaSilentCheck(start, start.Add(10*time.Minute))
	if strings.Contains(buf.String(), "WARNING") {
		t.Fatal("warned before three intervals")
	}
	h.srv.CoreQuotaSilentCheck(start, start.Add(16*time.Minute))
	if !strings.Contains(buf.String(), "CCQUOTA_CREDGATE_QUOTA=direct") {
		t.Fatalf("no warning for a silent core: %q", buf.String())
	}
	buf.Reset()
	hq.heardCore(credgate.QuotaReadEvent{At: start.Add(30 * time.Minute)}, h.srv)
	h.srv.CoreQuotaSilentCheck(start, start.Add(31*time.Minute))
	if strings.Contains(buf.String(), "WARNING") {
		t.Fatalf("warned although the core reads: %q", buf.String())
	}
}

// fakeElector is a ReplicaElector for the SQLite leg: who holds QuotaJob,
// and every Release.
type fakeElector struct {
	mu       sync.Mutex
	elected  bool
	name     string
	holder   *string
	released int
}

func (f *fakeElector) Elected() bool { return f.elected }
func (f *fakeElector) Name() string  { return f.name }
func (f *fakeElector) Leader(_ context.Context, job string) bool {
	f.mu.Lock()
	defer f.mu.Unlock()
	if job != credgate.QuotaJob {
		panic("job " + job)
	}
	if *f.holder == "" {
		*f.holder = f.name
	}
	return *f.holder == f.name
}
func (f *fakeElector) Release(job string) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.released++
	if *f.holder == f.name {
		*f.holder = ""
	}
}
func (f *fakeElector) Lock(context.Context, string) (func(), error) { return func() {}, nil }

// A core replica whose vault is locked neither reads nor holds the reader's
// job (#5903 review 2, L5): it gives the job up and the replica that can read
// takes it; the vault's CrossLock is the elector's (several replicas) and
// left alone on a single core. Real electors on Postgres, a fake one on
// SQLite.
func TestCredgateCoreQuotaLockedReplica(t *testing.T) {
	h := newFleetHarness(t)
	_, core, _ := remoteVaultCore(t, h, &stubRefresher{})
	up := newQuotaUpstreams(t)
	exp := time.Now().Add(300 * 24 * time.Hour)
	putPool(t, h, credvault.Claude, "real1", credvault.Secret{SetupToken: "sk-ant-oat01-REAL1SECRET", ExpiresAt: &exp, AccountUUID: icloudUUID})
	ctx := context.Background()
	sealer, err := credvault.NewSealer(bytes.Repeat([]byte{8}, 32))
	if err != nil {
		t.Fatal(err)
	}
	// each replica's own vault: only its lock is read here
	va, vb := &credvault.Vault{Sealer: sealer}, &credvault.Vault{Sealer: sealer}
	va.SetLocked("kms unreachable", time.Now())
	var ea, eb credgate.ReplicaElector
	if u := os.Getenv("CCQUOTA_DB_URL"); u != "" && store.UsesPostgres() {
		la, err := leader.New(u, "core-a")
		if err != nil {
			t.Fatal(err)
		}
		lb, err := leader.New(u, "core-b")
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { la.Close(); lb.Close() })
		if !la.Leader(ctx, credgate.QuotaJob) {
			t.Skip("another process holds the quota job on this database")
		}
		ea, eb = la, lb // a holds the job before its vault's lock is seen
	} else {
		holder := "a"
		ea, eb = &fakeElector{elected: true, name: "a", holder: &holder}, &fakeElector{elected: true, name: "b", holder: &holder}
	}
	reader := func(e credgate.ReplicaElector, v *credvault.Vault) *credgate.QuotaReader {
		rd := core.QuotaReader(0)
		rd.ClaudeURL = up.srv.URL + "/v1/messages"
		credgate.WireReplicas(e, v, rd)
		return rd
	}
	a, b := reader(ea, va), reader(eb, vb)
	if va.CrossLock == nil || va.Replica != "core-a" && va.Replica != "a" {
		t.Fatalf("the vault's CrossLock is not the elector's: %v %q", va.CrossLock != nil, va.Replica)
	}
	if n := a.Round(ctx); n != 0 {
		t.Fatalf("the locked replica read %d sources", n)
	}
	deadline := time.Now().Add(10 * time.Second)
	for b.Round(ctx) == 0 {
		if time.Now().After(deadline) {
			t.Fatal("the replica that can read never took the job from the locked one")
		}
		time.Sleep(200 * time.Millisecond)
	}
	if f, ok := ea.(*fakeElector); ok && f.released == 0 {
		t.Fatal("the locked replica never gave the job up")
	}
	// a single core: no CrossLock, and still no read while locked
	single := &credvault.Vault{Sealer: sealer}
	holder := ""
	one := &fakeElector{name: "one", holder: &holder}
	rd := core.QuotaReader(0)
	rd.ClaudeURL = up.srv.URL + "/v1/messages"
	credgate.WireReplicas(one, single, rd)
	if single.CrossLock != nil {
		t.Fatal("a single core's vault got a CrossLock")
	}
	single.SetLocked("kms unreachable", time.Now())
	if n := rd.Round(ctx); n != 0 {
		t.Fatalf("a single locked core read %d", n)
	}
}

// Every hub replica judges a reading's freshness by the core's interval
// (#5903 review 2, H1): the replica filing the events keeps it in the
// database, a replica that files nothing loads it on its events tick.
func TestCredgateQuotaFreshAcrossReplicas(t *testing.T) {
	h := newFleetHarness(t)
	remoteVaultCore(t, h, &stubRefresher{})
	h.srv.HubQuota = &HubQuota{AtCore: true, Interval: 5 * time.Minute}
	b := secondReplica(t, h)
	b.HubQuota = &HubQuota{AtCore: true, Interval: 5 * time.Minute}
	h.srv.fileCoreQuotaRead(credgate.QuotaReadEvent{Provider: "claude", Account: "a", CredentialID: "cid", At: time.Now(), OK: false,
		Error: "HTTP 500", Interval: 30 * time.Minute})
	if got := h.srv.HubQuota.Fresh(); got != time.Hour {
		t.Fatalf("the filing replica: %s, want 1h", got)
	}
	if got := b.HubQuota.Fresh(); got != 10*time.Minute {
		t.Fatalf("the other replica before its tick: %s", got)
	}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go b.RunCredgateEvents(ctx) // its loop loads the interval, leading or not
	waitFor(t, 5*time.Second, "the other replica to follow the core's interval", func() bool {
		return b.HubQuota.Fresh() == time.Hour
	})
	cancel()
	// the core reads faster again: both back to the hub's own
	h.srv.fileCoreQuotaRead(credgate.QuotaReadEvent{Provider: "claude", Account: "a", CredentialID: "cid", At: time.Now(), OK: false,
		Error: "HTTP 500", Interval: 2 * time.Minute})
	b.coreQuotaEveryLoad()
	if got := b.HubQuota.Fresh(); got != 10*time.Minute {
		t.Fatalf("the other replica after the core sped up: %s", got)
	}
}

// A replica that takes the events back over starts the refused-read streaks
// afresh (#5903 review 2, L3): what it counted before is stale.
func TestCredgateEventsRetakeResetsStreak(t *testing.T) {
	h := newFleetHarness(t)
	remoteVaultCore(t, h, &stubRefresher{})
	hq := &HubQuota{AtCore: true}
	h.srv.HubQuota = hq
	clock := time.Now()
	refused := func() { // a streak must span poolReloginSpan
		clock = clock.Add(poolReloginSpan / time.Duration(poolReloginAfter-1))
		h.srv.fileCoreQuotaRead(credgate.QuotaReadEvent{Provider: "claude", Account: "real1", CredentialID: "cid1", At: clock,
			Error: "HTTP 401"})
	}
	for i := 1; i < poolReloginAfter; i++ {
		refused()
	}
	ctx := context.Background()
	if !h.srv.credgateEventsLead(ctx, true) {
		t.Skip("another process leads the alerts on this database")
	}
	refused() // still leading: the streak goes on and raises
	if _, _, open, _ := h.srv.Store.OpenFleetAlert(store.AlertPoolRelogin, "claude/real1"); !open {
		t.Fatal("a streak kept while leading did not raise pool_relogin")
	}
	if _, err := h.srv.Store.ClearFleetAlert(store.AlertPoolRelogin, "claude/real1", time.Now()); err != nil {
		t.Fatal(err)
	}
	hq.resetStreaks()
	for i := 1; i < poolReloginAfter; i++ {
		refused()
	}
	h.srv.credgateEventsLead(ctx, false) // lost, now taken back
	refused()
	if _, _, open, _ := h.srv.Store.OpenFleetAlert(store.AlertPoolRelogin, "claude/real1"); open {
		t.Fatal("the stale streak from before the handover raised pool_relogin on the first read after it")
	}
}
