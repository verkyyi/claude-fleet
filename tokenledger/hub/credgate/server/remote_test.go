package server

import (
	"context"
	"crypto/ed25519"
	"encoding/base64"
	"encoding/json"
	"errors"
	"log"
	"net/http"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate/corestore"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credvault"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/credproxy"
)

func (r *rig) remote(t *testing.T, w who) *credgate.Remote {
	t.Helper()
	rem, err := credgate.NewRemote(credgate.RemoteConfig{URL: r.ts.URL, Key: w.key, CallerID: w.id, SignKey: w.priv,
		Audience: coreID, Now: r.clk.now, Logf: r.log.logf})
	if err != nil {
		t.Fatal(err)
	}
	return rem
}

var hubSubjects = []string{"p:*", "svc:*", "m:*", "org:*"}

func push(t *testing.T, rem *credgate.Remote, key string, v any, version int64) {
	t.Helper()
	b, _ := json.Marshal(v)
	if _, err := rem.PushPolicy(context.Background(), key, b, version); err != nil {
		t.Fatal(key, err)
	}
}

// TestRemoteRoundTrip: the hub's client against the core's server — a
// custody write, a lease, a pass minted, verified and revoked, a pushed
// document's versions, the core's own verdicts passed through as the same
// error values, and a core that is down read as «unavailable».
func TestRemoteRoundTrip(t *testing.T) {
	r := newRig(t)
	hub := r.caller(t, "hub", credgate.AllScopes, hubSubjects, nil)
	rem := r.remote(t, hub)
	ctx := context.Background()

	if !rem.On() || rem.Locked() != nil || !rem.PassOn() || rem.PassPub() == "" {
		t.Fatal("the core's state")
	}
	if err := rem.Put("pool", credgate.Codex, "acct1", credgate.Secret{RefreshToken: "rt-one", AccountID: "a1"}); err != nil {
		t.Fatal(err)
	}
	rows, err := rem.ListSources("pool")
	if err != nil || len(rows) != 1 || rows[0].Account != "acct1" || len(rows[0].SecretSealed) != 0 {
		t.Fatalf("sources %+v %v", rows, err)
	}
	if id := rem.CredentialID(rows[0]); !strings.HasPrefix(id, "cred:") {
		t.Fatalf("credential id from a row without its sealed half: %q", id)
	}
	acc, err := rem.Lease(ctx, "pool", credgate.Codex, "acct1")
	if err != nil || acc.AccessToken != "AT-rt-one" {
		t.Fatalf("lease %+v %v", acc, err)
	}
	if _, err := rem.Lease(ctx, "pool", credgate.Codex, "nobody"); !errors.Is(err, credgate.ErrNoCredential) {
		t.Fatalf("no such source: %v", err)
	}

	// pushed documents: versions only grow; the same version + body is a retry
	b := []byte(`{"strict":false}`)
	if ok, err := rem.PushPolicy(ctx, credgate.PolicyModeKey, b, 1); !ok || err != nil {
		t.Fatal(ok, err)
	}
	if ok, err := rem.PushPolicy(ctx, credgate.PolicyModeKey, b, 1); ok || err != nil {
		t.Fatalf("a retry: %v %v", ok, err)
	}
	if _, err := rem.PushPolicy(ctx, credgate.PolicyModeKey, []byte(`{"strict":true}`), 1); !errors.Is(err, corestore.ErrStaleDoc) {
		t.Fatalf("same version, other body: %v", err)
	}
	if _, err := rem.DropPolicy(ctx, credgate.PolicyModeKey, 0); !errors.Is(err, corestore.ErrStaleDoc) {
		t.Fatalf("an older delete: %v", err)
	}

	// a pass: minted for a person, verified, revoked
	cl := credgate.Claims{Sub: "gh:1", WorkerID: "fleet/w1", Machine: "m1", Endpoint: "ep1"}
	pc, tok, err := rem.MintPass(cl, credgate.MintRequest{Providers: []string{credgate.Codex}, TTL: time.Hour}, r.clk.now())
	if err != nil || tok == "" || pc.Principal != "gh:1" {
		t.Fatalf("mint %+v %v", pc, err)
	}
	if v, c := rem.VerifyPass(tok, "", credgate.Codex, true, r.clk.now()); !v.Valid || c == nil || c.ID != pc.ID {
		t.Fatalf("verify %+v", v)
	}
	if _, ok, err := rem.RevokePass(pc.ID, "", "test", "a drill", r.clk.now()); !ok || err != nil {
		t.Fatal(ok, err)
	}
	if v, _ := rem.VerifyPass(tok, "", credgate.Codex, true, r.clk.now()); v.Valid || !v.Revoked {
		t.Fatalf("revoked pass %+v", v)
	}
	// revoke by endpoint is idempotent
	_, tok2, err := rem.MintPass(cl, credgate.MintRequest{Providers: []string{credgate.Codex}, TTL: time.Hour}, r.clk.now())
	if err != nil {
		t.Fatal(err)
	}
	for i, want := range []int{1, 0} {
		if n, err := rem.RevokeEndpoint(ctx, "ep1", "test", "retired"); n != want || err != nil {
			t.Fatalf("revoke-endpoint #%d: %d %v", i, n, err)
		}
	}
	if v, _ := rem.VerifyPass(tok2, "", credgate.Codex, true, r.clk.now()); !v.Revoked {
		t.Fatalf("an endpoint's pass after its revoke %+v", v)
	}

	// usage, the ledger after an id, rekey
	if err := rem.RecordUsage(credgate.PoolUsage{Principal: "gh:1", Provider: credgate.Codex, In: 10, Out: 5, At: r.clk.now()}); err != nil {
		t.Fatal(err)
	}
	led, err := rem.Ledger(ctx, 0, 10)
	if err != nil || len(led) != 1 || led[0].ID == 0 || led[0].Principal != "gh:1" {
		t.Fatalf("ledger %+v %v", led, err)
	}
	if more, err := rem.Ledger(ctx, led[0].ID, 10); err != nil || len(more) != 0 {
		t.Fatalf("ledger after its last id %+v %v", more, err)
	}
	for i := 0; i < 2; i++ {
		if _, err := rem.Rekey(ctx, "gh:1", "gh:9"); err != nil {
			t.Fatal(err)
		}
	}
	if led, _ := rem.Ledger(ctx, 0, 10); led[0].Principal != "gh:9" {
		t.Fatalf("rekeyed ledger %+v", led)
	}

	// locked stays locked, never «no credential»
	r.vault.SetLocked("kms unreachable", r.clk.now())
	if rem.Locked() == nil {
		t.Fatal("a locked core read as unlocked")
	}
	if _, err := rem.Lease(ctx, "pool", credgate.Codex, "acct1"); !errors.Is(err, credgate.ErrLocked) || errors.Is(err, credgate.ErrNoCredential) {
		t.Fatalf("a locked lease: %v", err)
	}

	// down: unavailable, 503, never revoked
	r.ts.Close()
	_, err = rem.Lease(ctx, "pool", credgate.Codex, "acct1")
	var rf *credgate.Refusal
	if !errors.Is(err, credgate.ErrUnavailable) || !errors.Is(err, credgate.ErrRefreshUnavailable) ||
		!errors.As(err, &rf) || rf.Status != 503 || rf.Code != "credgate_unavailable" || errors.Is(err, credgate.ErrNoCredential) {
		t.Fatalf("a core that is down: %v", err)
	}
	if v, _ := rem.VerifyPass(tok, "", credgate.Codex, true, r.clk.now()); v.Valid || v.Revoked || v.Reason != credgate.UnavailableReason {
		t.Fatalf("a pass check while down %+v", v)
	}
	if rem.Locked() == nil {
		t.Fatal("a core that is down lost its last lock state")
	}
}

