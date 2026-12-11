package server

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate/corestore"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credvault"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// gwRoutes is the core's /v1/gw/ surface and the scopes that open each
// route, written out by hand: a route added to the server and not here — or
// here and gone from the server — reds TestDenyMatrix, so no route is ever
// served without passing through the deny table.
var gwRoutes = map[string]string{
	"/v1/gw/audit":                     "sources:admin",
	"/v1/gw/audit/write":               "sources:admin",
	"/v1/gw/binds/get":                 "pass:mint",
	"/v1/gw/binds/list":                "pass:mint",
	"/v1/gw/binds/set":                 "pass:mint",
	"/v1/gw/budgets/delete":            "budget:write",
	"/v1/gw/budgets/put":               "budget:write",
	"/v1/gw/budgets/keys":              "budget:write",
	"/v1/gw/policies/keys":             "policy:write",
	"/v1/gw/budgets/bump":              "budget:write",
	"/v1/gw/policies/bump":             "policy:write",
	"/v1/gw/budgets/floor":             "budget:write",
	"/v1/gw/policies/floor":            "policy:write",
	"/v1/gw/budgets/state":             "budget:read",
	"/v1/gw/capacity":                  "sources:admin",
	"/v1/gw/capacity/catalog":          "sources:admin",
	"/v1/gw/capacity/preview":          "sources:admin",
	"/v1/gw/capacity/set":              "sources:admin",
	"/v1/gw/events":                    "events:read",
	"/v1/gw/leases":                    "lease",
	"/v1/gw/leases/account":            "lease",
	"/v1/gw/leases/identified":         "lease",
	"/v1/gw/leases/probe":              "lease",
	"/v1/gw/ledger":                    "ledger:read",
	"/v1/gw/ledger/bedrock-spend":      "ledger:read",
	"/v1/gw/ledger/by-source":          "ledger:read",
	"/v1/gw/ledger/by-worker":          "ledger:read",
	"/v1/gw/ledger/for":                "ledger:read",
	"/v1/gw/ledger/last-at":            "ledger:read",
	"/v1/gw/ledger/person":             "ledger:read",
	"/v1/gw/ledger/priced":             "ledger:read",
	"/v1/gw/ledger/svc":                "ledger:read",
	"/v1/gw/logins/lift-reauth":        "sources:admin",
	"/v1/gw/logins/mark-reauth":        "sources:admin",
	"/v1/gw/logins/open":               "sources:admin",
	"/v1/gw/logins/refresh":            "sources:admin",
	"/v1/gw/logins/seal":               "sources:admin",
	"/v1/gw/logins/spend-state":        "sources:admin",
	"/v1/gw/logins":                    "sources:admin",
	"/v1/gw/logins/finish":             "sources:admin",
	"/v1/gw/logins/token":              "sources:admin",
	"/v1/gw/passes":                    "pass:mint pass:self",
	"/v1/gw/passes/endpoint":           "pass:mint",
	"/v1/gw/passes/forget":             "pass:mint",
	"/v1/gw/passes/inspect":            "pass:mint",
	"/v1/gw/passes/list":               "pass:mint",
	"/v1/gw/passes/live-endpoint":      "pass:mint",
	"/v1/gw/passes/on":                 "pass:mint pass:self",
	"/v1/gw/passes/parse":              "pass:mint pass:self",
	"/v1/gw/passes/preflight":          "pass:mint",
	"/v1/gw/passes/pub":                "pass:mint pass:self",
	"/v1/gw/passes/pub-prev":           "pass:mint pass:self",
	"/v1/gw/passes/renew":              "pass:mint",
	"/v1/gw/passes/revoke":             "pass:mint",
	"/v1/gw/passes/revoke-endpoint":    "pass:mint",
	"/v1/gw/passes/hold-stale":         "pass:mint",
	"/v1/gw/passes/sign":               "pass:mint",
	"/v1/gw/passes/signed-before":      "pass:mint",
	"/v1/gw/passes/verify":             "pass:mint pass:self",
	"/v1/gw/policies/delete":           "policy:write",
	"/v1/gw/policies/put":              "policy:write",
	"/v1/gw/readings/accept":           "usage:write",
	"/v1/gw/readings/limits":           "usage:write",
	"/v1/gw/readings/note-read":        "usage:write",
	"/v1/gw/readings/quota":            "usage:write",
	"/v1/gw/rekey":                     "sources:admin",
	"/v1/gw/relay-passes":              "relay",
	"/v1/gw/relay-passes/verify":       "relay",
	"/v1/gw/revocations":               "sources:admin",
	"/v1/gw/revocations/lift":          "sources:admin",
	"/v1/gw/revocations/list":          "sources:admin",
	"/v1/gw/revocations/one":           "sources:admin",
	"/v1/gw/select/affinity-bind":      "proxy",
	"/v1/gw/select/affinity-choice":    "proxy",
	"/v1/gw/select/at-limit":           "proxy",
	"/v1/gw/select/bind":               "proxy",
	"/v1/gw/select/by-headroom":        "proxy",
	"/v1/gw/select/codex-inputs":       "proxy",
	"/v1/gw/select/codex-quota":        "proxy",
	"/v1/gw/select/codex-quota-for":    "proxy",
	"/v1/gw/select/codex-select":       "proxy",
	"/v1/gw/select/dedup":              "proxy",
	"/v1/gw/select/fallback":           "proxy",
	"/v1/gw/select/filter":             "proxy",
	"/v1/gw/select/no-source-why":      "proxy",
	"/v1/gw/select/peak":               "proxy",
	"/v1/gw/select/rebind":             "proxy",
	"/v1/gw/select/resolve":            "proxy",
	"/v1/gw/select/sources":            "proxy",
	"/v1/gw/select/svc-yield":          "proxy",
	"/v1/gw/select/verdict":            "proxy",
	"/v1/gw/sources":                   "sources:admin",
	"/v1/gw/sources/account-uuid":      "proxy",
	"/v1/gw/sources/bedrock":           "sources:admin",
	"/v1/gw/sources/bedrock-key":       "lease",
	"/v1/gw/sources/bind-account-uuid": "sources:admin",
	"/v1/gw/sources/credential-id":     "proxy",
	"/v1/gw/sources/delete":            "sources:admin",
	"/v1/gw/sources/one":               "sources:admin",
	"/v1/gw/sources/plan-metadata":     "sources:admin",
	"/v1/gw/sources/plan-registration": "sources:admin",
	"/v1/gw/sources/plan-tier":         "sources:admin",
	"/v1/gw/sources/put":               "sources:admin",
	"/v1/gw/sources/put-checked":       "sources:admin",
	"/v1/gw/sources/quota":             "sources:admin",
	"/v1/gw/sources/reject-upstream":   "proxy",
	"/v1/gw/sources/set-class":         "sources:admin",
	"/v1/gw/sources/set-plan":          "sources:admin",
	"/v1/gw/sources/upstream-paused":   "proxy",
	"/v1/gw/state/can-refresh":         "sources:admin",
	"/v1/gw/state/locked":              "pass:mint pass:self",
	"/v1/gw/usage":                     "usage:write",
	"/v1/gw/usage/record":              "usage:write",
}

