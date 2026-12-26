package credgate

import (
	"context"
	"errors"
	"net/http"
	"strings"
	"testing"
	"time"
)

// P1 ③b's custody methods and the machine lease, directly on the embedded
// core (no HTTP).

func TestEmbedCustodyRows(t *testing.T) {
	f := newFixture(t)
	f.put(t, alice, Claude, "own")
	f.put(t, PoolPrincipal, Claude, "p")
	if got, err := f.core.ListSources(alice); err != nil || accounts(got) != "gh:1/own" {
		t.Fatal(accounts(got), err)
	}
	if got, err := f.core.ListSources(""); err != nil || len(got) != 2 {
		t.Fatal(accounts(got), err)
	}
	if c, err := f.core.Source(PoolPrincipal, Claude, "p"); err != nil || c.Account != "p" {
		t.Fatal(c, err)
	}
	if _, err := f.core.Source(PoolPrincipal, Claude, "nope"); !errors.Is(err, ErrNoCredential) {
		t.Fatal(err)
	}
	if err := f.core.SetSourceClass(PoolPrincipal, Claude, "p", SourceAPI, time.Now()); err != nil {
		t.Fatal(err)
	}
	if c, _ := f.core.Source(PoolPrincipal, Claude, "p"); c.Source() != SourceAPI {
		t.Fatal(c.Source())
	}
	if got, err := f.core.BedrockSources(); err != nil || len(got) != 0 {
		t.Fatal(got, err)
	}
	if err := f.core.DeleteSource(PoolPrincipal, Claude, "p"); err != nil {
		t.Fatal(err)
	}
	if err := f.core.DeleteSource(PoolPrincipal, Claude, "p"); !errors.Is(err, ErrNoCredential) {
		t.Fatal(err)
	}
}

func TestEmbedRevokeAndAudit(t *testing.T) {
	f := newFixture(t)
	now := time.Now()
	if rev, err := f.core.Revoked("mac", alice); err != nil || rev != nil {
		t.Fatal(rev, err)
	}
	if err := f.core.Revoke("mac", "", "lost", now); err != nil {
		t.Fatal(err)
	}
	rev, err := f.core.Revoked("mac", alice)
	if err != nil || rev == nil {
		t.Fatal(rev, err)
	}
	if line := RevokedLine(rev); !strings.HasPrefix(line, "this machine was revoked at ") || !strings.HasSuffix(line, " (lost)") {
		t.Fatal(line)
	}
	if revs, err := f.core.Revocations(); err != nil || len(revs) != 1 {
		t.Fatal(revs, err)
	}
	if ok, err := f.core.Unrevoke("mac", ""); err != nil || !ok {
		t.Fatal(ok, err)
	}
	if ok, _ := f.core.Unrevoke("mac", ""); ok {
		t.Fatal("lifted twice")
	}
	if err := f.core.Audit(CredAudit{Action: CredPut, PrincipalID: alice, Provider: Claude, Account: "x", Detail: "by t"}); err != nil {
		t.Fatal(err)
	}
	rows, err := f.core.AuditLog(alice, 10)
	if err != nil || len(rows) == 0 || rows[0].Detail != "by t" {
		t.Fatal(rows, err)
	}
}

func TestPausedPoolAccountsAndLabels(t *testing.T) {
	got := PausedPoolAccounts(map[string]string{"pool.paused.b": "on", "pool.paused.a": "ON", "pool.paused.c": "off",
		"pool.paused..bad": "on", "own.paused.x": "on"})
	if strings.Join(got, ",") != "a,b" {
		t.Fatal(got)
	}
	for in, want := range map[string]bool{"a": true, "a.b_c-1": true, "": false, ".a": false, "a/b": false, strings.Repeat("x", 65): false} {
		if ValidAccountLabel(in) != want {
			t.Errorf("ValidAccountLabel(%q) != %v", in, want)
		}
	}
	if got := CentralOnlyOut([]Credential{{Provider: Claude, Account: "a"}, {Provider: DeepSeek, Account: "d"}}); len(got) != 1 || got[0].Account != "a" {
		t.Fatal(got)
	}
}