// TestLogsCarryNoSecrets: what the server and the client log never holds a
// key, a claim, a pass or a token — refused calls, failed calls and good ones.
func TestLogsCarryNoSecrets(t *testing.T) {
	r := newRig(t)
	hub := r.caller(t, "hub", credgate.AllScopes, hubSubjects, nil)
	rem := r.remote(t, hub)
	ctx := context.Background()
	_ = rem.Put("pool", credgate.Codex, "acct1", credgate.Secret{RefreshToken: "rt-secret-one", AccountID: "a1"})
	acc, _ := rem.Lease(ctx, "pool", credgate.Codex, "acct1")
	push(t, rem, credgate.PolicyModeKey, map[string]bool{"strict": false}, 1)
	_, tok, _ := rem.MintPass(credgate.Claims{Sub: "gh:1", WorkerID: "f/w"}, credgate.MintRequest{Providers: []string{credgate.Codex}, TTL: time.Hour}, r.clk.now())
	rem.VerifyPass(tok, "", credgate.Codex, false, r.clk.now())
	rem.VerifyPass(tok+"x", "", credgate.Codex, false, r.clk.now())
	// refused at the gates
	bad := hub
	bad.key = hub.key[:len(hub.key)-2] + "zz"
	brem := r.remote(t, bad)
	brem.VerifyPass(tok, "", credgate.Codex, false, r.clk.now())
	_, _, otherPriv := hub, hub, func() ed25519.PrivateKey { _, p, _ := ed25519.GenerateKey(nil); return p }()
	forged := hub
	forged.priv = otherPriv
	r.remote(t, forged).VerifyPass(tok, "", credgate.Codex, false, r.clk.now())
	if _, err := r.st.RevokeCredgateCallerKey(hub.pfx, r.clk.now()); err != nil {
		t.Fatal(err)
	}
	r.srv.auth.Forget()
	_, _ = rem.Lease(ctx, "pool", credgate.Codex, "acct1")
	// the proxy's routes
	r.ts.Client().Post(r.ts.URL+ProxyResolvePath, "application/json", strings.NewReader(`{"cred":"`+tok+`","provider":"codex"}`))
	r.ts.Close()
	_, _ = rem.Lease(ctx, "pool", credgate.Codex, "acct1")

	out := r.log.String()
	if !strings.Contains(out, "credgate:") {
		t.Fatalf("nothing logged: %q", out)
	}
	secret := strings.SplitN(strings.TrimPrefix(hub.key, credgate.CallerKeyWord), "_", 2)[1]
	for name, s := range map[string]string{"caller key": hub.key, "its secret half": secret, "claims": credgate.ClaimsPrefix,
		"pass": tok, "refresh token": "rt-secret-one", "access token": acc.AccessToken, "Bearer": "Bearer "} {
		if s != "" && strings.Contains(out, s) {
			t.Fatalf("the log carries the %s:\n%s", name, out)
		}
	}
}