type syncBuf struct {
	mu sync.Mutex
	b  bytes.Buffer
}

func (s *syncBuf) logf(format string, args ...any) {
	s.mu.Lock()
	defer s.mu.Unlock()
	fmt.Fprintf(&s.b, format+"\n", args...)
}

// Write makes it a log.SetOutput target that -race reads safely.
func (s *syncBuf) Write(p []byte) (int, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.b.Write(p)
}

func (s *syncBuf) String() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.b.String()
}

type fakeRefresher struct{}

func (fakeRefresher) Refresh(_ context.Context, provider string, s credvault.Secret) (credvault.Access, credvault.Secret, error) {
	exp := time.Now().Add(time.Hour)
	return credvault.Access{AccessToken: "AT-" + s.RefreshToken, AccountID: s.AccountID, ExpiresAt: &exp}, s, nil
}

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

type rig struct {
	st    *store.Store
	vault *credvault.Vault
	srv   *Server
	ts    *httptest.Server
	path  string // the core's database file (a second replica opens its own)
	log   *syncBuf
	clk   *clock
}

const coreID = "core-test"

func newRig(t *testing.T) *rig {
	t.Helper()
	path := filepath.Join(t.TempDir(), "core.db")
	st, err := store.Open(path)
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
	_, sign, _ := ed25519.GenerateKey(nil)
	r := &rig{st: st, path: path, log: &syncBuf{}, clk: &clock{t: time.Now().UTC().Truncate(time.Second)}}
	r.vault = &credvault.Vault{Store: st, Sealer: sealer, Refresher: fakeRefresher{}, Now: r.clk.now}
	r.srv = New(Config{ID: coreID, Store: st, Vault: r.vault, SessionKey: make([]byte, 32), SignKey: sign,
		Logf: r.log.logf, Now: r.clk.now})
	r.ts = httptest.NewServer(r.srv)
	t.Cleanup(r.ts.Close)
	return r
}

type who struct {
	id   string
	key  string
	priv ed25519.PrivateKey
	pfx  string
}

