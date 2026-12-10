package coretest

import (
	"context"
	"crypto/ed25519"
	"encoding/base64"
	"encoding/json"
	"errors"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate/corestore"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate/server"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credvault"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// The two ways of reaching a core.
const (
	ModeEmbedded = "embedded"
	ModeRemote   = "remote"
)

// Fixture is what the suite needs of a core beyond the Core itself: which
// way it is reached, its clock, its lock, the documents the hub pushes, and a
// core with no vault and no pass keys. A factory handed to Run returns one.
type Fixture interface {
	credgate.Core
	Mode() string
	Now() time.Time
	Advance(d time.Duration)
	Lock(why string)
	Unlock()
	// Push puts a pushed policy document (key, JSON of v) — what the hub
	// writes into the core's tables in both ways (§5.3).
	Push(key string, v any)
	// PushBudget puts a pushed budget document.
	PushBudget(key string, v any)
	// Off is a core with no vault and no pass keys, reached the same way.
	Off() credgate.Core
}

// base is both fixtures' clock start: one fixed instant, so the two legs'
// answers carry the same times.
var base = time.Date(2026, 6, 1, 0, 0, 0, 0, time.UTC)

type clock struct {
	mu sync.Mutex
	t  time.Time
}

func (c *clock) now() time.Time { c.mu.Lock(); defer c.mu.Unlock(); return c.t }
func (c *clock) add(d time.Duration) {
	c.mu.Lock()
	c.t = c.t.Add(d)
	c.mu.Unlock()
}

// refresher is the provider, scripted by the refresh token: "rt-dead…" is
// refused for good (a new login is needed), "rt-unavail…" cannot be asked,
// "rt-rotate…" rotates (the answer carries the token + "-next"), anything
// else answers "AT-" + the token, valid for an hour on the core's
// clock.
type refresher struct{ clk *clock }

func (f refresher) Refresh(_ context.Context, provider string, s credvault.Secret) (credvault.Access, credvault.Secret, error) {
	switch {
	case strings.HasPrefix(s.RefreshToken, "rt-dead"):
		return credvault.Access{}, s, &credvault.ProviderRefusal{Status: 400, Code: "invalid_grant", Body: `{"error":"invalid_grant"}`}
	case strings.HasPrefix(s.RefreshToken, "rt-unavail"):
		return credvault.Access{}, s, credvault.ErrRefreshUnavailable
	}
	exp := f.clk.now().Add(time.Hour)
	next := s
	if strings.HasPrefix(s.RefreshToken, "rt-rotate") {
		next.RefreshToken = s.RefreshToken + "-next"
	}
	return credvault.Access{AccessToken: "AT-" + s.RefreshToken, AccountID: s.AccountID, ExpiresAt: &exp}, next, nil
}

// exchange is the provider's token endpoint, scripted by the code:
// "code-bad" is refused (invalid_grant), "code-down" cannot be asked, any
// other answers a whole grant.
func exchange(_ context.Context, provider string, form map[string]string, _ string) (int, []byte, error) {
	switch form["code"] {
	case "code-bad":
		return 400, []byte(`{"error":"invalid_grant","error_description":"words the provider chose"}`), nil
	case "code-down":
		return 503, []byte(`upstream page`), nil
	}
	return 200, []byte(`{"access_token":"AT-login","refresh_token":"rt-login-` + provider + `","expires_in":3600,"scope":"user:inference","id_token":"` + loginIDToken + `"}`), nil
}

// loginIDToken is a ChatGPT id_token naming an account and a plan (the
// signature is not read).
var loginIDToken = "e30." + base64.RawURLEncoding.EncodeToString([]byte(
	`{"https://api.openai.com/auth":{"chatgpt_account_id":"acct-login","chatgpt_plan_type":"plus"}}`)) + ".sig"

// probe is the messages endpoint, scripted by the setup-token: "…bad…" is
// refused, "…down…" cannot be asked, any other is good.
func probe(_ context.Context, token string) error {
	switch {
	case strings.Contains(token, "bad"):
		return credvault.ErrTokenInvalid
	case strings.Contains(token, "down"):
		return errors.New("unreachable")
	}
	return nil
}

// lender is the lending core of a remote source: a URL naming "withdrawn"
// no longer lends the account.
type lender struct{ clk *clock }

func (l lender) LeaseRemote(_ context.Context, _ string, r credvault.RemoteSource) (credvault.Access, error) {
	if strings.Contains(r.URL, "withdrawn") {
		return credvault.Access{}, credvault.ErrUpstreamWithdrawn
	}
	exp := l.clk.now().Add(time.Hour)
	return credvault.Access{AccessToken: "AT-remote-" + r.Account, ExpiresAt: &exp}, nil
}

// core is one core process's state: its store, vault, server and clock.
type core struct {
	st    *store.Store
	vault *credvault.Vault
	srv   *server.Server
	clk   *clock
}

const coreID = "coretest"

func seed(b byte) []byte {
	k := make([]byte, 32)
	for i := range k {
		k[i] = b
	}
	return k
}

func newCore(t *testing.T, name string, clk *clock, on bool) *core {
	t.Helper()
	st, err := store.Open(filepath.Join(t.TempDir(), name+".db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { st.Close() })
	if err := st.EnsureNodes(); err != nil {
		t.Fatal(err)
	}
	c := &core{st: st, clk: clk}
	cfg := server.Config{ID: coreID, Store: st, Now: clk.now, Logf: t.Logf}
	if on {
		sealer, err := credvault.NewSealer(seed(7))
		if err != nil {
			t.Fatal(err)
		}
		c.vault = &credvault.Vault{Store: st, Sealer: sealer, Refresher: refresher{clk}, Remotes: lender{clk}, Now: clk.now,
			Exchange: exchange, ProbeSetup: probe}
		cfg.Vault = c.vault
		cfg.SessionKey = seed(3)
		cfg.SignKey = ed25519.NewKeyFromSeed(seed(5))
	}
	c.srv = server.New(cfg)
	return c
}

func (c *core) push(t *testing.T, key string, v any, budget bool) {
	t.Helper()
	// a string is the body as is (own.paused.… holds "on"); else its JSON
	body, ok := v.(string)
	if !ok {
		b, err := json.Marshal(v)
		if err != nil {
			t.Fatal(err)
		}
		body = string(b)
	}
	put, get := c.st.PutCredgatePolicy, c.st.CredgatePolicy
	if budget {
		put, get = c.st.PutCredgateBudget, c.st.CredgateBudget
	}
	var ver int64 = 1
	if d, err := get(key); err == nil && d != nil {
		ver = d.Version + 1
	}
	if _, err := put(corestore.Doc{Key: key, Body: body, Version: ver, UpdatedAt: c.clk.now()}); err != nil {
		t.Fatal(key, err)
	}
}

func (c *core) lock(why string) { c.vault.SetLocked(why, c.clk.now()) }
func (c *core) unlock(t *testing.T) {
	s, err := credvault.NewSealer(seed(7))
	if err != nil {
		t.Fatal(err)
	}
	c.vault.Unlock(s)
}

// Embedded is the core as the hub runs it today, in process over a SQLite
// store (Postgres under the store's Postgres leg): the very core the
// server's routes call, built the same way for each call's claims.
func Embedded(t *testing.T) credgate.Core {
	clk := &clock{t: base}
	c := newCore(t, "embedded", clk, true)
	return &embeddedFix{Core: c.srv.Core(&credgate.Claims{}), c: c, t: t}
}

type embeddedFix struct {
	credgate.Core
	c   *core
	t   *testing.T
	off credgate.Core
}

func (f *embeddedFix) Mode() string            { return ModeEmbedded }
func (f *embeddedFix) Now() time.Time          { return f.c.clk.now() }
func (f *embeddedFix) Advance(d time.Duration) { f.c.clk.add(d) }
func (f *embeddedFix) Lock(why string)         { f.c.lock(why) }
func (f *embeddedFix) Unlock()                 { f.c.unlock(f.t) }
func (f *embeddedFix) Push(key string, v any)  { f.c.push(f.t, key, v, false) }
func (f *embeddedFix) PushBudget(key string, v any) {
	f.c.push(f.t, key, v, true)
}

func (f *embeddedFix) Off() credgate.Core {
	if f.off == nil {
		c := newCore(f.t, "embedded-off", f.c.clk, false)
		f.off = c.srv.Core(&credgate.Claims{})
	}
	return f.off
}

// The methods that take the caller's claims: the core is built for them,
// as the server builds it for the claims a request carries.
func (f *embeddedFix) MintPass(cl credgate.Claims, req credgate.MintRequest, now time.Time) (credgate.PassClaims, string, error) {
	return f.c.srv.Core(&cl).MintPass(cl, req, now)
}

func (f *embeddedFix) RenewPass(cl credgate.Claims, tok string, now time.Time) (credgate.Renewal, error) {
	return f.c.srv.Core(&cl).RenewPass(cl, tok, now)
}

func (f *embeddedFix) Preflight(cl credgate.Claims, provider string) (string, string, int) {
	return f.c.srv.Core(&cl).Preflight(cl, provider)
}

func (f *embeddedFix) LeaseForMachine(ctx context.Context, cl credgate.Claims, rejected []credgate.UpstreamRejected) (credgate.MachineLease, error) {
	return f.c.srv.Core(&cl).LeaseForMachine(ctx, cl, rejected)
}

// Remote is the same core reached over HTTP: the core's server on an
// httptest listener, the hub's Remote client as a full-range caller.
func Remote(t *testing.T) credgate.Core {
	clk := &clock{t: base}
	c := newCore(t, "remote", clk, true)
	return &remoteFix{Remote: dial(t, c), c: c, t: t}
}

type remoteFix struct {
	*credgate.Remote
	c   *core
	t   *testing.T
	off credgate.Core
}

func (f *remoteFix) Mode() string            { return ModeRemote }
func (f *remoteFix) Now() time.Time          { return f.c.clk.now() }
func (f *remoteFix) Advance(d time.Duration) { f.c.clk.add(d) }
func (f *remoteFix) Lock(why string)         { f.c.lock(why) }
func (f *remoteFix) Unlock()                 { f.c.unlock(f.t) }
func (f *remoteFix) Push(key string, v any)  { f.c.push(f.t, key, v, false) }
func (f *remoteFix) PushBudget(key string, v any) {
	f.c.push(f.t, key, v, true)
}

func (f *remoteFix) Off() credgate.Core {
	if f.off == nil {
		f.off = dial(f.t, newCore(f.t, "remote-off", f.c.clk, false))
	}
	return f.off
}

// FullRange is the hub's subject range (§5.2).
var FullRange = []string{"p:*", "svc:*", "m:*", "org:*"}

func dial(t *testing.T, c *core) *credgate.Remote {
	t.Helper()
	ts := httptest.NewServer(c.srv)
	t.Cleanup(ts.Close)
	pub, priv, _ := ed25519.GenerateKey(nil)
	now := c.clk.now()
	if err := c.st.PutCredgateCaller(corestore.Caller{ID: "hub", Name: "hub", PublicKey: base64.StdEncoding.EncodeToString(pub),
		Scopes: credgate.AllScopes, Subjects: FullRange, Enabled: true}, now); err != nil {
		t.Fatal(err)
	}
	key, _, err := credgate.MintCallerKey(c.st, "hub", nil, now)
	if err != nil {
		t.Fatal(err)
	}
	rem, err := credgate.NewRemote(credgate.RemoteConfig{URL: ts.URL, Key: key, CallerID: "hub", SignKey: priv,
		Audience: coreID, Retries: -1, Now: c.clk.now, Logf: t.Logf})
	if err != nil {
		t.Fatal(err)
	}
	return rem
}
