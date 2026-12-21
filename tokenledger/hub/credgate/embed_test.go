package credgate

import (
	"context"
	"crypto/ed25519"
	"errors"
	"net/http"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credvault"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/credproxy"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/model"
)

// Every Core method P1 ③a added is exercised here directly on the embedded
// core — no HTTP, no hub/api: a real store and vault, and a fake host (Hub)
// whose answers each test sets.

type fakeHub struct {
	mu        sync.Mutex
	policy    SourcePolicy
	policyErr error
	denied    string
	svcRev    string
	principal string
	over      bool
	overCode  string
	limits    map[string]*model.LimitsSnapshot // by account
	resolves  []string
	audits    []string
}

func (h *fakeHub) SourcePolicy(endpointID, principal string) (SourcePolicy, error) {
	p := h.policy
	p.Principal = principal
	return p, h.policyErr
}
func (h *fakeHub) MachineDenied(string, string, string) (string, error) { return h.denied, nil }
func (h *fakeHub) SvcStandingRevoked(SessionCred, time.Time) (string, error) {
	return h.svcRev, nil
}
func (h *fakeHub) PrincipalForLease(string, string, string, time.Time) (string, error) {
	return h.principal, nil
}
func (h *fakeHub) BudgetVerdict(*PassClaims) (bool, string, string) {
	return h.over, h.overCode, "over budget"
}
func (h *fakeHub) LimitsSnapshot(c Credential) *model.LimitsSnapshot { return h.limits[c.Account] }
func (h *fakeHub) NotePoolResolve(principal string, _ time.Time) {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.resolves = append(h.resolves, principal)
}
func (h *fakeHub) AuditWorker(actor, workerID, _, action, _, detail string, _ time.Time) {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.audits = append(h.audits, actor+" "+workerID+" "+action+" "+detail)
}

type fakeRefresher struct{}

func (fakeRefresher) Refresh(_ context.Context, provider string, s Secret) (Access, Secret, error) {
	exp := time.Now().Add(time.Hour)
	return Access{AccessToken: "AT-" + s.RefreshToken, AccountID: s.AccountID, ExpiresAt: &exp}, s, nil
}

const (
	alice = "gh:1"
	bob   = "gh:2"
	epA   = "ep_a"
)

type fixture struct {
	st   *store.Store
	hub  *fakeHub
	core Core
	key  ed25519.PrivateKey
}

