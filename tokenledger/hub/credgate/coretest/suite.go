// Package coretest is the core's shared suite (§7 ④): one run of every Core
// method and every way a call fails — off, locked, a new login needed, refresh
// unavailable, over budget, revoked, replayed, withdrawn, paused, and the
// session binding's compare and swap — against whichever core the factory
// hands it. hub/api runs it twice, the embedded core over SQLite (Postgres on
// the store's Postgres leg) and the same core reached through Remote, and
// Compare holds the two transcripts to each other line by line; where they
// differ by design is the hard-coded list in known.go, one line each.
package coretest

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"net/url"
	"reflect"
	"regexp"
	"sort"
	"strings"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate/corestore"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credvault"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/credproxy"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/model"
)

// Line is one step of a run: its name and what the core answered, as JSON
// with the run's own random values (pass ids, tokens, sealed blobs) replaced
// by their order of appearance.
type Line struct {
	Step string
	Got  string
}

// run is one pass of the suite.
type run struct {
	t     *testing.T
	f     Fixture
	c     credgate.Core // f, through the recorder
	off   credgate.Core // f.Off(), through the recorder
	calls *calls
	lines []Line
	vol   map[string]string // a run's random value → its placeholder
	order []string
}

// sentinels are the error values a caller tests with errors.Is.
var sentinels = map[string]error{
	"ErrNoCredential":       credgate.ErrNoCredential,
	"ErrLocked":             credgate.ErrLocked,
	"ErrReauthRequired":     credgate.ErrReauthRequired,
	"ErrRefreshUnavailable": credgate.ErrRefreshUnavailable,
	"ErrRefreshFailed":      credgate.ErrRefreshFailed,
	"ErrUpstreamWithdrawn":  credgate.ErrUpstreamWithdrawn,
	"ErrNotBedrock":         credgate.ErrNotBedrock,
	"ErrImportExists":       credgate.ErrImportExists,
	"ErrImportMissing":      credgate.ErrImportMissing,
	"ErrUnavailable":        credgate.ErrUnavailable,
	"ErrRemoteUnsupported":  credgate.ErrRemoteUnsupported,
	"ErrNoProviderAccount":  credgate.ErrNoProviderAccount,
	"ErrStaleDoc":           corestore.ErrStaleDoc,
}

// errWord is an error as the transcript holds it: the sentinels it is, the
// refusal it carries, its words.
func errWord(err error) any {
	if err == nil {
		return nil
	}
	var is []string
	for name, s := range sentinels {
		if errors.Is(err, s) {
			is = append(is, name)
		}
	}
	sort.Strings(is)
	// the word a caller reads (⑤b): an error's own text stays on the core
	// that raised it — compared by the word both ways answer, never the text
	m := map[string]any{"is": is, "msg": credgate.PublicWord(err)}
	var rf *credgate.Refusal
	if errors.As(err, &rf) {
		m["refusal"] = fmt.Sprintf("%d %s", rf.Status, rf.Code)
	}
	var pr *credgate.ProviderRefusal
	if errors.As(err, &pr) {
		m["provider_refusal"] = fmt.Sprintf("%d %s", pr.Status, pr.Code)
	}
	return m
}

// note remembers a random value of this run (a pass id, a token), so the
// transcript names it by its order and the two legs compare.
func (r *run) note(kind, v string) {
	if v == "" || r.vol[v] != "" {
		return
	}
	r.vol[v] = fmt.Sprintf("<%s%d>", kind, len(r.vol)+1)
	r.order = append(r.order, v)
}

var sealedRe = regexp.MustCompile(`"sealed":"[^"]*"`)

// refRe is a reference to a core's log line (⑤b): random, like an id.
var refRe = regexp.MustCompile(`\(ref [0-9a-f]+\)`)

// rec writes one step: each value as JSON (an error as errWord).
func (r *run) rec(step string, vals ...any) string {
	r.t.Helper()
	out := make([]any, len(vals))
	for i, v := range vals {
		if err, ok := v.(error); ok {
			out[i] = errWord(err)
			continue
		}
		out[i] = v
	}
	b, err := json.Marshal(out)
	if err != nil {
		r.t.Fatalf("%s: %v", step, err)
	}
	// canonical: maps and structs alike, keys sorted
	var canon any
	if err := json.Unmarshal(b, &canon); err == nil {
		b, _ = json.Marshal(canon)
	}
	s := string(b)
	// longest first: a token holds its pass id
	keys := append([]string(nil), r.order...)
	sort.Slice(keys, func(i, j int) bool { return len(keys[i]) > len(keys[j]) })
	for _, k := range keys {
		s = strings.ReplaceAll(s, k, r.vol[k])
	}
	s = sealedRe.ReplaceAllString(s, `"sealed":"<sealed>"`)
	s = refRe.ReplaceAllString(s, "(ref <ref>)")
	r.lines = append(r.lines, Line{Step: step, Got: s})
	return s
}

// e is an error for rec: a nil error stays a JSON null.
func e(err error) any {
	if err == nil {
		return nil
	}
	return err
}

func (r *run) must(step string, ok bool, why string, args ...any) {
	r.t.Helper()
	if !ok {
		r.t.Errorf("%s [%s]: "+why, append([]any{step, r.f.Mode()}, args...)...)
	}
}

// try records fn's values, or "panic" when it panicked (the embedded core
// with no vault reads a nil vault — known.go).
func (r *run) try(step string, fn func() []any) {
	r.t.Helper()
	var vals []any
	p := func() (p bool) {
		defer func() {
			if recover() != nil {
				p = true
			}
		}()
		vals = fn()
		return false
	}()
	if p {
		r.rec(step, "panic")
		return
	}
	r.rec(step, vals...)
}

// Run runs the suite against the core newCore returns (it must also be a
// Fixture) and gives back its transcript.
func Run(t *testing.T, newCore func(t *testing.T) credgate.Core) []Line {
	t.Helper()
	got := newCore(t)
	f, ok := got.(Fixture)
	if !ok {
		t.Fatalf("coretest: %T is not a coretest.Fixture", got)
	}
	cs := &calls{}
	r := &run{t: t, f: f, c: &recorder{c: f, calls: cs}, calls: cs, vol: map[string]string{}}
	r.off = &recorder{c: f.Off(), calls: cs}
	r.suite()
	// the guard: every method of the interface was called
	for _, n := range uncalled(cs.names()) {
		t.Errorf("coretest: Core.%s is never called by the shared suite", n)
	}
	return r.lines
}