// TestSelfPass: a service with a pass:self key mints its own standing pass —
// its own subject only, its tenants on its record, its key's life the pass's.
func TestSelfPass(t *testing.T) {
	r := newRig(t)
	hub := r.caller(t, "hub", credgate.AllScopes, hubSubjects, nil)
	hrem := r.remote(t, hub)
	if err := hrem.Put("pool", credgate.Codex, "acct1", credgate.Secret{RefreshToken: "rt-1", AccountID: "a1"}); err != nil {
		t.Fatal(err)
	}
	push(t, hrem, credgate.PolicyModeKey, map[string]bool{"strict": false}, 1)
	svc := r.caller(t, "search", []string{credgate.ScopePassSelf}, nil, []string{"*"})
	c, _ := r.st.CredgateCaller("search")
	c.Tenants = []string{"space:ws:1"}
	if err := r.st.PutCredgateCaller(*c, r.clk.now()); err != nil {
		t.Fatal(err)
	}
	srem := r.remote(t, svc)
	mint := func(cl credgate.Claims) (credgate.PassClaims, string, error) {
		return srem.MintPass(cl, credgate.MintRequest{Providers: []string{credgate.Codex}}, r.clk.now())
	}
	if _, _, err := mint(credgate.Claims{Sub: "gh:1"}); !errors.Is(err, credgate.ErrUnavailable) {
		t.Fatalf("a service signing for a person: %v", err)
	}
	if _, _, err := mint(credgate.Claims{}); !errors.Is(err, credgate.ErrUnavailable) {
		t.Fatalf("a self pass with no subject: %v", err)
	}
	pc, tok, err := mint(credgate.Claims{Sub: "c:search", Tenant: "space:ws:1"})
	if err != nil || pc.Principal != "svc:search" || pc.Tenant != "space:ws:1" || pc.Svc != "search" {
		t.Fatalf("self pass %+v %v", pc, err)
	}
	var rf *credgate.Refusal
	if _, _, err := mint(credgate.Claims{Sub: "c:search", Tenant: "space:ws:2"}); !errors.As(err, &rf) || rf.Code != "tenant_not_allowed" {
		t.Fatalf("an unlisted tenant: %v", err)
	}
	// a service cannot lease a machine's credentials or any account
	if _, err := srem.Lease(context.Background(), "pool", credgate.Codex, "acct1"); !errors.Is(err, credgate.ErrUnavailable) {
		t.Fatalf("a pass:self key leasing: %v", err)
	}
	// the pass holds while the key does: revoke the key, the pass goes
	if v, _ := hrem.VerifyPass(tok, "", credgate.Codex, true, r.clk.now()); !v.Valid {
		t.Fatalf("self pass verify %+v", v)
	}
	if _, err := r.st.RevokeCredgateCallerKey(svc.pfx, r.clk.now()); err != nil {
		t.Fatal(err)
	}
	r.srv.passes.Drop("")
	if v, _ := hrem.VerifyPass(tok, "", credgate.Codex, true, r.clk.now()); v.Valid {
		t.Fatalf("a self pass outlived its key %+v", v)
	}
}

