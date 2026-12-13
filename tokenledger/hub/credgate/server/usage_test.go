package server

import (
	"context"
	"net/http"
	"strings"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
)

// The usage callback (CRED-GATEWAY.md §7 ⑤b 第 3 条, BREAK-IT
// credgate-usage-callback-abuse): the proxy's key and a pass file a report
// only for a request that pass could have made — the pass live, or expired or
// revoked within UsageGrace (a request still running); the account one this pass's
// session was bound or resolved to; source=bedrock only after this pass was
// granted the fallback; every count within UsageFieldMax.

type usageRig struct {
	*rig
	proxy who
	rem   *credgate.Remote
}

func newUsageRig(t *testing.T) usageRig {
	t.Helper()
	r := newRig(t)
	hub := r.caller(t, "hub", credgate.AllScopes, credgate.FullRangeSubjects, nil)
	u := usageRig{rig: r, proxy: r.caller(t, "proxy", []string{credgate.ScopeProxy}, nil, nil), rem: r.remote(t, hub)}
	push(t, u.rem, credgate.PolicyModeKey, map[string]bool{"strict": false}, 1)
	push(t, u.rem, "m:m1", credgate.MachinePolicy{Machine: "m1", Endpoints: []string{"ep1"}}, 1)
	push(t, u.rem, "p:gh:1", map[string]any{}, 1)
	if _, err := u.rem.PushPolicy(context.Background(), "fleet.fallback.bedrock", []byte("on"), r.clk.now().UnixMicro()); err != nil {
		t.Fatal(err)
	}
	for _, a := range []struct{ owner, account string }{{"gh:1", "a-own"}, {"gh:2", "b-own"}} {
		if err := u.rem.Put(a.owner, credgate.Codex, a.account, credgate.Secret{RefreshToken: "rt-" + a.account, AccountID: "id-" + a.account}); err != nil {
			t.Fatal(err)
		}
	}
	if err := u.rem.Put(credgate.PoolPrincipal, credgate.Claude, "bedrock1", credgate.Secret{AWSAccessKeyID: "AKID", AWSSecretAccessKey: "sk"}); err != nil {
		t.Fatal(err)
	}
	return u
}

func (u usageRig) mint(t *testing.T, sub, worker string, ttl time.Duration) (credgate.PassClaims, string) {
	t.Helper()
	pc, tok, err := u.rem.MintPass(credgate.Claims{Sub: sub, WorkerID: worker, Machine: "m1", Endpoint: "ep1"},
		credgate.MintRequest{Providers: []string{credgate.Codex, credgate.Claude}, TTL: ttl}, u.clk.now())
	if err != nil {
		t.Fatal(err)
	}
	return pc, tok
}

func (u usageRig) resolve(t *testing.T, pass string) (owner, account string) {
	t.Helper()
	st, m := u.proxyPost(t, u.proxy, ProxyResolvePath, map[string]any{"cred": pass, "provider": credgate.Codex}, true)
	if st != http.StatusOK || m["valid"] != true {
		t.Fatalf("resolve: %d %v", st, m)
	}
	return m["owner"].(string), m["account"].(string)
}

func (u usageRig) report(t *testing.T, body map[string]any) (int, map[string]any) {
	t.Helper()
	return u.proxyPost(t, u.proxy, ProxyUsagePath, body, true)
}

func (u usageRig) rows(t *testing.T) int {
	t.Helper()
	rows, err := u.rem.Ledger(context.Background(), 0, 1000)
	if err != nil {
		t.Fatal(err)
	}
	return len(rows)
}

func wantRefused(t *testing.T, what string, st int, m map[string]any, status int, code string) {
	t.Helper()
	if st != status || m["error"] != code {
		t.Errorf("%s: %d %v; want %d %s", what, st, m, status, code)
	}
}