// uncalled is every Core method not among called.
func uncalled(called []string) []string {
	seen := map[string]bool{}
	for _, n := range called {
		seen[n] = true
	}
	var out []string
	ct := reflect.TypeOf((*credgate.Core)(nil)).Elem()
	for i := 0; i < ct.NumMethod(); i++ {
		if n := ct.Method(i).Name; !seen[n] {
			out = append(out, n)
		}
	}
	return out
}

// Methods is the number of methods on Core (the guard's denominator).
func Methods() int { return reflect.TypeOf((*credgate.Core)(nil)).Elem().NumMethod() }

const (
	pool    = credgate.PoolPrincipal
	person  = "gh:1"
	machine = "m1"
	ep      = "ep1"
	worker  = "fleet/w1"
)

func (r *run) suite() {
	c, f := r.c, r.f
	ctx := context.Background()
	now := f.Now

	// the hub's documents: legacy mode (every source allowed), the machine,
	// the person
	f.Push(credgate.PolicyModeKey, credgate.PolicyMode{})
	f.Push("m:"+machine, credgate.MachinePolicy{Machine: machine, Endpoints: []string{ep}})
	f.Push(credgate.PolicyPersonNS+person, credgate.PrincipalPolicy{Principal: person, Budgets: []string{"p:" + person}})

	// ---- state
	r.rec("state", c.On(), c.Locked(), c.CanRefresh(), c.PassOn())
	r.note("pub", c.PassPub())
	r.rec("pub", c.PassPub(), c.PassPubPrev())

	// ---- custody
	put := func(step, owner, provider, account string, s credgate.Secret) {
		err := c.Put(owner, provider, account, s)
		r.rec(step, e(err))
		r.must(step, err == nil, "put: %v", err)
	}
	put("put.pool-codex", pool, credgate.Codex, "acct1", credgate.Secret{RefreshToken: "rt-one", AccountID: "a1"})
	put("put.pool-codex-2", pool, credgate.Codex, "acct2", credgate.Secret{RefreshToken: "rt-two", AccountID: "a2"})
	put("put.pool-claude", pool, credgate.Claude, "c1", credgate.Secret{RefreshToken: "rt-c1"})
	put("put.own", person, credgate.Codex, "own1", credgate.Secret{RefreshToken: "rt-own", AccountID: "a9"})
	put("put.dead", pool, credgate.Codex, "dead", credgate.Secret{RefreshToken: "rt-dead", AccountID: "a3"})
	put("put.unavail", pool, credgate.Codex, "unavail", credgate.Secret{RefreshToken: "rt-unavail", AccountID: "a4"})
	put("put.bedrock", pool, credgate.Claude, "bed", credgate.Secret{AWSAccessKeyID: "AKIDEXAMPLE", AWSSecretAccessKey: "secret", AWSRegion: "us-east-1"})
	put("put.borrowed", pool, credgate.Codex, "borrowed", credgate.Secret{Remote: &credvault.RemoteSource{
		URL: "https://lender.invalid/withdrawn", Key: "fgk_x_y", SignKey: base64.StdEncoding.EncodeToString(make([]byte, 32)), CallerID: "borrower", Owner: "o", Account: "y"}})

	rows, err := c.ListSources(pool)
	r.rec("sources.pool", rows, e(err))
	own, err := c.ListSources(person)
	r.rec("sources.person", own, e(err))
	row, err := c.Source(pool, credgate.Codex, "acct1")
	r.rec("source.one", row, e(err))
	if row == nil {
		r.t.Fatalf("source acct1: %v", err)
	}
	_, err = c.Source(pool, credgate.Codex, "nobody")
	r.rec("source.missing", e(err))
	r.must("source.missing", errors.Is(err, credgate.ErrNoCredential), "%v", err)

	id := c.CredentialID(*row)
	r.rec("ids", id, c.AccountUUID(*row))
	r.must("ids", strings.HasPrefix(id, "cred:"), "credential id %q", id)
	plan, src := c.PlanMetadata(*row)
	reg, tier := c.PlanRegistration(*row)
	r.rec("plan", plan, src, c.PlanTier(*row), reg, tier, c.UpstreamPaused(*row))
	bk, err := c.BedrockKey(*row)
	r.rec("bedrock-key.not", bk, e(err))
	r.must("bedrock-key.not", errors.Is(err, credgate.ErrNotBedrock), "%v", err)
	if bed, err := c.Source(pool, credgate.Claude, "bed"); err == nil {
		bk, err := c.BedrockKey(*bed)
		r.rec("bedrock-key", bk, e(err))
	}
	bs, err := c.BedrockSources()
	r.rec("bedrock-sources", bs, e(err))

	r.rec("bind-uuid", e(c.BindAccountUUID(pool, credgate.Codex, "acct1", "uuid-1")))
	r.rec("set-plan", e(c.SetPlan(pool, credgate.Codex, "acct1", "pro", "default_codex_pro")))
	r.rec("set-class", e(c.SetSourceClass(pool, credgate.Codex, "acct1", corestore.SourceSubscription, now())))
	if row, err = c.Source(pool, credgate.Codex, "acct1"); err == nil {
		plan, src := c.PlanMetadata(*row)
		reg, tier := c.PlanRegistration(*row)
		r.rec("plan.after", c.AccountUUID(*row), plan, src, c.PlanTier(*row), reg, tier)
	}

	// ---- leases
	acc, err := c.Lease(ctx, pool, credgate.Codex, "acct1")
	r.rec("lease", acc, e(err))
	r.must("lease", err == nil && acc.AccessToken == "AT-rt-one", "%+v %v", acc, err)
	acc, err = c.LeaseProbe(ctx, pool, credgate.Codex, "acct2")
	r.rec("lease.probe", acc, e(err))
	acc, ident, err := c.LeaseIdentified(ctx, pool, credgate.Codex, "acct1")
	r.rec("lease.identified", acc, ident, e(err))
	_, err = c.Lease(ctx, pool, credgate.Codex, "nobody")
	r.rec("lease.missing", e(err))
	r.must("lease.missing", errors.Is(err, credgate.ErrNoCredential), "%v", err)

	// a new login needed: the provider refuses the refresh token for good
	_, err = c.Lease(ctx, pool, credgate.Codex, "dead")
	r.rec("fail.reauth.lease", e(err))
	r.must("fail.reauth.lease", errors.Is(err, credgate.ErrReauthRequired), "%v", err)
	dead, err := c.Source(pool, credgate.Codex, "dead")
	r.must("fail.reauth.row", err == nil && dead.ReauthRequired, "%+v %v", dead, err)
	_, err = c.Lease(ctx, pool, credgate.Codex, "dead")
	r.rec("fail.reauth.again", e(err))
	r.must("fail.reauth.again", errors.Is(err, credgate.ErrReauthRequired), "%v", err)
	ownRow, _ := c.Source(person, credgate.Codex, "own1")
	ownID := ""
	if ownRow != nil {
		ownID = c.CredentialID(*ownRow)
	}
	why := credgate.QuotaReauthPrefix + " refused twice"
	m1, err := c.MarkReauth(person, credgate.Codex, "own1", ownID, why, ep, now())
	m2, err2 := c.MarkReauth(person, credgate.Codex, "own1", ownID, why, ep, now())
	r.rec("fail.reauth.mark", m1, e(err), m2, e(err2))
	r.must("fail.reauth.mark", m1 && !m2, "marked %v then %v", m1, m2)
	_, err = c.Lease(ctx, person, credgate.Codex, "own1")
	r.rec("fail.reauth.marked-lease", e(err))
	r.must("fail.reauth.marked-lease", errors.Is(err, credgate.ErrReauthRequired), "%v", err)
	l1 := c.LiftReauth(person, credgate.Codex, "own1", ep, "a good read", now())
	l2 := c.LiftReauth(person, credgate.Codex, "own1", ep, "a good read", now())
	r.rec("fail.reauth.lift", l1, l2)
	r.must("fail.reauth.lift", l1 && !l2, "lifted %v then %v", l1, l2)

	// refresh unavailable: the provider cannot be asked
	_, err = c.Lease(ctx, pool, credgate.Codex, "unavail")
	r.rec("fail.refresh-unavailable.lease", e(err))
	r.must("fail.refresh-unavailable.lease", errors.Is(err, credgate.ErrRefreshUnavailable) || errors.Is(err, credgate.ErrRefreshFailed), "%v", err)
	a, s, err := c.Refresh(ctx, credgate.Codex, credgate.Secret{RefreshToken: "rt-unavail"})
	r.rec("fail.refresh-unavailable.refresh", a, s, e(err))
	r.must("fail.refresh-unavailable.refresh", errors.Is(err, credgate.ErrRefreshUnavailable), "%v", err)
	a, s, err = c.Refresh(ctx, credgate.Codex, credgate.Secret{RefreshToken: "rt-dead-2"})
	r.rec("fail.reauth.refresh", a, s, e(err))
	var prf *credgate.ProviderRefusal
	r.must("fail.reauth.refresh", errors.As(err, &prf) && prf.Status == 400, "%v", err)
	a, s, err = c.Refresh(ctx, credgate.Codex, credgate.Secret{RefreshToken: "rt-fresh"})
	r.rec("refresh", a, s, e(err))

	// withdrawn: the lending core no longer lends the account
	_, err = c.Lease(ctx, pool, credgate.Codex, "borrowed")
	r.rec("fail.withdrawn.lease", e(err))
	r.must("fail.withdrawn.lease", errors.Is(err, credgate.ErrUpstreamWithdrawn), "%v", err)

	dropped, err := c.RejectUpstream(pool, credgate.Codex, "acct2", "fp-none", "401", "proxy")
	r.rec("reject-upstream", dropped, e(err))

	// ---- notes
	blob, err := c.SealNote(map[string]any{"a": 1}, person, "coretest")
	r.rec("note.seal", len(blob) > 0, e(err))
	var back map[string]any
	err = c.OpenNote(blob, &back, person, "coretest")
	r.rec("note.open", back, e(err))
	r.must("note.open", err == nil && back["a"] == float64(1), "%v %v", back, err)
	err = c.OpenNote(blob, &back, "gh:2", "coretest")
	r.rec("note.open-other", err != nil)
	r.must("note.open-other", err != nil, "another person's note opened")

	// ---- selection
	rows, _ = c.ListSources(pool)
	codex := []credgate.Credential{}
	for _, x := range rows {
		if x.Provider == credgate.Codex && x.Account != "dead" && x.Account != "unavail" && x.Account != "borrowed" {
			codex = append(codex, x)
		}
	}
	u, w := c.Verdict(*row, credgate.SourcePolicy{})
	r.rec("verdict", u, w)
	r.rec("filter", c.FilterByPolicy(codex, credgate.SourcePolicy{}))
	r.rec("dedup", c.Dedup(codex))
	got, err := c.Sources(person, ep, credgate.Codex)
	r.rec("select.sources", got, e(err))
	r.rec("select.no-source-why", c.NoSourceWhy(person, ep, credgate.DeepSeek))
	b, err := c.Bind(worker, person, ep, credgate.Codex, now())
	r.rec("select.bind", b, e(err))
	r.rec("select.svc-yield", c.SvcYield("svc:search", codex, now()))
	r.rec("select.at-limit", c.AtLimit(*row, now()), c.Peak(*row, now()))
	r.rec("select.by-headroom", c.ByHeadroom(codex, now()))
	cat, err := c.CapacityCatalog()
	r.rec("capacity.catalog", cat, e(err))
	r.rec("select.codex-quota", c.CodexQuotaFor(*row, now()), c.CodexQuota(*row, now(), cat.Catalog))
	r.rec("select.codex-inputs", c.CodexInputs(codex, b, now(), cat.Catalog))
	pick, pickWhy := c.CodexSelect(codex, b, now(), false)
	r.rec("select.codex-select", pick, pickWhy)
	ab, aff, err := c.AffinityBind(worker, person, ep, credproxy.CodexRoute{Independent: true}, now())
	r.rec("select.affinity-bind", ab, aff, e(err))
	ch, err := c.AffinityChoice(person, ep, aff, now(), true)
	r.rec("select.affinity-choice", ch, e(err))

	// paused: the person paused their own subscription — it leaves the pick
	before, _ := c.Sources(person, ep, credgate.Codex)
	f.Push(credgate.OwnPausedKey(person, credgate.Codex, "own1"), "on")
	after, err := c.Sources(person, ep, credgate.Codex)
	r.rec("fail.paused.sources", after, e(err))
	r.must("fail.paused.sources", hasAccount(before, "own1") && !hasAccount(after, "own1"), "own1 before %v, after %v", hasAccount(before, "own1"), hasAccount(after, "own1"))

	// ---- passes
	cl := credgate.Claims{Sub: person, WorkerID: worker, Machine: machine, Endpoint: ep}
	pc, tok, err := c.MintPass(cl, credgate.MintRequest{Providers: []string{credgate.Codex, credgate.Claude}, TTL: time.Hour}, now())
	r.note("pass", pc.ID)
	r.note("tok", tok)
	r.rec("pass.mint", pc, tok, e(err))
	r.must("pass.mint", err == nil && tok != "", "%v", err)
	pp, pwhy := c.ParsePass(tok, now())
	r.rec("pass.parse", pp, pwhy)
	v, vc := c.VerifyPass(tok, "", credgate.Codex, true, now())
	r.rec("pass.verify", v, vc)
	r.must("pass.verify", v.Valid, "%+v", v)
	r.rec("pass.endpoint", c.PassEndpoint(pc.ID, now()))
	stok, err := c.SignPass(pc)
	r.rec("pass.sign", stok, e(err))
	r.must("pass.sign", err == nil && stok == tok, "a signed record is not the pass minted (%v)", err)
	rn, err := c.RenewPass(cl, tok, now())
	r.note("renew", rn.Token)
	r.rec("pass.renew", rn, e(err))
	ins, insOK := c.InspectPass(cl, credgate.InspectRequest{Original: tok, WorkerID: worker, Provider: credgate.Codex}, ep, now())
	r.rec("pass.inspect", ins, insOK)
	ps, err := c.Passes(true, now(), 10)
	r.rec("pass.list", ps, e(err))
	n, err := c.PassesSignedBefore(now().Add(time.Second), now())
	r.rec("pass.signed-before", n, e(err))
	pv, preason, pn := c.Preflight(cl, credgate.Codex)
	r.rec("pass.preflight", pv, preason, pn)

	// ---- the proxy's calls
	res, err := c.Resolve(ctx, credproxy.ResolveRequest{Cred: tok, Provider: credgate.Codex}, now())
	r.rec("proxy.resolve", res, e(err))
	r.must("proxy.resolve", err == nil && res.Valid, "%+v %v", res, err)
	principal, binds, err := c.GetBind(worker, ep, now())
	r.rec("bind.get", principal, binds, e(err))
	sb, err := c.SetBind(worker, ep, credgate.Codex, "acct1", pool, "admin", now())
	r.rec("bind.set", sb, e(err))
	sbs, err := c.SessionBinds(worker)
	r.rec("bind.list", sbs, e(err))
	r.must("bind.list", err == nil && len(sbs) > 0, "%+v %v", sbs, err)
	// the binding's compare and swap: two 429s on one binding move it once
	cl2 := credgate.Claims{Sub: person, WorkerID: "fleet/w2", Machine: machine, Endpoint: ep}
	pc2, tok2, err := c.MintPass(cl2, credgate.MintRequest{Providers: []string{credgate.Codex}, TTL: time.Hour}, now())
	r.note("pass", pc2.ID)
	r.note("tok", tok2)
	res2, err2 := c.Resolve(ctx, credproxy.ResolveRequest{Cred: tok2, Provider: credgate.Codex}, now())
	r.rec("fail.cas.resolve", e(err), res2, e(err2))
	rb := credgate.RebindRequest{Cred: tok2, Provider: credgate.Codex, Account: res2.Account, Owner: res2.Owner, CredentialID: res2.CredentialID}
	rb1, err1 := c.Rebind(ctx, rb, now())
	rb2, err2 := c.Rebind(ctx, rb, now())
	r.rec("fail.cas.rebind", rb1, e(err1), rb2, e(err2))
	r.must("fail.cas.rebind", err1 == nil && err2 == nil && rb1.Account != "" && rb1.Account != res2.Account && rb2.Account == rb1.Account,
		"resolved %s; first %s (%v), second %s (%v)", res2.Account, rb1.Account, err1, rb2.Account, err2)

	// replayed: a browser login's one-time state spends once
	s1, err1 := c.SpendLoginState("nonce-1", now().Add(10*time.Minute), now())
	s2, err2 := c.SpendLoginState("nonce-1", now().Add(10*time.Minute), now())
	r.rec("fail.replay.login-state", s1, e(err1), s2, e(err2))
	r.must("fail.replay.login-state", s1 && !s2 && err1 == nil && err2 == nil, "%v %v %v %v", s1, err1, s2, err2)

	// ---- the ledger, budgets
	r.rec("usage.record", e(c.RecordUsage(credgate.PoolUsage{Principal: person, Provider: credgate.Codex, Account: "acct1",
		Model: "gpt-5", In: 600, Out: 600, Requests: 1, At: now()})))
	r.rec("usage.aggregate", e(c.RecordAggregate(person, credgate.Codex, 10, 1, now())))
	pu, err := c.PersonUsage(person, now().Add(-time.Hour))
	r.rec("usage.person", pu, e(err))
	pr, err := c.PricedUsage(person, now().Add(-time.Hour))
	r.rec("usage.priced", pr, e(err))
	su, err := c.SvcUsage("svc:search", "", now().Add(-time.Hour), now().Add(time.Hour))
	r.rec("usage.svc", su, e(err))
	uf, err := c.UsageFor(person, now().Add(-time.Hour), time.Time{})
	r.rec("usage.for", uf, e(err))
	r.must("usage.for", err == nil && len(uf) > 0, "%+v %v", uf, err)
	ubs, err := c.UsageBySource(now().Add(-time.Hour))
	r.rec("usage.by-source", ubs, e(err))
	ubw, err := c.UsageByWorker(now().Add(-time.Hour))
	r.rec("usage.by-worker", ubw, e(err))
	last, err := c.UsageLastAt(person, now().Add(-time.Hour))
	r.rec("usage.last-at", last, e(err))
	since := now().Add(-time.Hour)
	rule := credgate.BudgetRule{Window: "fixed", Name: "trial", Since: &since, LimitTokens: 100, Code: "over_trial",
		Meter: credgate.Meter{Ledger: credgate.LedgerPerson, ID: person}, Words: "over"}
	ev, err := c.EvalBudgets([]credgate.BudgetDoc{{Subject: "p:" + person, Rules: []credgate.BudgetRule{rule}}}, now())
	r.rec("fail.budget.eval", ev, e(err))
	r.must("fail.budget.eval", err == nil && len(ev) == 1 && ev[0].Over, "%+v %v", ev, err)
	// over budget: the pass's resolve is refused by the pushed document
	f.PushBudget("p:"+person, credgate.BudgetDoc{Rules: []credgate.BudgetRule{rule}})
	res, err = c.Resolve(ctx, credproxy.ResolveRequest{Cred: tok, Provider: credgate.Codex}, now())
	r.rec("fail.budget.resolve", res, e(err))
	r.must("fail.budget.resolve", err == nil && !res.Valid, "an over-budget pass resolved: %+v %v", res, err)

	// ---- readings
	r.rec("readings.limits", e(c.FileLimits(&model.LimitsSnapshot{AccountUUID: "uuid-c1", EndpointID: ep, ObservedAt: now()}, credgate.ReadingByHub)))
	r.rec("readings.quota", e(c.FileQuota(model.QuotaSnapshot{Source: "codex", AccountUUID: id, EndpointID: ep, ProfileID: "hub",
		ObservedAt: now(), Observation: "app_server", Windows: []model.QuotaWindow{}})))
	qr, err := c.QuotaRead(id)
	r.rec("readings.read.none", qr, e(err))
	r.rec("readings.note", e(c.NoteQuotaRead(id, now(), "")))
	qr, err = c.QuotaRead(id)
	r.rec("readings.read", qr, e(err))
	ac, aid, aok := c.AcceptNodeReading(ep, "", credgate.Codex, "acct1", now().Add(time.Minute), now().Add(-time.Hour))
	r.rec("readings.accept", ac, aid, aok)

	// ---- capacity
	cur, hist, err := c.Capacity()
	r.rec("capacity", cur, hist, e(err))
	rev, err := c.SetCapacity(corestore.PlanCapacityCatalog{Mode: "shadow", Profiles: []corestore.PlanCapacityProfile{}}, cur.Revision, "admin", now())
	r.rec("capacity.set", rev, e(err))
	pre, err := c.CodexPreview(worker, false, now())
	r.rec("capacity.preview", pre, e(err))

	// ---- audit
	r.rec("audit.write", e(c.Audit(credgate.CredAudit{At: now(), Action: "coretest", PrincipalID: person, Detail: "a line"})))
	al, err := c.AuditLog(person, 50)
	r.rec("audit.log", al, e(err))

	// ---- relay passes
	rtok, word, rexp, err := c.MintRelayPass2(machine, "login1", person, now())
	r.note("relay", rtok)
	r.note("jti", strings.TrimPrefix(word, "frl2@"))
	r.rec("relay.mint", rtok, word, rexp, e(err))
	rc, rwhy := c.VerifyRelayPass2(rtok, now())
	r.rec("relay.verify", rc, rwhy)

	// ---- Bedrock
	spend, err := c.BedrockSpendUSD(now())
	r.rec("bedrock.spend", spend, e(err))
	fb, err := c.BedrockFallback(credgate.BedrockCaller{On: true, CapUSD: 5, Pass: tok}, &pc, "claude-opus", now())
	r.rec("bedrock.fallback", fb, e(err))

	// ---- a machine's lease
	ml, err := c.LeaseForMachine(ctx, cl, nil)
	r.rec("lease.machine", ml, e(err))

	// ---- revoked
	live, err := c.LiveEndpointPasses(ep, now().Add(time.Second), now())
	r.rec("fail.revoked.live-before", live, e(err))
	r.must("fail.revoked.live-before", err == nil && live > 0, "%d %v", live, err)
	rv, rok, err := c.RevokePass(pc.ID, "", "coretest", "a drill", now())
	r.rec("fail.revoked.pass", rv, rok, e(err))
	v, _ = c.VerifyPass(tok, "", credgate.Codex, true, now())
	r.rec("fail.revoked.verify", v)
	r.must("fail.revoked.verify", !v.Valid && v.Revoked, "%+v", v)
	c.ForgetPass(pc.ID)
	ne, err := c.RevokeEndpointPasses(ep, "coretest", "the endpoint retired", now())
	r.rec("fail.revoked.endpoint", ne, e(err))
	live, err = c.LiveEndpointPasses(ep, now().Add(time.Second), now())
	r.rec("fail.revoked.live-after", live, e(err))
	r.must("fail.revoked.live-after", err == nil && live == 0 && ne > 0, "revoked %d, %d live after (%v)", ne, live, err)
	r.rec("fail.revoked.revoke", e(c.Revoke(machine, person, "a drill", now())))
	rr, err := c.Revoked(machine, person)
	r.rec("fail.revoked.one", rr, e(err))
	rl, err := c.Revocations()
	r.rec("fail.revoked.list", rl, e(err))
	_, _, err = c.MintPass(cl, credgate.MintRequest{Providers: []string{credgate.Codex}, TTL: time.Hour}, now())
	r.rec("fail.revoked.mint", e(err))
	var rf *credgate.Refusal
	r.must("fail.revoked.mint", errors.As(err, &rf) && rf.Status == 403, "%v", err)
	u1, err1 := c.Unrevoke(machine, person)
	u2, err2 := c.Unrevoke(machine, person)
	r.rec("fail.revoked.unrevoke", u1, e(err1), u2, e(err2))

	// ---- a source deleted
	r.rec("source.delete", e(c.DeleteSource(pool, credgate.Codex, "acct2")))
	_, err = c.Source(pool, credgate.Codex, "acct2")
	r.must("source.delete", errors.Is(err, credgate.ErrNoCredential), "%v", err)

	// ---- a browser login's import
	imp, again, err := c.ImportBrowser(ctx, person, credgate.Claude, "browser1", "token", false, func() (credgate.Secret, credgate.Access, error) {
		return credgate.Secret{RefreshToken: "rt-browser"}, credgate.Access{AccessToken: "AT-browser"}, nil
	})
	r.rec("import-browser", imp, again, e(err))

	// ---- locked
	f.Lock("kms unreachable")
	ls := c.Locked()
	r.rec("fail.locked.state", ls)
	r.must("fail.locked.state", ls != nil, "a locked vault reads unlocked")
	_, err = c.Lease(ctx, pool, credgate.Codex, "acct1")
	r.rec("fail.locked.lease", e(err))
	r.must("fail.locked.lease", errors.Is(err, credgate.ErrLocked) && !errors.Is(err, credgate.ErrNoCredential), "%v", err)
	err = c.Put(pool, credgate.Codex, "acct3", credgate.Secret{RefreshToken: "rt-three", AccountID: "a5"})
	r.rec("fail.locked.put", e(err))
	r.must("fail.locked.put", errors.Is(err, credgate.ErrLocked), "%v", err)
	res, err = c.Resolve(ctx, credproxy.ResolveRequest{Cred: rn.Token, Provider: credgate.Codex}, now())
	r.rec("fail.locked.resolve", res, e(err))
	f.Unlock()
	r.rec("fail.locked.unlocked", c.Locked())

	// ---- off: no vault, no pass keys. In process the hub asks On() first
	// and never calls a vault method of an off core (it would read a nil
	// vault); over the wire every one is answered vault_off (known.go)
	o := r.off
	r.rec("fail.off.on", o.On())
	r.rec("fail.off.pass", o.PassOn(), o.PassPub())
	r.try("fail.off.can-refresh", func() []any { return []any{o.CanRefresh()} })
	r.try("fail.off.locked", func() []any { return []any{o.Locked()} })
	r.try("fail.off.lease", func() []any { _, err := o.Lease(ctx, pool, credgate.Codex, "acct1"); return []any{e(err)} })
	r.try("fail.off.put", func() []any {
		return []any{e(o.Put(pool, credgate.Codex, "acct1", credgate.Secret{RefreshToken: "rt-one", AccountID: "a1"}))}
	})
	_, otok, err := o.MintPass(cl, credgate.MintRequest{Providers: []string{credgate.Codex}, TTL: time.Hour}, now())
	r.rec("fail.off.mint", otok != "", e(err))
	ov, _ := o.VerifyPass(tok, "", credgate.Codex, true, now())
	r.rec("fail.off.verify", ov)
	r.must("fail.off.verify", !ov.Valid, "a core with no pass key verified a pass")

	// ---- the hub's own passes (§7 ⑤a): the task runner's turn and a service
	// run's, minted by the core — issued, verified, revoked, run out
	rcl := credgate.Claims{Sub: person, WorkerID: "runner/rt9", WorkerKey: "runner/rt9", Machine: credgate.TaskRunnerMachine}
	rpc, rtok, err := c.MintPass(rcl, credgate.MintRequest{Providers: []string{credgate.Claude}, TTL: 10 * time.Minute, Kind: credgate.PassKindH2}, now())
	r.note("pass", rpc.ID)
	r.note("tok", rtok)
	r.rec("hubpass.runner.mint", rpc, rtok, e(err))
	r.must("hubpass.runner.mint", err == nil && rtok != "" && rpc.Exp-rpc.Iat == 600, "%+v %v", rpc, err)
	hrv, _ := c.VerifyPass(rtok, person, credgate.Claude, true, now())
	r.rec("hubpass.runner.verify", hrv)
	r.must("hubpass.runner.verify", hrv.Valid, "%+v", hrv)
	rcv, _ := c.VerifyPass(rtok, "", credgate.Codex, true, now())
	r.must("hubpass.runner.verify", !rcv.Valid, "a claude turn's pass opens codex")
	r.rec("hubpass.runner.endpoint", c.PassEndpoint(rpc.ID, now()))
	rrow, rok, err := c.RevokePass(rpc.ID, "", "task-runner", "turn ended", now())
	r.rec("hubpass.runner.revoke", rrow, rok, e(err))
	r.must("hubpass.runner.revoke", err == nil && rok && rrow.Machine == credgate.TaskRunnerMachine, "%+v %v %v", rrow, rok, err)
	hrv, _ = c.VerifyPass(rtok, "", credgate.Claude, true, now())
	r.rec("hubpass.runner.revoked", hrv)
	r.must("hubpass.runner.revoked", !hrv.Valid && hrv.Revoked, "%+v", hrv)
	scl := credgate.Claims{Sub: "svc:search", WorkerID: "svc/R7/a1", WorkerKey: "svc/R7/a1", Machine: "svc-run",
		Svc: "svc:search", Tenant: "t1", Run: "R7"}
	spc, stok2, err := c.MintPass(scl, credgate.MintRequest{Providers: []string{credgate.Claude}, TTL: 10 * time.Minute, Kind: credgate.PassKindH2}, now())
	r.note("pass", spc.ID)
	r.note("tok", stok2)
	r.rec("hubpass.svc.mint", spc, stok2, e(err))
	r.must("hubpass.svc.mint", err == nil && spc.Svc == "search" && spc.Tenant == "t1" && spc.Run == "R7", "%+v %v", spc, err)
	sv, svc := c.VerifyPass(stok2, "", credgate.Claude, true, now())
	r.rec("hubpass.svc.verify", sv, svc)
	r.must("hubpass.svc.verify", sv.Valid && svc != nil && svc.Tenant == "t1", "%+v", sv)
	_, _, err = c.MintPass(credgate.Claims{Sub: person, WorkerID: "svc/R8/a1", Machine: "svc-run", Svc: "svc:search", Tenant: "t1"},
		credgate.MintRequest{Providers: []string{credgate.Claude}, TTL: 10 * time.Minute}, now())
	_, _, err2 = c.MintPass(credgate.Claims{Sub: person, WorkerID: "svc/R8/a1", Machine: "svc-run", Tenant: "t1"},
		credgate.MintRequest{Providers: []string{credgate.Claude}, TTL: 10 * time.Minute}, now())
	r.rec("hubpass.svc.mismatch", e(err), e(err2))
	r.must("hubpass.svc.mismatch", errors.As(err, &rf) && rf.Status == 400 && errors.As(err2, &rf) && rf.Status == 400, "%v %v", err, err2)
	f.Advance(11 * time.Minute)
	sv, _ = c.VerifyPass(stok2, "", credgate.Claude, true, now())
	r.rec("hubpass.svc.expired", sv)
	r.must("hubpass.svc.expired", !sv.Valid && sv.Reason == "expired", "%+v", sv)

	// ---- the sign-in and the token import (§2.16, P2b): both ways alike
	r.logins(ctx)

	// ---- known differences that need a call of their own (known.go)
	// a caller's now in the future: a remote core reads its own clock
	fp, fwhy := c.ParsePass(tok, now().Add(48*time.Hour))
	r.rec("now.parse-future", fp != nil, fwhy)
	// a pass claim with no record behind it: a remote core will not sign it
	forged := pc
	forged.ID = "no-such-pass"
	ftok, err := c.SignPass(forged)
	r.rec("sign.unrecorded", ftok != "", e(err))
}