func newFixture(t *testing.T) *fixture {
	t.Helper()
	st, err := store.Open(filepath.Join(t.TempDir(), "hub.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { st.Close() })
	if err := st.EnsureNodes(); err != nil {
		t.Fatal(err)
	}
	sealer, err := credvault.NewSealer(make([]byte, 32))
	if err != nil {
		t.Fatal(err)
	}
	_, priv, _ := ed25519.GenerateKey(nil)
	f := &fixture{st: st, hub: &fakeHub{principal: alice}, key: priv}
	f.core = EmbedWith(Deps{
		Vault:      &credvault.Vault{Store: st, Sealer: sealer, Refresher: fakeRefresher{}},
		Store:      StoreOf(st),
		Policies:   trapPolicies(t, SettingsPolicies(st)),
		Budgets:    trapBudgets(t, SettingsBudgets(st)),
		Hub:        f.hub,
		Readings:   st,
		Limits:     &LimitMemo{},
		Passes:     &PassCache{},
		SessionKey: make([]byte, 32),
		SignKey:    priv,
	})
	return f
}

func (f *fixture) put(t *testing.T, owner, provider, account string) Credential {
	t.Helper()
	s := Secret{RefreshToken: "rt-" + owner + "-" + account}
	if provider == Codex {
		s.AccountID = "acct-" + account
	}
	if err := f.core.Put(owner, provider, account, s); err != nil {
		t.Fatal(err)
	}
	c, err := f.st.Credential(owner, provider, account)
	if err != nil || c == nil {
		t.Fatal(c, err)
	}
	return *c
}

func (f *fixture) setting(t *testing.T, k, v string) {
	t.Helper()
	if err := f.st.SetFleetSetting(k, v, time.Now()); err != nil {
		t.Fatal(err)
	}
}

func (f *fixture) mint(t *testing.T, worker string, providers ...string) (PassClaims, string) {
	t.Helper()
	if len(providers) == 0 {
		providers = PassProviders
	}
	c, tok, err := f.core.MintPass(Claims{Sub: alice, WorkerID: worker, WorkerKey: "k-" + worker, FleetID: "fl",
		Machine: "mac", OSUser: "alice", Endpoint: epA}, MintRequest{Providers: providers, TTL: PassTTL}, time.Now())
	if err != nil {
		t.Fatal(err)
	}
	return c, tok
}

func refusal(t *testing.T, err error, status int, code string) {
	t.Helper()
	var r *Refusal
	if !errors.As(err, &r) || r.Status != status || r.Code != code {
		t.Fatalf("want refusal %d %q, got %v", status, code, err)
	}
}

func accounts(cs []Credential) string {
	var out []string
	for _, c := range cs {
		out = append(out, c.PrincipalID+"/"+c.Account)
	}
	return strings.Join(out, ",")
}

func TestEmbedVerdictFilterDedup(t *testing.T) {
	f := newFixture(t)
	a := f.put(t, PoolPrincipal, Claude, "a")
	b := f.put(t, PoolPrincipal, Claude, "b")
	open := SourcePolicy{}
	if _, why := f.core.Verdict(a, open); why != "" {
		t.Fatal("unrestricted denied:", why)
	}
	only := SourcePolicy{Principal: alice, User: Allow{Set: true, IDs: map[string]bool{NormSubID(f.core.CredentialID(a)): true}}}
	if _, why := f.core.Verdict(b, only); !strings.Contains(why, "not in person gh:1's allowlist") {
		t.Fatal(why)
	}
	if got := accounts(f.core.FilterByPolicy([]Credential{a, b}, only)); got != "pool/a" {
		t.Fatal(got)
	}
	if got := accounts(f.core.Dedup([]Credential{a, a, b})); got != "pool/a,pool/b" {
		t.Fatal(got)
	}
}

func TestEmbedSourcesOrderPauseReauth(t *testing.T) {
	f := newFixture(t)
	f.put(t, PoolPrincipal, Claude, "pool-b")
	f.put(t, PoolPrincipal, Claude, "pool-a")
	f.put(t, alice, Claude, "own")
	f.put(t, alice, Claude, "own-paused")
	f.setting(t, OwnPausedKey(alice, Claude, "own-paused"), "on")
	f.put(t, PoolPrincipal, Codex, "x")
	got, err := f.core.Sources(alice, epA, Claude)
	if err != nil {
		t.Fatal(err)
	}
	if accounts(got) != "gh:1/own,pool/pool-a,pool/pool-b" {
		t.Fatal(accounts(got))
	}
	if _, err := f.core.Sources("", epA, Claude); err == nil {
		t.Fatal("no principal must be an error")
	}
	f.hub.policyErr = errors.New("policy unreadable")
	if _, err := f.core.Sources(alice, epA, Claude); err == nil {
		t.Fatal("an unreadable policy is an error, never all")
	}
	f.hub.policyErr = nil
	f.hub.policy = SourcePolicy{User: Allow{Set: true, None: true}}
	if got, _ := f.core.Sources(alice, epA, Claude); len(got) != 0 {
		t.Fatal(accounts(got))
	}
	if why := f.core.NoSourceWhy(alice, epA, Claude); !strings.Contains(why, "pool/pool-a — person gh:1 has no allowlist") {
		t.Fatal(why)
	}
}

func TestEmbedBindSticksAndRepicks(t *testing.T) {
	f := newFixture(t)
	f.put(t, PoolPrincipal, Claude, "a")
	f.put(t, PoolPrincipal, Claude, "b")
	now := time.Now()
	b, err := f.core.Bind("w1", alice, epA, Claude, now)
	if err != nil || b.Account != "a" || b.SetBy != "auto" {
		t.Fatal(b, err)
	}
	if again, _ := f.core.Bind("w1", alice, epA, Claude, now); again.Rev != b.Rev || again.Account != "a" {
		t.Fatal("binding did not stick", again)
	}
	// a full account goes last: a new session is bound to b
	f.hub.limits = map[string]*model.LimitsSnapshot{"a": {SevenDay: model.Window{Utilization: 100}}}
	if nb, _ := f.core.Bind("w2", alice, epA, Claude, now); nb.Account != "b" {
		t.Fatal(nb)
	}
	// no account at all: the capacity error
	if _, err := f.core.Bind("w3", alice, epA, DeepSeek, now); !errors.Is(err, ErrNoProviderAccount) {
		t.Fatal(err)
	}
}

func TestEmbedLimitsHeadroomPeakYield(t *testing.T) {
	f := newFixture(t)
	a := f.put(t, PoolPrincipal, Claude, "a")
	b := f.put(t, PoolPrincipal, Claude, "b")
	now := time.Now()
	reset := now.Add(time.Hour)
	f.hub.limits = map[string]*model.LimitsSnapshot{
		"a": {FiveHour: model.Window{Utilization: 100, ResetsAt: &reset}},
		"b": {SevenDay: model.Window{Utilization: 85}},
	}
	if why := f.core.AtLimit(a, now); why != "5h" {
		t.Fatal(why)
	}
	if p := f.core.Peak(b, now); p != 85 {
		t.Fatal(p)
	}
	if got := accounts(f.core.ByHeadroom([]Credential{a, b}, now)); got != "pool/b,pool/a" {
		t.Fatal(got)
	}
	// a service yields at its threshold: 80 by default, 90 when set
	if got := f.core.SvcYield("svc:x", []Credential{a, b}, now); len(got) != 0 {
		t.Fatal(accounts(got))
	}
	f.setting(t, SvcYieldKey("svc:x"), "90")
	if got := accounts(f.core.SvcYield("svc:x", []Credential{a, b}, now)); got != "pool/b" {
		t.Fatal(got)
	}
	// a reported 429 holds a Claude account out until it lapses
	f.hub.limits = nil
	d := f.core.(embedded).d
	d.Limits.Mark(Claude, PoolPrincipal, f.core.CredentialID(b), now.Add(time.Minute))
	if why := f.core.AtLimit(b, now); why != "429" {
		t.Fatal(why)
	}
	if why := f.core.AtLimit(b, now.Add(2*time.Minute)); why != "" {
		t.Fatal(why)
	}
}

func TestEmbedCodexQuotaInputsSelect(t *testing.T) {
	f := newFixture(t)
	x := f.put(t, PoolPrincipal, Codex, "x")
	y := f.put(t, PoolPrincipal, Codex, "y")
	now := time.Now()
	if q := f.core.CodexQuotaFor(x, now); q.State != "unknown" || q.Account != "x" || !q.RefreshHealthy {
		t.Fatalf("%+v", q)
	}
	if q := f.core.CodexQuota(x, now, PlanCapacityCatalog{Mode: "off"}); q.Reason != "missing_reading" {
		t.Fatalf("%+v", q)
	}
	b := SessionBind{WorkerID: "w"}
	in := f.core.CodexInputs([]Credential{x, y}, b, now, PlanCapacityCatalog{Mode: "off"})
	if len(in) != 2 || in[0].LivePassBindings == nil {
		t.Fatalf("%+v", in)
	}
	pick, why := f.core.CodexSelect([]Credential{x, y}, b, now, false)
	if pick.Account != "x" || why != "initial_conservative_order" {
		t.Fatal(pick.Account, why)
	}
}

func TestEmbedAffinityAndLeaseIdentified(t *testing.T) {
	f := newFixture(t)
	x := f.put(t, PoolPrincipal, Codex, "x")
	now := time.Now()
	id := f.core.CredentialID(x)
	ch, err := f.core.AffinityChoice(alice, epA, CodexAffinity{Owner: PoolPrincipal, CredentialID: id}, now, true)
	if err != nil || ch.Account != "x" {
		t.Fatal(ch, err)
	}
	if _, err := f.core.AffinityChoice(alice, epA, CodexAffinity{Owner: PoolPrincipal, CredentialID: "cred:other"}, now, true); err == nil {
		t.Fatal("an unknown source must be refused")
	}
	b, _, err := f.core.AffinityBind("w", alice, epA, credproxy.CodexRoute{Independent: true}, now)
	if err != nil || b.Account != "x" {
		t.Fatal(b, err)
	}
	// an unreadable shape with nothing to pin it stays on the session's binding
	if b, _, err := f.core.AffinityBind("w", alice, epA, credproxy.CodexRoute{Unknown: true, Gaps: []string{"content[].type:input_video"}}, now); err != nil || b.Account != "x" {
		t.Fatal(b, err)
	}
	acc, ident, err := f.core.LeaseIdentified(context.Background(), PoolPrincipal, Codex, "x")
	if err != nil || ident != id || acc.AccountID != "acct-x" {
		t.Fatal(acc, ident, err)
	}
	if _, _, err := f.core.LeaseIdentified(context.Background(), PoolPrincipal, Codex, "nope"); !errors.Is(err, ErrNoCredential) {
		t.Fatal(err)
	}
}

// TestEmbedAffinityRefusesOnlyOnConflict: a Codex request the classifier
// cannot read whole, or one carrying references nobody recorded, goes out on
// its conversation's account and is noted as a codex_shape_gap; only a
// conflict is refused (Q61H: a viewed .wav's input_audio bricked a session).
func TestEmbedAffinityRefusesOnlyOnConflict(t *testing.T) {
	f := newFixture(t)
	x := f.put(t, PoolPrincipal, Codex, "x")
	y := f.put(t, PoolPrincipal, Codex, "y")
	now := time.Now()
	ref := func(s string) string { return credproxy.CodexReference("id", s) }
	src := func(c Credential, acct string) CodexAffinity {
		return CodexAffinity{Owner: PoolPrincipal, Account: c.Account, CredentialID: f.core.CredentialID(c), AccountKey: credproxy.CodexReference("account", acct)}
	}
	if err := f.st.RecordCodexAffinity("w", []string{ref("r1"), ref("r2")}, src(x, "acct-x"), now); err != nil {
		t.Fatal(err)
	}
	audits := func() int { f.hub.mu.Lock(); defer f.hub.mu.Unlock(); return len(f.hub.audits) }
	bind := func(worker string, route credproxy.CodexRoute) (string, error) {
		b, _, err := f.core.AffinityBind(worker, alice, epA, route, now)
		return b.Account, err
	}
	for _, tc := range []struct {
		name   string
		worker string
		route  credproxy.CodexRoute
		want   string // account, or "!" + the refusal
		noted  bool
	}{
		{"recorded, readable: no gap", "w", credproxy.CodexRoute{References: []string{ref("r1"), ref("r2")}}, "x", false},
		{"recorded, unreadable part", "w", credproxy.CodexRoute{Unknown: true, Gaps: []string{"content[].type:input_audio"}, References: []string{ref("r1")}}, "x", true},
		{"older proxy: unknown without gaps", "w", credproxy.CodexRoute{Unknown: true, References: []string{ref("r2")}}, "x", true},
		{"one unrecorded beside recorded", "w", credproxy.CodexRoute{References: []string{ref("r1"), ref("fco_client")}}, "x", true},
		{"none recorded: the worker's one origin", "w", credproxy.CodexRoute{References: []string{ref("fco_client")}}, "x", true},
		{"unknown, no refs: the worker's one origin", "w", credproxy.CodexRoute{Unknown: true}, "x", true},
		{"none recorded on a worker with no records", "w2", credproxy.CodexRoute{References: []string{ref("r1")}}, "!unknown_reference", false},
		{"malformed reference", "w", credproxy.CodexRoute{References: []string{"zz"}}, "!unknown_reference", false},
	} {
		before := audits()
		got, err := bind(tc.worker, tc.route)
		if err != nil {
			got = "!" + err.Error()
		}
		if got != tc.want || (audits() > before) != tc.noted {
			t.Fatalf("%s: got %q noted=%v, want %q noted=%v", tc.name, got, audits() > before, tc.want, tc.noted)
		}
	}
	f.hub.mu.Lock()
	last := f.hub.audits[len(f.hub.audits)-1]
	f.hub.mu.Unlock()
	if !strings.Contains(last, "credproxy w "+AuditCodexShapeGap+" ") || !strings.Contains(last, `"decision":"worker_origin"`) {
		t.Fatal(last)
	}
	// A second account in the worker's records is a conflict, never a guess.
	if err := f.st.RecordCodexAffinity("w", []string{ref("r3")}, src(y, "acct-y"), now); err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct {
		route credproxy.CodexRoute
		want  string
	}{
		{credproxy.CodexRoute{References: []string{ref("r1"), ref("r3")}}, "mixed_accounts"},
		{credproxy.CodexRoute{Unknown: true, References: []string{ref("r1"), ref("r3")}}, "mixed_accounts"},
		{credproxy.CodexRoute{References: []string{ref("fco_client")}}, "unknown_reference"},
		{credproxy.CodexRoute{Unknown: true}, "unknown_request_shape"},
	} {
		if _, err := bind("w", tc.route); err == nil || err.Error() != tc.want {
			t.Fatalf("%+v: %v, want %s", tc.route, err, tc.want)
		}
	}
	// recorded refs still pin the account they name, unreadable part or not
	if got, err := bind("w", credproxy.CodexRoute{Unknown: true, References: []string{ref("r3"), ref("fco_client")}}); err != nil || got != "y" {
		t.Fatal(got, err)
	}
}

func TestEmbedPassCodec(t *testing.T) {
	f := newFixture(t)
	if !f.core.PassOn() || f.core.PassPub() == "" || f.core.PassPubPrev() != "" {
		t.Fatal("pass keys")
	}
	now := time.Now()
	c := PassClaims{V: 2, ID: "sc_1", Principal: alice, Iat: now.Unix(), Exp: now.Add(time.Hour).Unix()}
	tok, err := f.core.SignPass(c)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.HasPrefix(tok, Pass2Prefix+".") {
		t.Fatal(tok)
	}
	if got, why := f.core.ParsePass(tok, now); why != "" || got.ID != "sc_1" {
		t.Fatal(got, why)
	}
	c.V = 1
	h1, _ := f.core.SignPass(c)
	if _, why := f.core.ParsePass(h1, now.Add(2*time.Hour)); why != "expired" {
		t.Fatal(why)
	}
	if _, why := f.core.ParsePass(h1[:len(h1)-2]+"xx", now); why != PassSigBad {
		t.Fatal(why)
	}
	off := EmbedWith(Deps{})
	if v, _ := off.VerifyPass(tok, "", "", false, now); v.Reason != PassOff {
		t.Fatal(v)
	}
}

func TestEmbedMintVerifyRenewRevoke(t *testing.T) {
	f := newFixture(t)
	now := time.Now()
	c, tok := f.mint(t, "w1", Claude)
	v, _ := f.core.VerifyPass(tok, alice, Claude, false, now)
	if !v.Valid {
		t.Fatal(v)
	}
	if v, _ := f.core.VerifyPass(tok, bob, "", false, now); v.Reason != "issued to another principal" {
		t.Fatal(v)
	}
	if v, _ := f.core.VerifyPass(tok, "", Codex, false, now); v.Reason != "does not cover codex" {
		t.Fatal(v)
	}
	if ep := f.core.PassEndpoint(c.ID, now); ep != epA {
		t.Fatal(ep)
	}
	// the machine's policy turns it off — not a revocation; cached ≤ 30 s
	f.hub.denied = "not on this machine"
	if v, _ := f.core.VerifyPass(tok, "", "", false, now); !v.Valid {
		t.Fatal("the cache should still answer", v)
	}
	if v, _ := f.core.VerifyPass(tok, "", "", true, now); v.Valid || v.Revoked || !strings.HasPrefix(v.Reason, MachineDisabledWord) {
		t.Fatal(v)
	}
	f.core.ForgetPass("")
	f.hub.denied = ""
	// renewal: the issuing node only, the login still that person
	if _, err := f.core.RenewPass(Claims{Endpoint: "ep_other"}, tok, now); err == nil {
		t.Fatal("another node renewed")
	} else {
		refusal(t, err, http.StatusNotFound, "not_found")
	}
	f.hub.principal = bob
	_, err := f.core.RenewPass(Claims{Endpoint: epA}, tok, now)
	refusal(t, err, http.StatusForbidden, RefuseNoPrincipal)
	f.hub.principal = alice
	rn, err := f.core.RenewPass(Claims{Endpoint: epA}, tok, now.Add(time.Minute))
	if err != nil || rn.Claims.ID != c.ID || rn.Claims.Exp <= c.Exp || rn.Lapsed {
		t.Fatal(rn, err)
	}
	// listing
	if rows, err := f.core.Passes(true, now, 10); err != nil || len(rows) != 1 {
		t.Fatal(rows, err)
	}
	if n, err := f.core.PassesSignedBefore(now.Add(time.Hour), now); err != nil || n != 1 {
		t.Fatal(n, err)
	}
	// revocation: another node cannot; the issuing one can, once
	_, _, err = f.core.RevokePass(c.ID, "ep_other", "x", "", now)
	refusal(t, err, http.StatusNotFound, "not_found")
	if _, ok, err := f.core.RevokePass(c.ID, epA, "node:alice@mac", "done", now); !ok || err != nil {
		t.Fatal(ok, err)
	}
	if _, ok, _ := f.core.RevokePass(c.ID, "", "operator", "", now); ok {
		t.Fatal("revoked twice")
	}
	if v, _ := f.core.VerifyPass(tok, "", "", false, now); v.Valid || !v.Revoked {
		t.Fatal(v)
	}
	// a revoked person is refused a new pass; a machine policy too
	if err := f.st.Revoke("mac", alice, "test", now); err != nil {
		t.Fatal(err)
	}
	_, _, err = f.core.MintPass(Claims{Sub: alice, Machine: "mac", Endpoint: epA}, MintRequest{Providers: PassProviders, TTL: PassTTL}, now)
	refusal(t, err, http.StatusForbidden, RefuseRevoked)
	f.hub.denied = "off"
	_, _, err = f.core.MintPass(Claims{Sub: bob, Machine: "mac", Endpoint: epA}, MintRequest{Providers: PassProviders, TTL: PassTTL}, now)
	refusal(t, err, http.StatusForbidden, RefuseMachineOff)
}

func TestEmbedInspectAndPreflight(t *testing.T) {
	f := newFixture(t)
	now := time.Now()
	_, tok := f.mint(t, "w1", Codex)
	out, ok := f.core.InspectPass(Claims{Endpoint: epA}, InspectRequest{Original: tok, Effective: tok, WorkerID: "w1", Provider: Codex}, epA, now)
	if !ok || out["principal"] != alice || out["binding"] != nil {
		t.Fatal(out, ok)
	}
	if _, ok := f.core.InspectPass(Claims{Endpoint: epA}, InspectRequest{Original: tok, Effective: tok, WorkerID: "w1", Provider: Codex}, "ep_other", now); ok {
		t.Fatal("another node attested the pass")
	}
	cl := Claims{Sub: alice, Machine: "mac", Endpoint: epA}
	if v, why, _ := f.core.Preflight(cl, Codex); v != "refuse" || !strings.HasPrefix(why, "no codex subscription") {
		t.Fatal(v, why)
	}
	f.put(t, PoolPrincipal, Codex, "x")
	if v, _, n := f.core.Preflight(cl, Codex); v != "ok" || n != 1 {
		t.Fatal(v, n)
	}
	f.hub.denied = "off"
	if v, why, _ := f.core.Preflight(cl, Codex); v != "refuse" || !strings.HasPrefix(why, MachineDisabledWord) {
		t.Fatal(v, why)
	}
}

func TestEmbedResolve(t *testing.T) {
	f := newFixture(t)
	f.put(t, PoolPrincipal, Claude, "a")
	now := time.Now()
	_, tok := f.mint(t, "w1", Claude)
	ctx := context.Background()
	out, err := f.core.Resolve(ctx, credproxy.ResolveRequest{Cred: tok, Provider: Claude}, now)
	if err != nil || !out.Valid || out.Account != "a" || out.AccessToken == "" || out.CredentialID == "" || out.SessionPub == "" {
		t.Fatalf("%+v %v", out, err)
	}
	if len(f.hub.resolves) != 1 || f.hub.resolves[0] != alice {
		t.Fatal(f.hub.resolves)
	}
	f.hub.over, f.hub.overCode = true, "person_budget_exceeded"
	if out, _ := f.core.Resolve(ctx, credproxy.ResolveRequest{Cred: tok, Provider: Claude}, now); out.Valid || out.Error != "person_budget_exceeded" {
		t.Fatalf("%+v", out)
	}
	f.hub.over = false
	if out, _ := f.core.Resolve(ctx, credproxy.ResolveRequest{Cred: "fcp-h1.x.y", Provider: Claude}, now); out.Valid || out.Reason == "" {
		t.Fatalf("%+v", out)
	}
	// an empty Claude pool is capacity, said with its own code
	_, dtok := f.mint(t, "w2", DeepSeek)
	if out, _ := f.core.Resolve(ctx, credproxy.ResolveRequest{Cred: dtok, Provider: DeepSeek}, now); out.Valid || out.Error != "no_credential" {
		t.Fatalf("%+v", out)
	}
	_, err = f.core.Resolve(ctx, credproxy.ResolveRequest{Cred: tok, Provider: Claude, Codex: &credproxy.CodexRoute{Independent: true}}, now)
	refusal(t, err, http.StatusBadRequest, "invalid_argument")
}

func TestEmbedRebind(t *testing.T) {
	f := newFixture(t)
	f.put(t, PoolPrincipal, Claude, "a")
	b := f.put(t, PoolPrincipal, Claude, "b")
	now := time.Now()
	_, tok := f.mint(t, "w1", Claude)
	ctx := context.Background()
	first, err := f.core.Resolve(ctx, credproxy.ResolveRequest{Cred: tok, Provider: Claude}, now)
	if err != nil || first.Account != "a" {
		t.Fatal(first, err)
	}
	a, _ := f.st.Credential(PoolPrincipal, Claude, "a")
	out, err := f.core.Rebind(ctx, RebindRequest{Cred: tok, Provider: Claude, Account: "a", Owner: PoolPrincipal,
		CredentialID: f.core.CredentialID(*a)}, now)
	if err != nil || out.Account != "b" || out.RebindFrom != "pool · a" || out.BindRev != first.BindRev+1 {
		t.Fatalf("%+v %v", out, err)
	}
	if len(f.hub.audits) != 1 || !strings.Contains(f.hub.audits[0], "quota 429 on pool · a") {
		t.Fatal(f.hub.audits)
	}
	// a second 429 on the old account moves nothing (compare and swap)
	again, _ := f.core.Rebind(ctx, RebindRequest{Cred: tok, Provider: Claude, Account: "a", Owner: PoolPrincipal}, now)
	if again.Account != b.Account || again.RebindFrom != "" {
		t.Fatalf("%+v", again)
	}
}

func TestEmbedGetSetBind(t *testing.T) {
	f := newFixture(t)
	f.put(t, PoolPrincipal, Claude, "a")
	f.put(t, PoolPrincipal, Claude, "b")
	now := time.Now()
	_, _, err := f.core.GetBind("w1", "", now)
	refusal(t, err, http.StatusNotFound, "not_found")
	f.mint(t, "w1", Claude)
	_, err = f.core.SetBind("w1", "", "nope", "a", "", "operator", now)
	refusal(t, err, http.StatusBadRequest, "invalid_argument")
	_, err = f.core.SetBind("w1", "", Claude, "zzz", "", "operator", now)
	refusal(t, err, http.StatusNotFound, "not_found")
	b, err := f.core.SetBind("w1", epA, Claude, "b", "", "node:alice@mac", now)
	if err != nil || b.Account != "b" || b.SetBy != "node:alice@mac" {
		t.Fatal(b, err)
	}
	principal, binds, err := f.core.GetBind("w1", epA, now)
	if err != nil || principal != alice || len(binds) != 1 || binds[0].Account != "b" {
		t.Fatal(principal, binds, err)
	}
	_, _, err = f.core.GetBind("w1", "ep_other", now)
	refusal(t, err, http.StatusNotFound, "not_found")
}

func TestEmbedCapacityAndPreview(t *testing.T) {
	f := newFixture(t)
	now := time.Now()
	cur, hist, err := f.core.Capacity()
	if err != nil || len(hist) != 0 {
		t.Fatal(cur, hist, err)
	}
	next, err := f.core.SetCapacity(PlanCapacityCatalog{Mode: "shadow"}, cur.Revision, "admin", now)
	if err != nil || next.Revision != cur.Revision+1 {
		t.Fatal(next, err)
	}
	_, err = f.core.SetCapacity(PlanCapacityCatalog{Mode: "off"}, cur.Revision, "admin", now)
	refusal(t, err, http.StatusConflict, "")
	_, err = f.core.CodexPreview("w1", false, now)
	refusal(t, err, http.StatusNotFound, "")
	f.mint(t, "w1", Claude)
	_, err = f.core.CodexPreview("w1", false, now)
	refusal(t, err, http.StatusForbidden, "")
	f.mint(t, "w2", Codex)
	f.put(t, PoolPrincipal, Codex, "x")
	out, err := f.core.CodexPreview("w2", true, now)
	if err != nil || out["policy"] != "codex-capacity-v2" || out["mutates_bindings"] != false {
		t.Fatal(out, err)
	}
	if p := out["proposed"].(map[string]any); p["account"] != "x" {
		t.Fatal(p)
	}
}

func TestSourcePolicyRules(t *testing.T) {
	c := Credential{PrincipalID: PoolPrincipal, Provider: Claude, Account: "a", PoolID: "p1"}
	pods := SourcePolicy{Machine: "pod-1", PodProviders: map[string]bool{Codex: true}}
	if why := pods.Check(Claude, "x"); !strings.Contains(why, "cluster pods are Codex-only (fleet.cred_pod_providers=codex)") {
		t.Fatal(why)
	}
	trial := SourcePolicy{Sources: map[string]bool{SourceBYO: true}}
	if why := trial.SourcesWhy(c); !strings.Contains(why, "trials use only their own subscription") {
		t.Fatal(why)
	}
	reach := &PoolReach{Principal: alice, Rank: map[string]int{"p2": 0}, Unreach: map[string]string{"p1": "pool p1 is disabled"}, Gate: true}
	if why := reach.Why(c); why != "pool p1 is disabled" {
		t.Fatal(why)
	}
	d := c
	d.PoolID, d.Account = "p2", "d"
	if got := accounts(reach.Order([]Credential{c, d})); got != "pool/d,pool/a" {
		t.Fatal(got)
	}
	if !(Allow{}).Permits("") || (Allow{Set: true, IDs: map[string]bool{"u": true}}).Permits("v") {
		t.Fatal("permits")
	}
}