func TestEmbedLeaseForMachine(t *testing.T) {
	f := newFixture(t)
	f.put(t, alice, Claude, "own")
	f.put(t, PoolPrincipal, Claude, "p1")
	f.put(t, PoolPrincipal, Claude, "p2")
	if err := f.core.Put(PoolPrincipal, DeepSeek, "ds", Secret{APIKey: "sk-test"}); err != nil {
		t.Fatal(err)
	}
	f.setting(t, "pool.paused.p2", "on")
	cl := Claims{Sub: alice, Machine: "mac", Endpoint: epA, OSUser: "alice", Trust: Trusted, Separated: true}
	ctx := context.Background()

	got, err := f.core.LeaseForMachine(ctx, cl, nil)
	if err != nil {
		t.Fatal(err)
	}
	var names []string
	for _, c := range got.Credentials {
		if c.Access == nil || c.Error != "" {
			t.Fatalf("%s not leased: %+v", c.Account, c)
		}
		names = append(names, c.Account)
		if c.Account == "p2" && !c.Paused || c.Account == "p1" && c.Paused || c.Account == "own" && c.Pool {
			t.Fatalf("flags of %s: %+v", c.Account, c)
		}
	}
	if strings.Join(names, ",") != "own,p1,p2" || len(got.Withdrawn) != 0 {
		t.Fatal(names, got.Withdrawn)
	}

	// the claims hold the core: untrusted, unseparated, revoked
	for _, c := range []struct {
		mod  func(*Claims)
		code string
	}{{func(c *Claims) { c.Trust = Untrusted }, RefuseUntrusted}, {func(c *Claims) { c.Separated = false }, RefuseNotSeparated}} {
		bad := cl
		c.mod(&bad)
		_, err := f.core.LeaseForMachine(ctx, bad, nil)
		refusal(t, err, http.StatusForbidden, c.code)
	}
	if err := f.core.Revoke("", alice, "left", time.Now()); err != nil {
		t.Fatal(err)
	}
	_, err = f.core.LeaseForMachine(ctx, cl, nil)
	refusal(t, err, http.StatusForbidden, RefuseRevoked)
	if _, err := f.core.Unrevoke("", alice); err != nil {
		t.Fatal(err)
	}

	// a machine policy that leaves the person out withdraws every row
	f.hub.denied = "not open to gh:1"
	got, err = f.core.LeaseForMachine(ctx, cl, nil)
	if err != nil || len(got.Credentials) != 0 || len(got.Withdrawn) != 3 ||
		got.Withdrawn[0].Error != MachineDisabledWord+"：not open to gh:1" {
		t.Fatal(got, err)
	}
	f.hub.denied = ""

	// a source policy narrows it and names why
	f.hub.policy = SourcePolicy{User: Allow{Set: true, None: true}}
	got, err = f.core.LeaseForMachine(ctx, cl, nil)
	if err != nil || len(got.Credentials) != 0 || len(got.Withdrawn) != 3 {
		t.Fatal(got, err)
	}
	f.hub.policy = SourcePolicy{}
	f.hub.policyErr = errors.New("unreadable")
	if _, err := f.core.LeaseForMachine(ctx, cl, nil); err == nil {
		t.Fatal("an unreadable policy must refuse the lease")
	}
	f.hub.policyErr = nil

	// every decision is an audit row
	rows, _ := f.core.AuditLog(alice, 100)
	var issued, denied int
	for _, r := range rows {
		switch r.Action {
		case CredIssue:
			issued++
		case CredDeny:
			denied++
		}
	}
	if issued != 3 || denied < 6 {
		t.Fatal(issued, denied)
	}
}

// A central-route machine's lease (Claims.LeaseProviders, the hub's
// fleet.cred_route.<machine>): only the named providers are leased — the
// subscriptions are neither handed out nor audited as issued — and no
// providers named is the lease as before.
func TestEmbedLeaseProvidersOnly(t *testing.T) {
	f := newFixture(t)
	f.put(t, alice, Claude, "own")
	f.put(t, PoolPrincipal, Claude, "p1")
	if err := f.core.Put(alice, GitHub, "gh", Secret{Token: "ghp_x", User: "alice"}); err != nil {
		t.Fatal(err)
	}
	cl := Claims{Sub: alice, Machine: "mac", Endpoint: epA, OSUser: "alice", Trust: Trusted, Separated: true,
		LeaseProviders: []string{GitHub}}
	ctx := context.Background()
	got, err := f.core.LeaseForMachine(ctx, cl, nil)
	if err != nil {
		t.Fatal(err)
	}
	if len(got.Credentials) != 1 || got.Credentials[0].Provider != GitHub || got.Credentials[0].Access == nil || len(got.Withdrawn) != 0 {
		t.Fatalf("a github-only lease: %+v", got)
	}
	rows, _ := f.core.AuditLog(alice, 100)
	for _, r := range rows {
		if r.Action == CredIssue && r.Provider != GitHub {
			t.Fatalf("a github-only lease issued %s/%s", r.Provider, r.Account)
		}
	}
	cl.LeaseProviders = nil
	got, err = f.core.LeaseForMachine(ctx, cl, nil)
	if err != nil || len(got.Credentials) != 3 {
		t.Fatalf("no providers named = every row: %+v %v", got, err)
	}
	if n := len(LeaseProvidersOnly([]Credential{{Provider: Claude}, {Provider: GitHub}}, nil)); n != 2 {
		t.Fatalf("LeaseProvidersOnly(nil) kept %d of 2", n)
	}
}