// logins runs the sign-in, the token import and the checked put against the
// fixtures' fake provider (fixtures.go: exchange, probe).
func (r *run) logins(ctx context.Context) {
	c := r.c
	var rf *credgate.Refusal
	refusal := func(err error, status int, code string) bool {
		return errors.As(err, &rf) && rf.Status == status && rf.Code == code
	}
	start := func(step, kind, principal, provider, account string) (credgate.LoginStarted, string) {
		ls, err := c.LoginStart(kind, principal, provider, account, false)
		r.note("flow", ls.Flow)
		u, _ := url.Parse(ls.AuthorizeURL)
		q := u.Query()
		state := q.Get("state")
		// the run's random state and challenge out of the page's address
		shown := ls
		q.Del("state")
		q.Del("code_challenge")
		u.RawQuery = q.Encode()
		shown.AuthorizeURL = u.String()
		r.rec(step, shown, e(err))
		r.must(step, err == nil && ls.Flow != "" && state != "", "%+v %v", ls, err)
		return ls, state
	}
	ls, state := start("login.start", credgate.LoginOwn, person, credgate.Claude, "own-web")
	r.must("login.start", ls.Paste == "code", "paste %q", ls.Paste)
	_, err := c.LoginStart(credgate.LoginPool, "admin", credgate.Claude, "web", false)
	r.rec("login.start-pool-claude", e(err))
	r.must("login.start-pool-claude", refusal(err, 400, credgate.CodeLoginClaudeWeb), "%v", err)

	got, dup, err := c.LoginFinish(ctx, credgate.LoginOwn, "gh:2", ls.Flow, "code-good#"+state)
	r.rec("login.finish-other", got, dup, e(err))
	r.must("login.finish-other", refusal(err, 410, credgate.CodeLoginExpired), "%v", err)
	got, dup, err = c.LoginFinish(ctx, credgate.LoginPool, person, ls.Flow, "code-good#"+state)
	r.rec("login.finish-kind", got, dup, e(err))
	r.must("login.finish-kind", refusal(err, 410, credgate.CodeLoginExpired), "%v", err)
	got, dup, err = c.LoginFinish(ctx, credgate.LoginOwn, person, ls.Flow, "code-good#another-state")
	r.rec("login.finish-paste", got, dup, e(err))
	r.must("login.finish-paste", refusal(err, 422, credgate.CodeLoginPaste), "%v", err)
	got, dup, err = c.LoginFinish(ctx, credgate.LoginOwn, person, ls.Flow, "code-good#"+state)
	r.rec("login.finish", got, dup, e(err))
	r.must("login.finish", err == nil && got != nil && got.Account == "own-web" && got.PrincipalID == person, "%+v %v", got, err)
	got, dup, err = c.LoginFinish(ctx, credgate.LoginOwn, person, ls.Flow, "code-good#"+state)
	r.rec("login.finish-again", got, dup, e(err))
	r.must("login.finish-again", refusal(err, 410, credgate.CodeLoginUsed), "%v", err)
	ls, state = start("login.start-refused", credgate.LoginOwn, person, credgate.Codex, "own-refused")
	got, dup, err = c.LoginFinish(ctx, credgate.LoginOwn, person, ls.Flow, "http://localhost:1455/auth/callback?code=code-bad&state="+state)
	r.rec("login.finish-refused", got, dup, e(err))
	r.must("login.finish-refused", refusal(err, 422, credgate.CodeLoginRefused) && rf.Message == "invalid_grant", "%v", err)
	ls, state = start("login.start-down", credgate.LoginOwn, person, credgate.Codex, "own-down")
	got, dup, err = c.LoginFinish(ctx, credgate.LoginOwn, person, ls.Flow, "code-down#"+state)
	r.rec("login.finish-down", got, dup, e(err))
	r.must("login.finish-down", refusal(err, 502, credgate.CodeLoginUpstream), "%v", err)
	ls, state = start("login.start-pool", credgate.LoginPool, "admin", credgate.Codex, "pool-web")
	got, dup, err = c.LoginFinish(ctx, credgate.LoginPool, "admin", ls.Flow, "code-good#"+state)
	r.rec("login.finish-pool", got, dup, e(err))
	r.must("login.finish-pool", err == nil && got != nil && got.PrincipalID == pool && got.Account == "pool-web", "%+v %v", got, err)

	got, dup, err = c.ImportToken(ctx, pool, credgate.Claude, "st1", "sk-ant-oat01-good", false)
	r.rec("token.import", got, dup, e(err))
	r.must("token.import", err == nil && got != nil && !dup, "%+v %v", got, err)
	// the paste states no end: the core records a year from the paste, so
	// the row is one a node can be leased (a node files none without an end)
	year := r.f.Now().Add(365 * 24 * time.Hour).Truncate(time.Second)
	r.must("token.import", got != nil && got.SecretExpiresAt != nil && got.SecretExpiresAt.Equal(year),
		"a pasted setup-token is kept with no end a year out (%s)", year)
	got, dup, err = c.ImportToken(ctx, pool, credgate.Claude, "st1", "sk-ant-oat01-good", false)
	r.rec("token.import-same", got, dup, e(err))
	r.must("token.import-same", err == nil && dup, "%+v %v %v", got, dup, err)
	_, _, err = c.ImportToken(ctx, pool, credgate.Claude, "st1", "sk-ant-oat01-good-2", false)
	r.rec("token.import-exists", e(err))
	r.must("token.import-exists", errors.Is(err, credgate.ErrImportExists), "%v", err)
	_, _, err = c.ImportToken(ctx, pool, credgate.Claude, "st2", "sk-ant-oat01-bad", false)
	r.rec("token.import-bad", e(err))
	r.must("token.import-bad", refusal(err, 422, credgate.CodeTokenInvalid), "%v", err)
	_, _, err = c.ImportToken(ctx, pool, credgate.Claude, "st3", "sk-ant-oat01-down", false)
	r.rec("token.import-down", e(err))
	r.must("token.import-down", refusal(err, 502, credgate.CodeTokenUnchecked), "%v", err)
	_, _, err = c.ImportToken(ctx, pool, credgate.Codex, "st4", "rt-dead-import", false)
	r.rec("token.import-codex-bad", e(err))
	r.must("token.import-codex-bad", refusal(err, 422, credgate.CodeTokenInvalid), "%v", err)
	_, err = c.Source(pool, credgate.Claude, "st2")
	r.rec("token.import-bad-kept", e(err))
	r.must("token.import-bad-kept", errors.Is(err, credgate.ErrNoCredential), "a refused token was kept: %v", err)

	err = c.PutChecked(ctx, pool, credgate.Claude, "pc1", credgate.Secret{SetupToken: "sk-ant-oat01-bad"})
	r.rec("put-checked.bad", e(err))
	r.must("put-checked.bad", refusal(err, 400, credgate.CodeTokenInvalid), "%v", err)
	err = c.PutChecked(ctx, pool, credgate.Codex, "pc2", credgate.Secret{RefreshToken: "rt-dead-put", AccountID: "a5"})
	r.rec("put-checked.dead", e(err))
	r.must("put-checked.dead", refusal(err, 400, credgate.CodeTokenInvalid), "%v", err)
	err = c.PutChecked(ctx, pool, credgate.Codex, "pc3", credgate.Secret{RefreshToken: "rt-unavail-put", AccountID: "a6"})
	r.rec("put-checked.unavail", e(err))
	r.must("put-checked.unavail", refusal(err, 502, credgate.CodeTokenUnchecked), "%v", err)
	err = c.PutChecked(ctx, pool, credgate.Claude, "pc4", credgate.Secret{SetupToken: "sk-ant-oat01-good-put"})
	r.rec("put-checked.good", e(err))
	r.must("put-checked.good", err == nil, "%v", err)
	err = c.PutChecked(ctx, pool, credgate.Codex, "pc5", credgate.Secret{RefreshToken: "rt-good-put", AccountID: "a7"})
	r.rec("put-checked.refresh", e(err))
	r.must("put-checked.refresh", err == nil, "%v", err)
	err = c.PutChecked(ctx, pool, credgate.Codex, "pc7", credgate.Secret{RefreshToken: "rt-rotate-put", AccountID: "a8"})
	r.must("put-checked.rotate", err == nil, "%v", err)
	err = c.PutChecked(ctx, pool, credgate.Codex, "pc7", credgate.Secret{RefreshToken: "rt-rotate-put", AccountID: "a8"})
	r.rec("put-checked.spent", e(err))
	r.must("put-checked.spent", refusal(err, 409, credgate.CodeTokenSpent), "a rotated token pasted again: %v", err)
	err = c.PutChecked(ctx, pool, credgate.Claude, "pc6", credgate.Secret{SetupToken: "not-a-setup-token"})
	r.rec("put-checked.malformed", err != nil)
	r.must("put-checked.malformed", err != nil, "a malformed secret was kept")
	rows, err := c.ListSources(pool)
	r.rec("put-checked.kept", hasAccount(rows, "pc1"), hasAccount(rows, "pc2"), hasAccount(rows, "pc3"), hasAccount(rows, "pc4"), hasAccount(rows, "pc5"), e(err))
	r.must("put-checked.kept", !hasAccount(rows, "pc1") && !hasAccount(rows, "pc2") && !hasAccount(rows, "pc3") && hasAccount(rows, "pc4") && hasAccount(rows, "pc5"), "%v", err)

	// a core with no vault refuses each the same way
	_, err = r.off.LoginStart(credgate.LoginOwn, person, credgate.Claude, "x", false)
	_, _, err2 := r.off.LoginFinish(ctx, credgate.LoginOwn, person, "x", "y")
	_, _, err3 := r.off.ImportToken(ctx, pool, credgate.Claude, "x", "sk-ant-oat01-good", false)
	err4 := r.off.PutChecked(ctx, pool, credgate.Claude, "x", credgate.Secret{SetupToken: "sk-ant-oat01-good"})
	r.rec("fail.off.logins", e(err), e(err2), e(err3), e(err4))
	for _, x := range []error{err, err2, err3, err4} {
		r.must("fail.off.logins", refusal(x, 503, credgate.VaultOffCode), "%v", x)
	}
}

func hasAccount(rows []credgate.Credential, account string) bool {
	for _, x := range rows {
		if x.Account == account {
			return true
		}
	}
	return false
}