// TestRemoteSource (§6.1): a borrowing core leases an account another core
// lends it, as an ordinary caller with the lease scope; the lender answers
// only for the sources on that caller's record, and a withdrawal drops what
// the borrower cached.
func TestRemoteSource(t *testing.T) {
	lender := newRig(t)
	lhub := lender.caller(t, "hub", credgate.AllScopes, hubSubjects, nil)
	if err := lender.remote(t, lhub).Put("pool", credgate.Codex, "acct1", credgate.Secret{RefreshToken: "rt-lent", AccountID: "a1"}); err != nil {
		t.Fatal(err)
	}
	borrowerKey := lender.caller(t, "borrower", []string{credgate.ScopeLease}, nil, []string{credgate.LentSource("pool", credgate.Codex, "acct1")})

	borrower := newRig(t)
	borrower.vault.Remotes = &credgate.RemoteSources{}
	seed := base64.StdEncoding.EncodeToString(borrowerKey.priv.Seed())
	src := credvault.RemoteSource{URL: lender.ts.URL, Key: borrowerKey.key, SignKey: seed, CallerID: "borrower",
		Audience: coreID, Owner: "pool", Account: "acct1"}
	bhub := borrower.caller(t, "hub", credgate.AllScopes, hubSubjects, nil)
	brem := borrower.remote(t, bhub)
	if err := brem.Put("pool", credgate.Codex, "lent", credgate.Secret{Remote: &src}); err != nil {
		t.Fatal(err)
	}
	ctx := context.Background()
	acc, err := brem.Lease(ctx, "pool", credgate.Codex, "lent")
	if err != nil || acc.AccessToken != "AT-rt-lent" {
		t.Fatalf("a remote source's lease %+v %v", acc, err)
	}
	// not lent: refused by the lender
	other := src
	other.Account = "acct2"
	if _, err := (&credgate.RemoteSources{}).LeaseRemote(ctx, credgate.Codex, other); !errors.Is(err, credvault.ErrUpstreamWithdrawn) {
		t.Fatalf("an account the lender does not lend: %v", err)
	}
	// withdrawn: the lender drops it from the record; the borrower's next ask drops its copy
	c, _ := lender.st.CredgateCaller("borrower")
	c.Sources = nil
	if err := lender.st.PutCredgateCaller(*c, lender.clk.now()); err != nil {
		t.Fatal(err)
	}
	lender.srv.auth.Forget()
	borrower.clk.add(credvault.UpstreamRecheck + time.Minute)
	if _, err := brem.Lease(ctx, "pool", credgate.Codex, "lent"); err == nil {
		t.Fatal("a withdrawn source still leases")
	}
	// an embedded vault has no remote kind: the field is ignored as before
	// ③c — a secret with nothing else is refused as any empty one is
	plain := &credvault.Vault{Store: borrower.st, Sealer: borrower.vault.Sealer, Refresher: fakeRefresher{}}
	if err := plain.Put("pool", credgate.Codex, "x", credvault.Secret{Remote: &src}); err == nil {
		t.Fatal("an embedded vault took a remote source as one")
	}
}