// TestUsageAccountBound: a report names an account this pass's session was
// resolved to (still filed after a rebind moved it) — never another person's
// account, never none.
func TestUsageAccountBound(t *testing.T) {
	u := newUsageRig(t)
	_, pass := u.mint(t, "gh:1", "f/a", time.Hour)
	owner, acct := u.resolve(t, pass)
	if owner != "gh:1" || acct != "a-own" {
		t.Fatalf("resolved %s/%s", owner, acct)
	}
	if st, m := u.report(t, map[string]any{"cred": pass, "provider": credgate.Codex, "owner": owner, "account": acct, "in": 7, "out": 3}); st != http.StatusOK || m["principal"] != "gh:1" {
		t.Fatalf("the resolved account: %d %v", st, m)
	}
	n := u.rows(t)
	st, m := u.report(t, map[string]any{"cred": pass, "provider": credgate.Codex, "owner": "gh:2", "account": "b-own", "in": 7})
	wantRefused(t, "another person's account", st, m, http.StatusForbidden, UsageAccountNotBound)
	st, m = u.report(t, map[string]any{"cred": pass, "provider": credgate.Codex, "in": 7})
	wantRefused(t, "no account", st, m, http.StatusForbidden, UsageAccountNotBound)
	st, m = u.report(t, map[string]any{"cred": pass, "provider": credgate.Codex, "owner": owner, "account": "a-other", "in": 7})
	wantRefused(t, "an account the session never had", st, m, http.StatusForbidden, UsageAccountNotBound)
	// the same account under another provider: its mark is the provider's own
	st, m = u.report(t, map[string]any{"cred": pass, "provider": credgate.Claude, "owner": owner, "account": acct, "in": 7})
	wantRefused(t, "the resolved account under another provider", st, m, http.StatusForbidden, UsageAccountNotBound)
	if got := u.rows(t); got != n {
		t.Fatalf("a refused report was filed: %d rows, then %d", n, got)
	}
	// the session moves to another account (bound by the hub, not by this
	// pass's resolve): a request still running on the first one is filed
	if _, err := u.rig.st.SetSessionBind(credgate.SessionBind{WorkerID: "f/a", Provider: credgate.Codex, Owner: "gh:1", Account: "a-moved", SetBy: "test"}, u.clk.now()); err != nil {
		t.Fatal(err)
	}
	if st, m := u.report(t, map[string]any{"cred": pass, "provider": credgate.Codex, "owner": owner, "account": acct, "in": 1}); st != http.StatusOK {
		t.Errorf("the account it was resolved to, after a move: %d %v", st, m)
	}
	if st, m := u.report(t, map[string]any{"cred": pass, "provider": credgate.Codex, "owner": "gh:1", "account": "a-moved", "in": 1}); st != http.StatusOK {
		t.Errorf("the account it is bound to now: %d %v", st, m)
	}
}