func (r *rig) caller(t *testing.T, id string, scopes, subjects, sources []string) who {
	t.Helper()
	pub, priv, _ := ed25519.GenerateKey(nil)
	if err := r.st.PutCredgateCaller(corestore.Caller{ID: id, Name: id, PublicKey: base64.StdEncoding.EncodeToString(pub),
		Scopes: scopes, Subjects: subjects, Sources: sources, Enabled: true}, r.clk.now()); err != nil {
		t.Fatal(err)
	}
	key, k, err := credgate.MintCallerKey(r.st, id, nil, r.clk.now())
	if err != nil {
		t.Fatal(err)
	}
	return who{id: id, key: key, priv: priv, pfx: k.Prefix}
}

// req is one hand-built request; zero fields are filled the valid way.
type req struct {
	path     string
	key      string
	priv     ed25519.PrivateKey
	cl       credgate.Claims
	iat      int64
	exp      int64
	body     []byte
	token    string // a ready claims token (replay)
	noAuth   bool
	noClaims bool   // no claims header at all
	aud, iss string // claims signed for another audience / as another issuer
	jti      string // the claim's nonce as given
}

func (r *rig) sign(w who, q req) string {
	rt, _ := routeByPath(q.path)
	c := q.cl
	c.Iss, c.Aud, c.Act = w.id, coreID, rt.Act
	if q.aud != "" {
		c.Aud = q.aud
	}
	if q.iss != "" {
		c.Iss = q.iss
	}
	now := r.clk.now()
	c.Iat, c.Exp = now.Unix(), now.Add(time.Minute).Unix()
	if q.iat != 0 {
		c.Iat, c.Exp = q.iat, q.exp
	}
	c.JTI = fmt.Sprintf("j%d", time.Now().UnixNano())
	if q.jti != "" {
		c.JTI = q.jti
	}
	if q.body == nil {
		q.body = []byte(`{"args":[]}`)
	}
	c.BH = credgate.RequestHash(http.MethodPost, q.path, q.body)
	priv := w.priv
	if q.priv != nil {
		priv = q.priv
	}
	tok, _ := credgate.SignClaims(priv, c)
	return tok
}

func (r *rig) do(t *testing.T, w who, q req) (int, map[string]any) {
	t.Helper()
	if q.body == nil {
		q.body = []byte(`{"args":[]}`)
	}
	tok := q.token
	if tok == "" {
		tok = r.sign(w, q)
	}
	hr, _ := http.NewRequest(http.MethodPost, r.ts.URL+q.path, bytes.NewReader(q.body))
	if !q.noAuth {
		key := w.key
		if q.key != "" {
			key = q.key
		}
		hr.Header.Set("Authorization", "Bearer "+key)
	}
	if !q.noClaims {
		hr.Header.Set(credgate.ClaimsHeader, tok)
	}
	resp, err := http.DefaultClient.Do(hr)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	var m map[string]any
	_ = json.NewDecoder(resp.Body).Decode(&m)
	return resp.StatusCode, m
}

func routeByPath(p string) (credgate.Route, bool) {
	for _, r := range credgate.Routes() {
		if r.Path == p {
			return r, true
		}
	}
	return credgate.Route{}, false
}