// TestKeyRevoked (BREAK-IT credgate-key-revoked): the hub's caller key
// revoked, or its caller disabled, while the hub runs: within CallerKeyTTL
// the core refuses it, and the hub's client reads that as «the core cannot
// be asked» — never «no credential», never «revoked»; a pass minted before
// stays good once the hub has a key again; the key never reaches a log.
func TestKeyRevoked(t *testing.T) {
	r := newRig(t)
	hub := r.caller(t, "hub", credgate.AllScopes, hubSubjects, nil)
	rem := r.remote(t, hub)
	ctx := context.Background()
	if err := rem.Put("pool", credgate.Codex, "acct1", credgate.Secret{RefreshToken: "rt-one", AccountID: "a1"}); err != nil {
		t.Fatal(err)
	}
	cl := credgate.Claims{Sub: "gh:1", WorkerID: "fleet/w1", Machine: "m1", Endpoint: "ep1"}
	_, tok, err := rem.MintPass(cl, credgate.MintRequest{Providers: []string{credgate.Codex}, TTL: time.Hour}, r.clk.now())
	if err != nil {
		t.Fatal(err)
	}
	locked := rem.Locked()

	refused := func(why string) {
		t.Helper()
		_, err := rem.Lease(ctx, "pool", credgate.Codex, "acct1")
		if !errors.Is(err, credgate.ErrUnavailable) || !errors.Is(err, credgate.ErrRefreshUnavailable) || errors.Is(err, credgate.ErrNoCredential) {
			t.Fatalf("%s: lease %v; want unavailable", why, err)
		}
		if v, _ := rem.VerifyPass(tok, "", credgate.Codex, true, r.clk.now()); v.Valid || v.Revoked || v.Reason != credgate.UnavailableReason {
			t.Fatalf("%s: verify %+v; want unavailable, not revoked", why, v)
		}
		if rem.Locked() != locked {
			t.Fatalf("%s: Locked changed", why)
		}
	}

	// revoked: believed until CallerKeyTTL, refused after
	if ok, err := r.st.RevokeCredgateCallerKey(hub.pfx, r.clk.now()); !ok || err != nil {
		t.Fatal(ok, err)
	}
	r.clk.add(credgate.CallerKeyTTL + time.Second)
	refused("key revoked")
	if !strings.Contains(r.log.String(), credgate.KeyRevoked) {
		t.Fatal("the core's log does not say why")
	}

	// a new key: the same pass is good — nothing was revoked meanwhile
	key2, _, err := credgate.MintCallerKey(r.st, "hub", nil, r.clk.now())
	if err != nil {
		t.Fatal(err)
	}
	hub2 := hub
	hub2.key = key2
	rem2 := r.remote(t, hub2)
	if v, _ := rem2.VerifyPass(tok, "", credgate.Codex, true, r.clk.now()); !v.Valid {
		t.Fatalf("the pass after the key came back: %+v", v)
	}

	// the caller disabled: the same, for every key it has
	c, err := r.st.CredgateCaller("hub")
	if err != nil {
		t.Fatal(err)
	}
	c.Enabled = false
	if err := r.st.PutCredgateCaller(*c, r.clk.now()); err != nil {
		t.Fatal(err)
	}
	r.clk.add(credgate.CallerKeyTTL + time.Second)
	rem = rem2
	refused("caller disabled")
	if !strings.Contains(r.log.String(), credgate.KeyDisabled) {
		t.Fatal("the core's log does not say the caller is disabled")
	}
	for _, k := range []string{hub.key, key2, tok} {
		if strings.Contains(r.log.String(), k) {
			t.Fatal("a key or a pass reached the log")
		}
	}
}