// TestUsageOldPassFillsBudget (attack 1): a pass long expired, or revoked
// long ago, used to file usage onto its person's budget — refused, nothing
// filed; one expired or revoked within UsageGrace (a request still running)
// is filed.
func TestUsageOldPassFillsBudget(t *testing.T) {
	u := newUsageRig(t)
	_, pass := u.mint(t, "gh:1", "f/a", credgate.PassMinTTL)
	owner, acct := u.resolve(t, pass)
	rep := map[string]any{"cred": pass, "provider": credgate.Codex, "owner": owner, "account": acct, "in": UsageFieldMax, "out": UsageFieldMax}
	u.clk.add(credgate.PassMinTTL + time.Minute)
	if st, m := u.report(t, rep); st != http.StatusOK {
		t.Fatalf("expired within the grace: %d %v", st, m)
	}
	n := u.rows(t)
	u.clk.add(UsageGrace)
	for i := 0; i < 3; i++ {
		st, m := u.report(t, rep)
		wantRefused(t, "expired past the grace", st, m, http.StatusForbidden, UsagePassExpired)
	}
	if got := u.rows(t); got != n {
		t.Fatalf("an old pass filed usage: %d rows, then %d", n, got)
	}

	// revoked: filed within the grace of the revocation, refused after it
	pc, live := u.mint(t, "gh:1", "f/b", time.Hour)
	o2, a2 := u.resolve(t, live)
	if _, _, err := u.rem.RevokePass(pc.ID, "", "operator", "test", u.clk.now()); err != nil {
		t.Fatal(err)
	}
	u.clk.add(UsageGrace - time.Minute)
	if st, m := u.report(t, map[string]any{"cred": live, "provider": credgate.Codex, "owner": o2, "account": a2, "in": 1}); st != http.StatusOK {
		t.Fatalf("revoked within the grace: %d %v", st, m)
	}
	n = u.rows(t)
	u.clk.add(2 * time.Minute)
	st, m := u.report(t, map[string]any{"cred": live, "provider": credgate.Codex, "owner": o2, "account": a2, "in": 1})
	wantRefused(t, "revoked longer ago than the grace", st, m, http.StatusForbidden, UsagePassRevoked)

	// the person revoked (every pass of theirs on the machine): filed within
	// the grace, the pass since expired too; refused once the revocation is
	// past the grace (the expiry still within its own)
	_, p3 := u.mint(t, "gh:1", "f/c", time.Hour)
	o3, a3 := u.resolve(t, p3)
	if err := u.rem.Revoke("m1", "gh:1", "operator", u.clk.now()); err != nil {
		t.Fatal(err)
	}
	u.clk.add(time.Hour + time.Second)
	if st, m := u.report(t, map[string]any{"cred": p3, "provider": credgate.Codex, "owner": o3, "account": a3, "in": 1}); st != http.StatusOK {
		t.Fatalf("a pass of a person revoked within the grace: %d %v", st, m)
	}
	n = u.rows(t)
	u.clk.add(UsageGrace - time.Hour)
	st, m = u.report(t, map[string]any{"cred": p3, "provider": credgate.Codex, "owner": o3, "account": a3, "in": 1})
	wantRefused(t, "a pass of a person revoked past the grace", st, m, http.StatusForbidden, UsagePassRevoked)
	if got := u.rows(t); got != n {
		t.Fatalf("a pass revoked long ago filed usage: %d rows, then %d", n, got)
	}
}

// TestUsageRevokedEarliest (verification): the grace runs from the
// earliest revocation — the machine revoked, then later the person: a report
// past the grace of the first is refused, the second does not reopen it.
func TestUsageRevokedEarliest(t *testing.T) {
	u := newUsageRig(t)
	_, pass := u.mint(t, "gh:1", "f/a", 3*time.Hour)
	owner, acct := u.resolve(t, pass)
	rep := map[string]any{"cred": pass, "provider": credgate.Codex, "owner": owner, "account": acct, "in": 1}
	if err := u.rem.Revoke("m1", "", "operator", u.clk.now()); err != nil {
		t.Fatal(err)
	}
	u.clk.add(time.Hour)
	if err := u.rem.Revoke("", "gh:1", "operator", u.clk.now()); err != nil {
		t.Fatal(err)
	}
	if st, m := u.report(t, rep); st != http.StatusOK {
		t.Fatalf("within the grace of the first revocation: %d %v", st, m)
	}
	n := u.rows(t)
	u.clk.add(UsageGrace - time.Hour + time.Minute) // past the first's grace, within the second's
	st, m := u.report(t, rep)
	wantRefused(t, "past the grace of the earliest revocation", st, m, http.StatusForbidden, UsagePassRevoked)
	if got := u.rows(t); got != n {
		t.Fatalf("a report past the earliest revocation's grace filed: %d rows, then %d", n, got)
	}
}