// TestDenyMatrix: every /v1/gw/ route refuses each missing gate, and the
// hand-written table above is exactly what the server answers.
func TestDenyMatrix(t *testing.T) {
	r := newRig(t)
	// every path the server answers: a gw route (the table below), a proxy
	// callback (held to the proxy's key at the end), or one of the two open
	// ones — nothing slips past by its prefix
	open := map[string]bool{"/healthz": true, "/version": true}
	var served, proxied []string
	for _, p := range r.srv.Patterns() {
		switch {
		case open[p]:
		case strings.HasPrefix(p, "/v1/gw/"):
			served = append(served, p)
		default:
			proxied = append(proxied, p)
		}
	}
	// every file of the package, not only server.go (round 3, ④): a route
	// registered past handle anywhere would not be in Patterns
	srcs, err := filepath.Glob("*.go")
	if err != nil || len(srcs) == 0 {
		t.Fatal(srcs, err)
	}
	// ⑤b: any receiver's .Handle( / .HandleFunc( (a second mux, an alias of
	// s.mux, the default mux), and exactly one mux in the package
	handleRe := regexp.MustCompile(`\.Handle(Func)?\(`)
	handles, muxes := 0, 0
	for _, f := range srcs {
		if strings.HasSuffix(f, "_test.go") {
			continue
		}
		src, err := os.ReadFile(f)
		if err != nil {
			t.Fatal(err)
		}
		handles += len(handleRe.FindAllIndex(src, -1))
		muxes += strings.Count(string(src), "NewServeMux(")
	}
	if handles != 1 || muxes != 1 {
		t.Fatalf("%d registrations, %d muxes; a route is registered past handle (Patterns would not see it)", handles, muxes)
	}
	sort.Strings(served)
	var listed []string
	for p := range gwRoutes {
		listed = append(listed, p)
	}
	sort.Strings(listed)
	if strings.Join(served, "\n") != strings.Join(listed, "\n") {
		t.Fatalf("the deny table and the server disagree:\nserved %v\nlisted %v", served, listed)
	}
	for _, rt := range credgate.Routes() {
		if got := strings.Join(rt.Scopes, " "); gwRoutes[rt.Path] != got {
			t.Fatalf("%s: scopes %q, the table says %q", rt.Path, got, gwRoutes[rt.Path])
		}
	}

	full := r.caller(t, "full", credgate.AllScopes, []string{"p:*", "svc:*", "m:*", "org:*"}, nil)
	narrowSub := r.caller(t, "narrow-sub", credgate.AllScopes, []string{"p:gh:1"}, nil)
	revoked := r.caller(t, "revoked", credgate.AllScopes, []string{"p:*"}, nil)
	if ok, err := r.st.RevokeCredgateCallerKey(revoked.pfx, r.clk.now()); !ok || err != nil {
		t.Fatal(ok, err)
	}
	expiring := r.caller(t, "expiring", credgate.AllScopes, []string{"p:*"}, nil)
	exp := r.clk.now().Add(time.Second)
	expKey, _, err := credgate.MintCallerKey(r.st, "expiring", &exp, r.clk.now())
	if err != nil {
		t.Fatal(err)
	}
	expiring.key = expKey
	_, otherPriv, _ := ed25519.GenerateKey(nil)
	r.clk.add(2 * time.Second) // the expiring key ran out
	scoped := map[string]who{}
	for _, sc := range credgate.AllScopes {
		scoped[sc] = r.caller(t, "only-"+strings.ReplaceAll(sc, ":", "-"), []string{sc}, []string{"p:*"}, nil)
	}

	type deny struct {
		name   string
		w      who
		q      func(path string) req
		status int
		code   string
	}
	now := r.clk.now().Unix()
	for _, rt := range credgate.Routes() {
		path := rt.Path
		var notScope string
		for _, sc := range credgate.AllScopes {
			in := false
			for _, x := range rt.Scopes {
				in = in || x == sc
			}
			if !in {
				notScope = sc
				break
			}
		}
		cases := []deny{
			{"no key", full, func(p string) req { return req{path: p, noAuth: true} }, 401, credgate.KeyMissing},
			{"revoked key", revoked, func(p string) req { return req{path: p} }, 401, credgate.KeyRevoked},
			{"expired key", expiring, func(p string) req { return req{path: p} }, 401, credgate.KeyExpired},
			{"scope", scoped[notScope], func(p string) req { return req{path: p} }, 403, "scope"},
			{"bad signature", full, func(p string) req { return req{path: p, priv: otherPriv} }, 401, credgate.ClaimsSignature},
			{"expired claims", full, func(p string) req { return req{path: p, iat: now - 300, exp: now - 200} }, 401, credgate.ClaimsExpired},
			{"malformed claims", full, func(p string) req { return req{path: p, token: "-"} }, 401, credgate.ClaimsMalformed},
			{"no claims header", full, func(p string) req { return req{path: p, noClaims: true} }, 401, credgate.ClaimsMissing},
			{"another audience", full, func(p string) req { return req{path: p, aud: "another-core"} }, 401, credgate.ClaimsAudience},
			{"another issuer", full, func(p string) req { return req{path: p, iss: "narrow-sub"} }, 401, credgate.ClaimsIssuer},
			{"subject", narrowSub, func(p string) req { return req{path: p, cl: credgate.Claims{Sub: "gh:2"}} }, 403, credgate.ClaimsSubject},
		}
		for _, c := range cases {
			st, m := r.do(t, c.w, c.q(path))
			if st != c.status || m["code"] != c.code {
				t.Fatalf("%s · %s: %d %v; want %d %s", path, c.name, st, m, c.status, c.code)
			}
		}
		// replay: the same token twice — the first passes the gates
		q := req{path: path, body: []byte(`{"args":[]}`), cl: credgate.Claims{Sub: "gh:1"}}
		q.token = r.sign(full, q)
		if st, m := r.do(t, full, q); st == 401 || st == 403 {
			t.Fatalf("%s: a valid request was refused: %d %v", path, st, m)
		}
		if st, m := r.do(t, full, q); st != 401 || m["code"] != credgate.ClaimsReplay {
			t.Fatalf("%s · replay: %d %v", path, st, m)
		}
		// a claim lifted onto another body does not verify
		q2 := req{path: path, body: []byte(`{"args":[]}`)}
		q2.token = r.sign(full, q2)
		q2.body = []byte(`{"args":[1]}`)
		if st, m := r.do(t, full, q2); st != 401 || m["code"] != credgate.ClaimsBody {
			t.Fatalf("%s · another body: %d %v", path, st, m)
		}
	}
	// every other route (the proxy's four callbacks): a proxy-scope key with
	// signed claims or nothing (⑤a; the gates one by one: TestProxyCallbackGates)
	if len(proxied) != 4 {
		t.Fatalf("the proxy's callbacks are %v; a new one needs its row here", proxied)
	}
	for _, p := range proxied {
		// each refusal its own status and code, in the gates' order: the key
		// (401), the scope (403), the claims (401)
		for _, c := range []struct {
			name string
			w    who
			st   int
			code string
		}{
			{"no key", who{}, 401, "key_missing"},
			{"a malformed key", who{key: "fgk_bogus"}, 401, "key_malformed"},
			{"a revoked key", revoked, 401, "key_revoked"},
			{"a lease key", scoped[credgate.ScopeLease], 403, "scope"},
			{"the full range, no claims", full, 401, "claims_missing"},
			{"the proxy scope, no claims", scoped[credgate.ScopeProxy], 401, "claims_missing"},
		} {
			if st, m := r.proxyPost(t, c.w, p, map[string]any{}, false); st != c.st || m["code"] != c.code {
				t.Fatalf("%s · %s: %d %v; want %d %s", p, c.name, st, m, c.st, c.code)
			}
		}
		if st, m := r.proxyPost(t, scoped[credgate.ScopeLease], p, map[string]any{}, true); st != 403 || m["code"] != "scope" {
			t.Fatalf("%s from a lease key, signed: %d %v", p, st, m)
		}
	}
}