// TestPassBounds (③c security review, item 3): a remote core holds a pass to
// its own clock and its own row — a mint asking a year on a clock a year ahead
// gets PassTTL from now; SignPass signs only the pass on record, never a later
// expiry or another provider; a pass judged on a caller's clock from before it
// ran out is still out; a relay pass minted on a clock ahead lives RelayPassTTL
// from the core's now.
func TestPassBounds(t *testing.T) {
	r := newRig(t)
	hub := r.caller(t, "hub", credgate.AllScopes, hubSubjects, nil)
	rem := r.remote(t, hub)
	now := r.clk.now()
	future := now.Add(365 * 24 * time.Hour)
	cl := credgate.Claims{Sub: "gh:1", WorkerID: "fleet/w1", Machine: "m1", Endpoint: "ep1"}
	pc, tok, err := rem.MintPass(cl, credgate.MintRequest{Providers: []string{credgate.Codex}, TTL: 365 * 24 * time.Hour}, future)
	if err != nil || tok == "" {
		t.Fatal(err)
	}
	if pc.Exp > now.Add(credgate.PassTTL).Unix() || pc.Iat > now.Add(time.Minute).Unix() {
		t.Fatalf("a pass minted on the caller's clock and life: iat %d exp %d, core now %d", pc.Iat, pc.Exp, now.Unix())
	}
	if got, err := rem.SignPass(pc); got == "" || err != nil {
		t.Fatal("the pass on record was not signed", err)
	}
	longer := pc
	longer.Exp += 3600
	more := pc
	more.Providers = append([]string{credgate.Claude}, pc.Providers...)
	other := pc
	other.Principal = "gh:2"
	unknown := pc
	unknown.ID = "sc_nope"
	for name, c := range map[string]credgate.PassClaims{"a later expiry": longer, "another provider": more,
		"another person": other, "no row": unknown} {
		if got, err := rem.SignPass(c); got != "" || err == nil {
			t.Errorf("SignPass signed %s (or said nothing: %v)", name, err)
		}
	}
	// judged on the core's clock: past its life, the caller's old now does not revive it
	r.clk.add(credgate.PassTTL + time.Minute)
	if v, _ := rem.VerifyPass(tok, "", credgate.Codex, false, now); v.Valid {
		t.Fatal("an expired pass verified on the caller's clock")
	}
	if !strings.Contains(r.log.String(), PassUnsignable) {
		t.Fatal("the refusals were not logged by code")
	}
	_, _, exp, err := rem.MintRelayPass2("m1", "login", "gh:1", future)
	if err != nil {
		t.Fatal(err)
	}
	if exp.After(r.clk.now().Add(credgate.RelayPassTTL + time.Second)) {
		t.Fatalf("a relay pass on the caller's clock: exp %v, core now %v", exp, r.clk.now())
	}
}

// TestUsageOrgUnreadable (③c security review, item 5): a person's pushed
// document that cannot be read fails the usage write — never a row recorded
// as belonging to no organisation.
func TestUsageOrgUnreadable(t *testing.T) {
	r := newRig(t)
	hub := r.caller(t, "hub", credgate.AllScopes, hubSubjects, nil)
	rem := r.remote(t, hub)
	if _, err := rem.PushPolicy(context.Background(), credgate.PolicyPersonNS+"gh:1", []byte("{"), r.clk.now().UnixMicro()); err != nil {
		t.Fatal(err)
	}
	err := rem.RecordUsage(credgate.PoolUsage{Principal: "gh:1", Provider: credgate.Claude, In: 1, Requests: 1, At: r.clk.now()})
	if err == nil {
		t.Fatal("usage was recorded with the person's document unreadable")
	}
	if rows, _ := r.st.PoolUsageAfter(0, 0); len(rows) != 0 {
		t.Fatalf("%d rows written", len(rows))
	}
}

type failingRefresher struct{}

func (failingRefresher) Refresh(context.Context, string, credvault.Secret) (credvault.Access, credvault.Secret, error) {
	return credvault.Access{}, credvault.Secret{}, errors.New("upstream answered 400")
}