// TestUsageRevokedUnstamped (verification): a service's standing pass —
// its key revoked: the grace runs from the key's revoked_at; its caller
// disabled (no row says when): from the first time the core saw it, kept
// across a restart, never reopened.
func TestUsageRevokedUnstamped(t *testing.T) {
	u := newUsageRig(t)
	push(t, u.rem, credgate.PolicyPersonNS+"svc:search", map[string]any{}, 1)
	if err := u.rem.Put(credgate.PoolPrincipal, credgate.Codex, "acct1", credgate.Secret{RefreshToken: "rt-1", AccountID: "a1"}); err != nil {
		t.Fatal(err)
	}
	selfPass := func(id string) (who, map[string]any) {
		t.Helper()
		svc := u.caller(t, id, []string{credgate.ScopePassSelf}, nil, []string{"*"})
		_, tok, err := u.remote(t, svc).MintPass(credgate.Claims{Sub: "c:" + id}, credgate.MintRequest{Providers: []string{credgate.Codex}}, u.clk.now())
		if err != nil {
			t.Fatal(err)
		}
		owner, acct := u.resolve(t, tok)
		return svc, map[string]any{"cred": tok, "provider": credgate.Codex, "owner": owner, "account": acct, "in": 1}
	}

	// the key revoked: from its revoked_at, whenever the core first hears
	svc, rep := selfPass("search")
	if _, err := u.st.RevokeCredgateCallerKey(svc.pfx, u.clk.now()); err != nil {
		t.Fatal(err)
	}
	u.clk.add(UsageGrace + time.Minute)
	st, m := u.report(t, rep)
	wantRefused(t, "a service key revoked longer ago than the grace", st, m, http.StatusForbidden, UsagePassRevoked)

	// the caller disabled: no time on record — the first sight starts the grace
	push(t, u.rem, credgate.PolicyPersonNS+"svc:crawl", map[string]any{}, 1)
	_, rep = selfPass("crawl")
	c, err := u.st.CredgateCaller("crawl")
	if err != nil {
		t.Fatal(err)
	}
	c.Enabled = false
	if err := u.st.PutCredgateCaller(*c, u.clk.now()); err != nil {
		t.Fatal(err)
	}
	u.clk.add(time.Minute)
	if st, m := u.report(t, rep); st != http.StatusOK {
		t.Fatalf("first seen disabled: %d %v", st, m)
	}
	u.clk.add(UsageGrace - time.Minute)
	if st, m := u.report(t, rep); st != http.StatusOK {
		t.Fatalf("within the grace of the first sight: %d %v", st, m)
	}
	u.clk.add(2 * time.Minute)
	u.srv.Prune(u.clk.now()) // the grace row pruned: no second grace
	n := u.rows(t)
	for i := 0; i < 3; i++ {
		st, m = u.report(t, rep)
		wantRefused(t, "disabled longer ago than the grace", st, m, http.StatusForbidden, UsagePassRevoked)
	}
	if got := u.rows(t); got != n {
		t.Fatalf("a pass disabled long ago filed usage: %d rows, then %d", n, got)
	}
}

// TestUsageRevokedMidRequest: a request starts, its pass is revoked (by the
// machine that issued it, or the session ending) while it runs — the report
// is filed and counted against the person's budget, the Bedrock one too: a
// revocation is not a way to ride unmetered.
func TestUsageRevokedMidRequest(t *testing.T) {
	u := newUsageRig(t)
	push(t, u.rem, "p:gh:1", map[string]any{"budgets": []string{"p:gh:1"}}, 2)
	rule := `{"rules":[{"window":"rolling","name":"5h","span":"5h","limit_tokens":100,"code":"quota_exceeded","meter":{"ledger":"person","id":"gh:1"}}]}`
	if _, err := u.rem.PushBudget(context.Background(), "p:gh:1", []byte(rule), u.clk.now().UnixMicro()); err != nil {
		t.Fatal(err)
	}
	pc, pass := u.mint(t, "gh:1", "f/a", time.Hour)
	owner, acct := u.resolve(t, pass)
	st, fb := u.proxyPost(t, u.proxy, ProxyFallbackPath, map[string]any{"cred": pass, "provider": credgate.Claude, "model": "claude-opus-5-5"}, true)
	if st != http.StatusOK || fb["ok"] != true {
		t.Fatalf("fallback: %d %v", st, fb)
	}
	if _, _, err := u.rem.RevokePass(pc.ID, "", "m1", "the session ended", u.clk.now()); err != nil {
		t.Fatal(err)
	}
	u.clk.add(30 * time.Minute)
	n := u.rows(t)
	st, m := u.report(t, map[string]any{"cred": pass, "provider": credgate.Codex, "owner": owner, "account": acct, "in": 150, "out": 10})
	if st != http.StatusOK || m["principal"] != "gh:1" || m["over"] != true || m["error"] != "quota_exceeded" {
		t.Fatalf("a report after a mid-request revocation: %d %v; want 200, gh:1, over quota_exceeded", st, m)
	}
	st, m = u.report(t, map[string]any{"cred": pass, "provider": credgate.Claude, "owner": "pool", "account": "bedrock1",
		"source": credgate.UsageSourceBedrock, "in": 5})
	if st != http.StatusOK {
		t.Fatalf("a Bedrock report after a mid-request revocation: %d %v; want 200", st, m)
	}
	if got := u.rows(t); got != n+2 {
		t.Fatalf("%d rows filed, want 2", got-n)
	}
}