// TestClaimReplay (BREAK-IT credgate-claim-replay): one request lifted off the
// wire — key, claims and body — and sent again is refused and done once; the
// same claims on another route or over another body do not verify; no
// refusal echoes the key or the claims.
func TestClaimReplay(t *testing.T) {
	r := newRig(t)
	w := r.caller(t, "hub", credgate.AllScopes, hubSubjects, nil)
	path := "/v1/gw/usage/record"
	body := []byte(`{"args":[{"principal":"gh:1","provider":"claude","in":10,"out":5,"requests":1,"at":"2026-12-01T00:00:00Z"}]}`)
	tok := r.sign(w, req{path: path, body: body})
	rows := func() int {
		got, err := r.st.PoolUsageAfter(0, 0)
		if err != nil {
			t.Fatal(err)
		}
		return len(got)
	}
	if code, out := r.do(t, w, req{path: path, body: body, token: tok}); code != http.StatusOK || out["error"] != nil {
		t.Fatalf("first: %d %v", code, out)
	}
	if rows() != 1 {
		t.Fatalf("first: %d rows", rows())
	}
	code, out := r.do(t, w, req{path: path, body: body, token: tok})
	if code != http.StatusUnauthorized || out["code"] != credgate.ClaimsReplay {
		t.Fatalf("replay: %d %v", code, out)
	}
	if rows() != 1 {
		t.Fatalf("a replay was done: %d rows", rows())
	}
	// fresh claims for this body, carried to another route
	tok2 := r.sign(w, req{path: path, body: body})
	if code, out := r.do(t, w, req{path: "/v1/gw/ledger", body: body, token: tok2}); code != http.StatusUnauthorized {
		t.Fatalf("another route: %d %v", code, out)
	}
	// fresh claims, another body
	tok3 := r.sign(w, req{path: path, body: body})
	other := []byte(`{"args":[{"principal":"gh:1","provider":"claude","in":99999,"out":5,"requests":1,"at":"2026-12-01T00:00:00Z"}]}`)
	if code, out := r.do(t, w, req{path: path, body: other, token: tok3}); code != http.StatusUnauthorized || out["code"] != credgate.ClaimsBody {
		t.Fatalf("another body: %d %v", code, out)
	}
	if rows() != 1 {
		t.Fatalf("%d rows; want the one request", rows())
	}
	logs := r.log.String()
	for _, secret := range []string{w.key, tok, tok2, tok3} {
		if strings.Contains(logs, secret) {
			t.Fatal("a refusal's log carries the key or the claims")
		}
	}
}