// TestLogsCarryNoSecretsOnFailure (③c security review, item 6): the failure
// paths log no key, claim, pass or token either — an upstream renewal that
// fails, arguments the route cannot read (400), a proxy callback answering
// 500, a lending core that is gone.
func TestLogsCarryNoSecretsOnFailure(t *testing.T) {
	// the core's own log.Printf lines (bedrock, selection, budgets) too, not
	// only the per-request Logf
	var std syncBuf
	log.SetOutput(&std)
	t.Cleanup(func() { log.SetOutput(os.Stderr) })
	r := newRig(t)
	hub := r.caller(t, "hub", credgate.AllScopes, hubSubjects, nil)
	rem := r.remote(t, hub)
	ctx := context.Background()
	// an upstream renewal that fails
	r.vault.Refresher = failingRefresher{}
	_ = rem.Put("pool", credgate.Codex, "acct1", credgate.Secret{RefreshToken: "rt-secret-fail", AccountID: "a1"})
	if _, err := rem.Lease(ctx, "pool", credgate.Codex, "acct1"); err == nil {
		t.Fatal("a failing renewal leased")
	}
	// arguments the route cannot read
	if err := rem.Call(ctx, "Lease", nil, []any{1, 2}, []any{new(credgate.Access)}); err == nil {
		t.Fatal("unreadable arguments answered")
	}
	// a proxy callback that answers 500: the person's document unreadable
	_, tok, err := rem.MintPass(credgate.Claims{Sub: "gh:1", WorkerID: "f/w"}, credgate.MintRequest{Providers: []string{credgate.Codex, credgate.Claude}, TTL: time.Hour}, r.clk.now())
	if err != nil {
		t.Fatal(err)
	}
	if _, err := rem.PushPolicy(ctx, credgate.PolicyPersonNS+"gh:1", []byte("{"), r.clk.now().UnixMicro()); err != nil {
		t.Fatal(err)
	}
	// the session bound to an account (⑤b: a report names one)
	if _, err := r.st.SetSessionBind(credgate.SessionBind{WorkerID: "f/w", Provider: credgate.Codex, Owner: "pool", Account: "acct1", SetBy: "test"}, r.clk.now()); err != nil {
		t.Fatal(err)
	}
	st, usageAns := r.proxyPost(t, hub, ProxyUsagePath, map[string]any{"cred": tok, "provider": "codex", "owner": "pool", "account": "acct1", "in": 1, "out": 1}, true)
	if st != http.StatusInternalServerError {
		t.Fatalf("the usage callback: %d %v", st, usageAns)
	}
	body, _ := json.Marshal(usageAns)
	// the core's own log.Printf failures: a selection that finds no account,
	// a Bedrock fallback with no key to hand out
	_, _ = rem.Resolve(ctx, credproxy.ResolveRequest{Cred: tok, Provider: credgate.Codex}, r.clk.now())
	if _, err := rem.PushPolicy(ctx, "fleet.fallback.bedrock", []byte("on"), r.clk.now().UnixMicro()); err != nil {
		t.Fatal(err)
	}
	// the person's document readable again, so the fallback reaches its key
	if _, err := rem.PushPolicy(ctx, credgate.PolicyPersonNS+"gh:1", []byte(`{"principal":"gh:1"}`), r.clk.now().UnixMicro()+1); err != nil {
		t.Fatal(err)
	}
	// always run (round 3, ④): a pass that does not parse is a red test,
	// never a skipped step
	pc, why := rem.ParsePass(tok, r.clk.now())
	if pc == nil || why != "" {
		t.Fatalf("the pass does not parse: %q", why)
	}
	fb, err := rem.BedrockFallback(credgate.BedrockCaller{Pass: tok}, pc, "claude-opus-5-5", r.clk.now())
	if err != nil {
		t.Fatalf("the fallback step: %v", err)
	}
	if fb.OK || fb.Reason != "no_key" {
		t.Fatalf("a fallback with no key: %+v", fb)
	}
	// a lending core that is gone
	lender := newRig(t)
	borrowerKey := lender.caller(t, "borrower", []string{credgate.ScopeLease}, nil, []string{credgate.LentSource("pool", credgate.Codex, "acct9")})
	r.vault.Remotes = &credgate.RemoteSources{}
	src := credvault.RemoteSource{URL: lender.ts.URL, Key: borrowerKey.key, SignKey: base64.StdEncoding.EncodeToString(borrowerKey.priv.Seed()),
		CallerID: "borrower", Audience: coreID, Owner: "pool", Account: "acct9"}
	if err := rem.Put("pool", credgate.Codex, "lent", credgate.Secret{Remote: &src}); err != nil {
		t.Fatal(err)
	}
	lender.ts.Close()
	if _, err := rem.Lease(ctx, "pool", credgate.Codex, "lent"); err == nil {
		t.Fatal("a gone lender leased")
	}

	out := r.log.String() + lender.log.String() + std.String()
	for _, w := range []who{hub, borrowerKey} {
		secret := strings.SplitN(strings.TrimPrefix(w.key, credgate.CallerKeyWord), "_", 2)[1]
		for name, s := range map[string]string{"caller key": w.key, "its secret half": secret} {
			if strings.Contains(out, s) {
				t.Fatalf("the log carries %s's %s:\n%s", w.id, name, out)
			}
		}
	}
	for name, s := range map[string]string{"claims": credgate.ClaimsPrefix, "pass": tok, "refresh token": "rt-secret-fail",
		"Bearer": "Bearer ", "pass in a body": `"cred"`} {
		if strings.Contains(out, s) || strings.Contains(string(body), s) {
			t.Fatalf("the log or the answer carries the %s:\n%s\n%s", name, out, body)
		}
	}
}