// TestUsageBedrockWithoutFallback (attack 2): source=bedrock from a pass
// that never went through the fallback — the Bedrock cap filled for nothing
// — is refused; after a granted fallback, its account is filed.
func TestUsageBedrockWithoutFallback(t *testing.T) {
	u := newUsageRig(t)
	_, pass := u.mint(t, "gh:1", "f/a", time.Hour)
	bed := map[string]any{"cred": pass, "provider": credgate.Claude, "owner": "pool", "account": "bedrock1", "source": credgate.UsageSourceBedrock, "in": UsageFieldMax, "out": UsageFieldMax}
	n := u.rows(t)
	for i := 0; i < 3; i++ {
		st, m := u.report(t, bed)
		wantRefused(t, "bedrock with no fallback", st, m, http.StatusForbidden, UsageNotFallback)
	}
	if got := u.rows(t); got != n {
		t.Fatalf("bedrock usage filed without a fallback: %d rows, then %d", n, got)
	}
	st, fb := u.proxyPost(t, u.proxy, ProxyFallbackPath, map[string]any{"cred": pass, "provider": credgate.Claude, "model": "claude-opus-5-5"}, true)
	if st != http.StatusOK || fb["ok"] != true || fb["account"] != "bedrock1" {
		t.Fatalf("fallback: %d %v", st, fb)
	}
	if st, m := u.report(t, bed); st != http.StatusOK {
		t.Fatalf("bedrock after the fallback: %d %v", st, m)
	}
	other := map[string]any{"cred": pass, "provider": credgate.Claude, "owner": "pool", "account": "bedrock9", "source": credgate.UsageSourceBedrock, "in": 1}
	st, m := u.report(t, other)
	wantRefused(t, "bedrock on an account the fallback did not grant", st, m, http.StatusForbidden, UsageNotFallback)
	// another pass of the same person: its own fallback, not this one's
	_, p2 := u.mint(t, "gh:1", "f/b", time.Hour)
	bed["cred"] = p2
	st, m = u.report(t, bed)
	wantRefused(t, "bedrock on another pass's fallback", st, m, http.StatusForbidden, UsageNotFallback)
}

// TestUsageFieldCaps: each count within [0, UsageFieldMax], each word within
// UsageWordMax — 400 usage_out_of_range, nothing filed.
func TestUsageFieldCaps(t *testing.T) {
	u := newUsageRig(t)
	_, pass := u.mint(t, "gh:1", "f/a", time.Hour)
	owner, acct := u.resolve(t, pass)
	long := make([]byte, UsageWordMax+1)
	for i := range long {
		long[i] = 'm'
	}
	for name, kv := range map[string][2]any{
		"in":          {"in", UsageFieldMax + 1},
		"out":         {"out", UsageFieldMax + 1},
		"cache_read":  {"cache_read", UsageFieldMax + 1},
		"cache_write": {"cache_write", UsageFieldMax + 1},
		"negative":    {"in", -1},
		"model":       {"model", string(long)},
	} {
		body := map[string]any{"cred": pass, "provider": credgate.Codex, "owner": owner, "account": acct, "in": 1}
		body[kv[0].(string)] = kv[1]
		st, m := u.report(t, body)
		wantRefused(t, name, st, m, http.StatusBadRequest, UsageOutOfRange)
	}
	if got := u.rows(t); got != 0 {
		t.Fatalf("an out-of-range report was filed: %d rows", got)
	}
}