// A Claude setup token stored with no expires_at reaches a machine all the
// same. A node files a Claude credential only with an end (the agent's
// writeClaudeCred, the machine's pool sync), so a lease that stated none left
// the account off every direct-route machine. The lease states one — a year
// from the lease, the longest a setup token lives — while the row and the
// vault keep saying the hub knows none, a stated end is handed down as
// stated, and a token the upstream refused is still not leased.
func TestLeaseForMachineSetupTokenWithNoStatedEnd(t *testing.T) {
	f := newFixture(t)
	const year = 365 * 24 * time.Hour
	const unstated = "sk-ant-oat01-test-unstated"
	stated := time.Now().Add(200 * 24 * time.Hour).UTC().Truncate(time.Second)
	if err := f.core.Put(PoolPrincipal, Claude, "stated", Secret{SetupToken: "sk-ant-oat01-test-stated", ExpiresAt: &stated}); err != nil {
		t.Fatal(err)
	}
	if err := f.core.Put(PoolPrincipal, Claude, "unstated", Secret{SetupToken: unstated}); err != nil {
		t.Fatal(err)
	}
	f.put(t, alice, Claude, "own")
	before, err := f.st.Credential(PoolPrincipal, Claude, "unstated")
	if err != nil || before == nil || before.Kind != KindSetupToken || before.SecretExpiresAt != nil {
		t.Fatalf("the row as stored: %+v %v", before, err)
	}
	cl := Claims{Sub: alice, Machine: "mac", Endpoint: epA, OSUser: "alice", Trust: Trusted, Separated: true}
	ctx := context.Background()
	leased := func() map[string]NodeCredential {
		t.Helper()
		got, err := f.core.LeaseForMachine(ctx, cl, nil)
		if err != nil {
			t.Fatal(err)
		}
		by := map[string]NodeCredential{}
		for _, c := range got.Credentials {
			by[c.Account] = c
		}
		return by
	}

	t0 := time.Now()
	by := leased()
	t1 := time.Now()
	un := by["unstated"]
	if un.Access == nil || un.Access.AccessToken != unstated || un.Error != "" || !un.Pool || un.Kind != KindSetupToken {
		t.Fatalf("the setup token with no stated end was not leased: error=%q pool=%v kind=%q", un.Error, un.Pool, un.Kind)
	}
	if un.ExpiresAt == nil {
		t.Fatal("leased with no expires_at: a node files no Claude credential without one, so the account never reaches a direct-route machine")
	}
	if lo, hi := t0.Add(year-2*time.Second), t1.Add(year+time.Second); un.ExpiresAt.Before(lo) || un.ExpiresAt.After(hi) {
		t.Fatalf("the lease's end = %s, want a year from the lease (%s … %s)", un.ExpiresAt, lo, hi)
	}
	if st := by["stated"]; st.Access == nil || st.ExpiresAt == nil || !st.ExpiresAt.Equal(stated) {
		t.Fatalf("a stated end must be handed down as stated: %v, want %s", st.ExpiresAt, stated)
	}
	if own := by["own"]; own.Access == nil || own.ExpiresAt == nil || own.ExpiresAt.After(t1.Add(2*time.Hour)) {
		t.Fatalf("a refreshed account keeps its access token's end: %v", own.ExpiresAt)
	}

	// The hub still knows no end: nothing was written to the row, and the
	// vault's own lease (the central route, the pool manifest) states none.
	after, err := f.st.Credential(PoolPrincipal, Claude, "unstated")
	if err != nil || after.SecretExpiresAt != nil || after.Version != before.Version || !after.UpdatedAt.Equal(before.UpdatedAt) {
		t.Fatalf("the lease changed the row: %+v %v", after, err)
	}
	if acc, err := f.core.Lease(ctx, PoolPrincipal, Claude, "unstated"); err != nil || acc.ExpiresAt != nil {
		t.Fatalf("the vault's lease states an end the hub does not know: %v %v", acc.ExpiresAt, err)
	}

	// The end the lease states is never what ends the token: the upstream's
	// refusal is, and then the row is answered reauth_required with no access.
	if dropped, err := f.core.RejectUpstream(PoolPrincipal, Claude, "unstated", AccessFingerprint(unstated), "invalid_token", "t"); err != nil || !dropped {
		t.Fatalf("reject: %v %v", dropped, err)
	}
	un = leased()["unstated"]
	if un.Access != nil || un.ExpiresAt != nil || un.State != CredStateReauth || un.Error == "" {
		t.Fatalf("a refused setup token was leased again: state=%q error=%q end=%v", un.State, un.Error, un.ExpiresAt)
	}
}