// TestBackdatedNow (round 2, items B and C): a pass past its life on the
// core's clock does not resolve, rebind or reach the Bedrock fallback with a
// caller's backdated now; and the fallback's switch, cap and trial mark are
// the core's pushed settings — a caller's BedrockCaller{On: true} with the
// setting off is still off.
func TestBackdatedNow(t *testing.T) {
	r := newRig(t)
	hub := r.caller(t, "hub", credgate.AllScopes, hubSubjects, nil)
	rem := r.remote(t, hub)
	ctx := context.Background()
	then := r.clk.now()
	pc, tok, err := rem.MintPass(credgate.Claims{Sub: "gh:1", WorkerID: "f/w", Machine: "m1"},
		credgate.MintRequest{Providers: []string{credgate.Claude, credgate.Codex}, TTL: time.Hour}, then)
	if err != nil {
		t.Fatal(err)
	}
	wide := credgate.BedrockCaller{On: true, CapUSD: 1e9, Profile: "global", Pass: tok}
	// the switch is the core's: off unless pushed on, whatever the caller says
	if fb, err := rem.BedrockFallback(wide, &pc, "claude-opus-5-5", then); err != nil || fb.OK || fb.Reason != "off" {
		t.Fatalf("the fallback with the setting off: %+v %v", fb, err)
	}
	if _, err := rem.PushPolicy(ctx, "fleet.fallback.bedrock", []byte("on"), then.UnixMicro()); err != nil {
		t.Fatal(err)
	}
	r.clk.add(credgate.PassTTL + time.Minute) // the pass ran out on the core's clock
	res, err := rem.Resolve(ctx, credproxy.ResolveRequest{Cred: tok, Provider: credgate.Codex}, then)
	if err == nil && res.Valid {
		t.Fatal("an expired pass resolved on a backdated now")
	}
	rb, err := rem.Rebind(ctx, credgate.RebindRequest{Cred: tok, Provider: credgate.Codex, Account: "acct1"}, then)
	if err == nil && rb.Valid {
		t.Fatal("an expired pass rebound on a backdated now")
	}
	fb, err := rem.BedrockFallback(wide, &pc, "claude-opus-5-5", then)
	if err != nil || fb.OK || !strings.Contains(fb.Reason, "expired") {
		t.Fatalf("the fallback on a backdated now: %+v %v", fb, err)
	}
	for name, why := range map[string]string{"resolve": res.Reason, "rebind": rb.Reason} {
		if !strings.Contains(why, "expired") {
			t.Errorf("%s refused for %q, not its expiry", name, why)
		}
	}
}