// TestUsageMarkKeys: a mark's key holds no NUL byte (Postgres refuses one in
// TEXT, SQLSTATE 08P01 — no mark was ever written on a Postgres core), and two
// different (provider, owner, account) never share a key, whatever the words
// hold — the separator, an escape, a NUL of their own.
func TestUsageMarkKeys(t *testing.T) {
	words := []string{"", "a", "b", ":", "a:b", "a:", ":b", "%", "%3A", "+", " ", "a b", "a+b", "\x00", "a\x00b", "\xff", "é"}
	seen := map[string][]string{}
	for _, p := range words {
		for _, o := range words {
			for _, a := range words {
				k := accountMark(p, o, a)
				if strings.ContainsRune(k, 0) {
					t.Fatalf("accountMark(%q, %q, %q) = %q holds NUL", p, o, a, k)
				}
				if prev, dup := seen[k]; dup {
					t.Fatalf("accountMark(%q, %q, %q) = %q, the same as %q", p, o, a, k, prev)
				}
				seen[k] = []string{"acct", p, o, a}
			}
		}
	}
	for _, a := range words {
		k := bedrockMark(a)
		if strings.ContainsRune(k, 0) {
			t.Fatalf("bedrockMark(%q) = %q holds NUL", a, k)
		}
		if prev, dup := seen[k]; dup {
			t.Fatalf("bedrockMark(%q) = %q, the same as %q", a, k, prev)
		}
		seen[k] = []string{"bedrock", a}
	}
	for _, k := range []string{revokedSeenMark, revokedGraceMark} {
		if prev, dup := seen[k]; dup {
			t.Fatalf("%q is also the mark of %q", k, prev)
		}
	}
}

// TestUsageLegacyMarks: a mark a SQLite core wrote in the first, NUL-joined
// spelling before the upgrade still counts — the resolved account after a
// move, the fallback's Bedrock account — until it runs out.
func TestUsageLegacyMarks(t *testing.T) {
	u := newUsageRig(t)
	pc, pass := u.mint(t, "gh:1", "f/a", time.Hour)
	until := u.clk.now().Add(time.Hour).UTC().Format("2006-01-02T15:04:05.000000000Z") // the store's cgTimeLayout
	for _, k := range []string{legacyAccountMark(credgate.Codex, "gh:1", "a-own"), legacyBedrockMark("bedrock1")} {
		if _, err := u.rig.st.DB().Exec(`INSERT INTO credgate_seen (ns, k, until) VALUES (?, ?, ?)`, passNS(pc.ID), k, until); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := u.rig.st.SetSessionBind(credgate.SessionBind{WorkerID: "f/a", Provider: credgate.Codex, Owner: "gh:1", Account: "a-moved", SetBy: "test"}, u.clk.now()); err != nil {
		t.Fatal(err)
	}
	if st, m := u.report(t, map[string]any{"cred": pass, "provider": credgate.Codex, "owner": "gh:1", "account": "a-own", "in": 1}); st != http.StatusOK {
		t.Errorf("a legacy account mark: %d %v", st, m)
	}
	if st, m := u.report(t, map[string]any{"cred": pass, "provider": credgate.Claude, "owner": "pool", "account": "bedrock1",
		"source": credgate.UsageSourceBedrock, "in": 1}); st != http.StatusOK {
		t.Errorf("a legacy Bedrock mark: %d %v", st, m)
	}
	st, m := u.report(t, map[string]any{"cred": pass, "provider": credgate.Codex, "owner": "gh:1", "account": "a-other", "in": 1})
	wantRefused(t, "an account with no mark of either spelling", st, m, http.StatusForbidden, UsageAccountNotBound)
	u.clk.add(2 * time.Hour)
	st, m = u.report(t, map[string]any{"cred": pass, "provider": credgate.Codex, "owner": "gh:1", "account": "a-own", "in": 1})
	if st == http.StatusOK {
		t.Errorf("a legacy mark past its until still counts: %d %v", st, m)
	}
}
