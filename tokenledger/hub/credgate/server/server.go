// Package server is the credential gateway core as its own process
// (docs/dev/CRED-GATEWAY.md §5, P1 ③c): `ccquota credgate serve`. It answers
// the remote core's wire (/v1/gw/…, credgate.Routes) and the central proxy's
// four callback routes (/v1/fleet/credproxy/{resolve,rebind,fallback,usage}),
// every one over the same in-process core the hub embeds — credgate.EmbedWith
// over the core's own store, with credgate.PushedHub for the facts the hub
// pushed instead of answering.
//
// Every /v1/gw/ route passes four gates, in order, and refuses on the first
// that fails: the caller key (Authorization: Bearer fgk_…), the route's scope,
// the signed claims (X-Credgate-Claims: issuer = the key's caller, audience =
// this core, the route's action, the request's hash, the time window) with
// every subject they name within the caller's record, and the replay cache.
// A key, a token or a claim never enters a log line, an error or an event.
//
// It listens on loopback by default; exposed past the machine it must sit
// behind TLS (the key and the claims are bearer material).
package server

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"math"
	"net"
	"net/http"
	"reflect"
	"runtime/debug"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate/corestore"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credvault"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/credproxy"
)

// Config is one core process.
type Config struct {
	// ID is this core instance: the audience every claim must name.
	ID    string
	Store *store.Store
	// Vault nil = the core is off: every route answers as an embedded core
	// with no vault (vault_off / session_cred_off).
	Vault *credvault.Vault

	SessionKey     []byte
	SessionKeyPrev []byte
	SignKey        ed25519.PrivateKey
	SignPubPrev    ed25519.PublicKey

	Version string
	// ReplayMax bounds one caller's live spent claims in the replay table
	// (credgate_seen; 0 = DefaultReplayMax): a caller filling its share is
	// refused alone, every other caller goes on (⑤b).
	ReplayMax int
	// KeyTryRate / KeyTryBurst / KeyTrySources: the unknown-key limiter
	// (keylimit.go; 0 = its default).
	KeyTryRate    float64
	KeyTryBurst   int
	KeyTrySources int
	// TLSForwarded: TLS ends in front of this core on another host
	// (--behind-tls on a listener that is not this computer's own): a
	// request is answered only when it comes from TrustedProxies and its
	// ProxyHeader (default X-Forwarded-Proto) says https (⑤b 第 6 条).
	TLSForwarded   bool
	TrustedProxies []*net.IPNet
	ProxyHeader    string
	// Logf is where the one line per request goes (log.Printf by default).
	Logf func(format string, args ...any)
	// Now is the clock (tests).
	Now func() time.Time
}

// Server is the core's HTTP face.
type Server struct {
	cfg  Config
	auth *credgate.KeyAuth
	keys *keyLimiter
	// keyDigests reads every key's digest (keylimit.go)
	keyDigests func() (map[string]string, error)
	replay     replayShares
	// seenCounts replaces the replay table's one count at start (tests)
	seenCounts func(now time.Time) (map[string]int, error)
	limits     credgate.LimitMemo
	passes     credgate.PassCache
	// deps is the storage every route's core reads, its errors' text kept
	// on the core (⑤b, scrub.go)
	deps  storeDeps
	locks lockWords
	mux   *http.ServeMux
	pats  []string
	// holds: the documents the hub said were refused past its window
	// (gw.HoldStale, CRED-GATEWAY §5.8 M1) — the passes they judge answer
	// credgate_stale at resolve and renew, revoked never
	holds credgate.StaleHolds
}

// DefaultReplayMax is one caller's share of the replay table: far above any
// caller's honest rate (a claim is kept ≤ 2×MaxClaimsTTL, so 100 000 is ~400
// requests a second, sustained), small enough that a flood stays a table
// the core prunes in one statement.
const DefaultReplayMax = 100_000

// Replay refusals beside credgate.ClaimsReplay: the caller's share of the
// replay table is full (429, that caller only), the table cannot be read
// (503: refused, never let through on a memory of its own).
const (
	ReplayFull        = "claims_replay_full"
	ReplayUnavailable = "replay_unavailable"
)

// jtiWord is whether a claim's nonce is base64url (hex included): what every
// signer of ours sends, and nothing a table key cannot hold.
func jtiWord(j string) bool {
	for i := 0; i < len(j); i++ {
		c := j[i]
		if !(c >= 'A' && c <= 'Z' || c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || c == '-' || c == '_') {
			return false
		}
	}
	return j != ""
}

// replayNS is a caller's namespace in credgate_seen.
func replayNS(caller string) string { return "jti:" + caller }

// replayShares counts each caller's live rows in the replay table, in
// memory (⑤b review): read from the table at the first spend and again after
// every prune (once a minute — every replica's rows, so the count never
// drifts from what another replica inserted or pruned); between two reads a
// spend reserves a row before its insert and gives it back when the insert
// spends nothing. A request asks the table one key at a time — a caller at
// its share is refused without a database statement. Between two prunes,
// several replicas on one database each add only their own inserts: a
// caller's share holds within the number of replicas × ReplayMax.
type replayShares struct {
	mu     sync.Mutex
	loaded bool
	n      map[string]int
}

// replayCounts reads the live rows of every caller's namespace (once).
func (s *Server) replayCounts(now time.Time) (map[string]int, error) {
	if s.seenCounts != nil {
		return s.seenCounts(now)
	}
	return s.cfg.Store.CredgateSeenCounts("jti:", now)
}

// reserve takes one row of ns's share: 0 when taken, else the refusal.
func (s *Server) reserve(ns string, max int, now time.Time) (int, string) {
	r := &s.replay
	r.mu.Lock()
	defer r.mu.Unlock()
	if !r.loaded {
		n, err := s.replayCounts(now)
		if err != nil {
			s.logRaw("replay table", err)
			return http.StatusServiceUnavailable, ReplayUnavailable
		}
		r.n, r.loaded = n, true
	}
	if r.n[ns] >= max {
		return http.StatusTooManyRequests, ReplayFull
	}
	r.n[ns]++
	return 0, ""
}

// release gives back a row reserve took and no insert used.
func (s *Server) release(ns string, n int) {
	r := &s.replay
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.n[ns] -= n; r.n[ns] <= 0 {
		delete(r.n, ns)
	}
}

// spend records cl's nonce in the core's own table (⑤b): 0 when fresh, else
// the refusal's status and code.
func (s *Server) spend(cl credgate.Claims, now time.Time) (int, string) {
	max := s.cfg.ReplayMax
	if max <= 0 {
		max = DefaultReplayMax
	}
	ns := replayNS(cl.Iss)
	if status, code := s.reserve(ns, max, now); status != 0 {
		return status, code
	}
	fresh, err := s.cfg.Store.SpendCredgateSeen(ns, cl.JTI, credgate.ReplayUntil(cl, now), now)
	if err != nil || !fresh {
		s.release(ns, 1)
	}
	switch {
	case err != nil:
		s.logRaw("replay table", err)
		return http.StatusServiceUnavailable, ReplayUnavailable
	case !fresh:
		return http.StatusUnauthorized, credgate.ClaimsReplay
	}
	return 0, ""
}

// Prune drops what the core no longer needs to remember (spent claims past
// their life, a pass's marks past its grace) and reads the callers' shares
// again: `credgate serve` runs it once a minute; nothing else does.
func (s *Server) Prune(now time.Time) (int, error) {
	gone, err := s.cfg.Store.PruneCredgateSeen(now)
	if err != nil {
		return 0, err
	}
	if _, err := s.cfg.Store.PruneCredgateTombstones(now.Add(-TombstoneMaxAge)); err != nil {
		s.logRaw("tombstones", err)
	}
	total := 0
	for _, n := range gone {
		total += n
	}
	// the shares read again from the table: what every replica inserted and
	// pruned (a read that fails keeps the count, less what this prune dropped)
	counts, err := s.replayCounts(now)
	r := &s.replay
	r.mu.Lock()
	defer r.mu.Unlock()
	if err == nil {
		r.n, r.loaded = counts, true
		return total, nil
	}
	s.logRaw("replay table count", err)
	if !r.loaded {
		return total, nil // nothing counted yet: the first spend reads the table
	}
	for ns, n := range gone {
		if r.n[ns] -= n; r.n[ns] <= 0 {
			delete(r.n, ns)
		}
	}
	return total, nil
}

// MaxBody bounds a request body.
const MaxBody = 4 << 20

// The central proxy's callback routes (unchanged paths, §5.4).
const (
	ProxyResolvePath  = "/v1/fleet/credproxy/resolve"
	ProxyRebindPath   = "/v1/fleet/credproxy/rebind"
	ProxyFallbackPath = "/v1/fleet/credproxy/fallback"
	ProxyUsagePath    = "/v1/fleet/credproxy/usage"
)

// New is a core server over cfg.
func New(cfg Config) *Server {
	if cfg.Logf == nil {
		cfg.Logf = log.Printf
	}
	if cfg.Now == nil {
		cfg.Now = time.Now
	}
	if cfg.ID == "" {
		cfg.ID = "credgate"
	}
	s := &Server{cfg: cfg, auth: &credgate.KeyAuth{Store: cfg.Store}, mux: http.NewServeMux(),
		keys: newKeyLimiter(cfg.KeyTryRate, cfg.KeyTryBurst, cfg.KeyTrySources)}
	if cfg.Store != nil {
		s.keyDigests = cfg.Store.CredgateCallerKeyDigests
		// the key digests at start: a key the database has opens on its
		// first request after a restart, whatever floods its address
		s.keys.refresh(cfg.Now(), false, s.keyDigests, cfg.Logf)
	}
	s.deps = &scrubbedStore{in: cfg.Store, s: s}
	if v := cfg.Vault; v != nil {
		// the vault reads the same storage and asks the token endpoint:
		// both answer it with their text kept here (⑤b)
		v.Store = s.deps
		if v.Refresher != nil {
			if _, done := v.Refresher.(scrubbedRefresher); !done {
				v.Refresher = scrubbedRefresher{in: v.Refresher, s: s}
			}
		}
	}
	for _, r := range credgate.Routes() {
		s.handle(r.Path, s.gw(r))
	}
	s.handle(ProxyResolvePath, s.proxy(s.proxyResolve))
	s.handle(ProxyRebindPath, s.proxy(s.proxyRebind))
	s.handle(ProxyFallbackPath, s.proxy(s.proxyFallback))
	s.handle(ProxyUsagePath, s.proxy(s.proxyUsage))
	s.handle("/healthz", http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		writeJSON(w, http.StatusOK, map[string]any{"ok": true})
	}))
	s.handle("/version", http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		// the core's id (every claim's audience) only to a key it knows (⑤b)
		ans := map[string]any{"version": s.cfg.Version}
		if ck, _, _ := s.keyCaller(r); ck != nil {
			ans["id"] = s.cfg.ID
			// what this core understands beyond the base wire (credgate.CoreCaps):
			// the hub asks before it sends claims an older core would refuse
			ans["caps"] = credgate.CoreCaps
		}
		writeJSON(w, http.StatusOK, ans)
	}))
	return s
}

func (s *Server) handle(p string, h http.Handler) {
	s.mux.Handle(p, h)
	s.pats = append(s.pats, p)
}

// Patterns is every path this server answers.
func (s *Server) Patterns() []string { return append([]string(nil), s.pats...) }

func (s *Server) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	if s.cfg.TLSForwarded && r.URL.Path != "/healthz" && !s.tlsForwarded(r) {
		s.refusal(w, r, "", http.StatusForbidden, TLSNotForwarded)
		return
	}
	s.mux.ServeHTTP(w, r)
}

// TLSNotForwarded (403): behind TLS on another host, a request that did not
// come from a trusted proxy saying https.
const TLSNotForwarded = "tls_not_forwarded"

// tlsForwarded is whether r came from a trusted proxy whose header says the
// request reached it over https.
func (s *Server) tlsForwarded(r *http.Request) bool {
	ip := net.ParseIP(sourceOf(r))
	if ip == nil {
		return false
	}
	trusted := false
	for _, n := range s.cfg.TrustedProxies {
		trusted = trusted || n.Contains(ip)
	}
	h := s.cfg.ProxyHeader
	if h == "" {
		h = "X-Forwarded-Proto"
	}
	vals := r.Header.Values(h)
	return trusted && len(vals) == 1 && strings.EqualFold(strings.TrimSpace(vals[0]), "https")
}

// coreFor is the in-process core for one request: the request's claims (nil
// for the proxy's routes) are what its Hub answers PrincipalForLease from.
func (s *Server) coreFor(cl *credgate.Claims) (credgate.Core, credgate.Hub) {
	st := s.deps
	pol := callerPolicies{PolicySource: credgate.TablePolicies(st), st: st}
	bud := credgate.TableBudgets(st)
	var core credgate.Core
	hub := credgate.PushedHub(credgate.PushedHubDeps{Store: st, Policies: pol, Budgets: bud,
		Limits: st, Claims: cl, Core: func() credgate.Core { return core }, KeyLive: s.keyLive, CallerBudget: s.callerBudget})
	core = credgate.EmbedWith(credgate.Deps{
		Vault: s.cfg.Vault, Store: st, Policies: pol, Budgets: bud, Hub: hub, Readings: st,
		Limits: &s.limits, Passes: &s.passes,
		SessionKey: s.cfg.SessionKey, SessionKeyPrev: s.cfg.SessionKeyPrev,
		SignKey: s.cfg.SignKey, SignPubPrev: s.cfg.SignPubPrev,
	})
	return core, hub
}

// Core is the in-process core one request's route calls, built for the
// claims cl (nil: the proxy's routes) — the embedded half of the shared suite
// (credgate/coretest): the same core, called without the wire.
func (s *Server) Core(cl *credgate.Claims) credgate.Core {
	core, _ := s.coreFor(cl)
	return core
}

// keyLive is why a service's self-minted pass no longer holds: its key is
// gone, revoked or ran out, or its caller is disabled.
func (s *Server) keyLive(principal, prefix string, now time.Time) string {
	id := strings.TrimPrefix(principal, "svc:")
	c, err := s.cfg.Store.CredgateCaller(id)
	if err != nil {
		return "the service " + principal + " is not a caller of this core"
	}
	if !c.Enabled {
		return "the service " + principal + " is disabled"
	}
	keys, err := s.cfg.Store.CredgateCallerKeys(id)
	if err != nil {
		return "its service key cannot be read"
	}
	for _, k := range keys {
		if k.Prefix == prefix {
			if k.Live(now) {
				return ""
			}
			return "its service key " + prefix + " was revoked or ran out"
		}
	}
	return "its service key " + prefix + " is gone"
}

// callerBudget is a service's own ceiling on its caller record (⑤a): nil
// when svc:<id> is no caller of this core or its record names none.
func (s *Server) callerBudget(principal string) (*credgate.BudgetDoc, error) {
	id, ok := strings.CutPrefix(principal, "svc:")
	if !ok || id == "" {
		return nil, nil
	}
	c, err := s.cfg.Store.CredgateCaller(id)
	if errors.Is(err, corestore.ErrNoCaller) {
		return nil, nil // not a caller of this core: no ceiling of its own
	}
	if err != nil {
		return nil, err
	}
	// a record whose id breaks the charset (written before `caller add`
	// checked it) is refused, never skipped (⑤a review)
	if err := credgate.ValidCallerID(c.ID); err != nil {
		return nil, err
	}
	return credgate.CallerBudgetDoc(*c)
}

// callerPolicies answers a service's tenant list from its caller record
// (§6.2) when the service is a pass:self caller; everything else is pushed.
type callerPolicies struct {
	credgate.PolicySource
	st credgate.Store
}

func (p callerPolicies) Policy(key string) (string, bool, error) {
	if name, ok := strings.CutPrefix(key, credgate.PolicyPersonNS+"svc:"); ok {
		// a pass:self service's allowance is its record's (§6.2): its
		// Sources, subscription IDs or "*"; a pushed document wins
		if body, ok, err := p.PolicySource.Policy(key); ok || err != nil {
			return body, ok, err
		}
		c, err := p.st.CredgateCaller(name)
		if err != nil || !credgate.HasScope(c, credgate.ScopePassSelf) {
			return "", false, nil
		}
		doc := credgate.PrincipalPolicy{Principal: "svc:" + name, User: credgate.Allow{Set: true, None: len(c.Sources) == 0}}
		for _, id := range c.Sources {
			if id == "*" {
				doc.User = credgate.Allow{Set: true, All: true}
				break
			}
			if doc.User.IDs == nil {
				doc.User.IDs = map[string]bool{}
			}
			doc.User.IDs[strings.ToLower(strings.TrimSpace(id))] = true
		}
		b, err := json.Marshal(doc)
		return string(b), err == nil, err
	}
	if name, ok := strings.CutPrefix(key, "fleet.svc."); ok {
		if name, ok := strings.CutSuffix(name, ".tenants"); ok {
			if c, err := p.st.CredgateCaller(name); err == nil && credgate.HasScope(c, credgate.ScopePassSelf) {
				return strings.Join(c.Tenants, ","), true, nil
			}
		}
	}
	return p.PolicySource.Policy(key)
}

// refusal is one gate's «no»: status, a code, never the material refused.
func (s *Server) refusal(w http.ResponseWriter, r *http.Request, caller string, status int, code string) {
	word := "unauthenticated"
	switch status {
	case http.StatusForbidden:
		word = "forbidden"
	case http.StatusTooManyRequests:
		word = "too_many_requests"
	case http.StatusServiceUnavailable:
		word = "unavailable"
	}
	s.cfg.Logf("credgate: %q %q %d %s caller=%q", r.Method, r.URL.Path, status, code, caller)
	writeJSON(w, status, map[string]string{"error": word, "code": code})
}

// oneLine is text from outside — a request's words, an error that may quote
// them — made one log line: control characters (a newline that would forge a
// line, a ref) escaped, printable text as it is (⑤b review).
func oneLine(text string) string {
	q := strconv.QuoteToGraphic(text)
	return q[1 : len(q)-1]
}

// logRaw is an error's own text, in the core's log only (item 2 puts a
// reference beside it).
func (s *Server) logRaw(what string, err error) {
	s.cfg.Logf("credgate: %s: %s", what, errLine(err))
}

func bearer(r *http.Request) string {
	h := r.Header.Get("Authorization")
	const prefix = "Bearer "
	if len(h) > len(prefix) && strings.EqualFold(h[:len(prefix)], prefix) {
		return h[len(prefix):]
	}
	return ""
}

// callerKey is what the key gate let through.
type callerKey struct {
	caller *corestore.Caller
	key    *corestore.CallerKey
}

// claimsGate is the gates after the key (keyGate, keylimit.go) and the body:
// the verified claims over this method, path and body, the subjects the
// caller may sign for, the replay table — or false, answered.
func (s *Server) claimsGate(w http.ResponseWriter, r *http.Request, rt credgate.Route, ck *callerKey, body []byte) (credgate.Claims, bool) {
	now := s.cfg.Now()
	caller := ck.caller
	cl, err := credgate.VerifyClaims(r.Header.Get(credgate.ClaimsHeader), credgate.ClaimsCheck{
		Pub: credgate.CallerPub(caller), Iss: caller.ID, Aud: s.cfg.ID, Act: rt.Act,
		BH: credgate.RequestHash(r.Method, r.URL.Path, body), Now: now})
	if err != nil {
		s.refusal(w, r, caller.ID, http.StatusUnauthorized, credgate.ClaimsCode(err))
		return credgate.Claims{}, false
	}
	if !jtiWord(cl.JTI) {
		// the nonce is a key of the replay table: base64url (or hex) only —
		// a NUL is a Postgres error on every request (⑤b review)
		s.refusal(w, r, caller.ID, http.StatusUnauthorized, credgate.ClaimsMalformed)
		return credgate.Claims{}, false
	}
	for _, sub := range credgate.ClaimsSubjects(cl) {
		if !credgate.MaySign(caller, sub) {
			s.refusal(w, r, caller.ID, http.StatusForbidden, credgate.ClaimsSubject)
			return credgate.Claims{}, false
		}
	}
	if !credgate.HasScope(caller, credgate.ScopePassMint) && credgate.HasScope(caller, credgate.ScopePassSelf) && cl.Sub == "" {
		s.refusal(w, r, caller.ID, http.StatusForbidden, credgate.ClaimsSubject)
		return credgate.Claims{}, false
	}
	if status, code := s.spend(cl, now); status != 0 {
		s.refusal(w, r, caller.ID, status, code)
		return credgate.Claims{}, false
	}
	return cl, true
}

func readBody(r *http.Request) ([]byte, error) {
	b, err := io.ReadAll(io.LimitReader(r.Body, MaxBody+1))
	if err != nil {
		return nil, err
	}
	if len(b) > MaxBody {
		return nil, errors.New("body too large")
	}
	return b, nil
}

// gw is one /v1/gw/ route.
func (s *Server) gw(rt credgate.Route) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			w.Header().Set("Allow", "POST")
			writeJSON(w, http.StatusMethodNotAllowed, map[string]string{"error": "POST {args: [...]}"})
			return
		}
		// key → body → claims (⑤b 第 5 条): no body is read for a request
		// whose key opens nothing
		ck, ok := s.keyGate(w, r, rt)
		if !ok {
			return
		}
		body, err := readBody(r)
		if err != nil {
			writeJSON(w, http.StatusRequestEntityTooLarge, map[string]string{"error": "invalid_argument", "code": "body"})
			return
		}
		cl, ok := s.claimsGate(w, r, rt, ck, body)
		if !ok {
			return
		}
		caller, key := ck.caller, ck.key
		var req credgate.WireRequest
		if len(body) > 0 {
			if err := json.Unmarshal(body, &req); err != nil {
				writeJSON(w, http.StatusBadRequest, map[string]string{"error": "invalid_argument", "code": "body"})
				return
			}
		}
		if code := refusalBefore(rt, caller, cl); code != "" {
			s.refusal(w, r, caller.ID, http.StatusForbidden, code)
			return
		}
		out, err := s.call(r.Context(), rt, caller, key, cl, req.Args)
		var pe *panicError
		if errors.As(err, &pe) {
			writeJSON(w, http.StatusInternalServerError, map[string]string{"error": Internal, "code": Internal,
				"message": credgate.InternalWord, "ref": pe.ref})
			return
		}
		var bad *badArgs
		if errors.As(err, &bad) {
			s.cfg.Logf("credgate: %q %q 400 caller=%q args: %s", r.Method, r.URL.Path, caller.ID, oneLine(bad.why))
			writeJSON(w, http.StatusBadRequest, map[string]string{"error": "invalid_argument", "code": "args"})
			return
		}
		ans := credgate.WireAnswer{Out: out, Error: credgate.EncodeError(err, s.keep)}
		code := ""
		if ans.Error != nil {
			code = ans.Error.Kind
			if ans.Error.Code != "" {
				code += ":" + ans.Error.Code
			}
		}
		s.cfg.Logf("credgate: %q %q 200 caller=%q %s", r.Method, r.URL.Path, caller.ID, oneLine(code))
		writeJSON(w, http.StatusOK, ans)
	})
}

type badArgs struct{ why string }

func (e *badArgs) Error() string { return "bad arguments: " + e.why }

// VaultOff is the refusal of a route that needs the vault on a core that has
// none (no CCQUOTA_FLEET_CRED_KEY): the code a hub route answers then.
const VaultOff = credgate.VaultOffCode

// vaultRoutes read the vault: with none, answered VaultOff before the call.
// Every Core method the embedded core hands straight to its vault (embed.go),
// and every one that reaches it further in (Peak's identity, MintRelayPass2's
// key) — the hub asks On() before any of them in process. The list is whole:
// TestVaultOffAnswered calls every route of a vault-less core and wants no
// panic (⑤b; ④ caught one with a recover instead).
var vaultRoutes = map[string]bool{"Locked": true, "Lease": true, "LeaseProbe": true, "LeaseIdentified": true,
	"CredentialID": true, "AccountUUID": true, "PlanMetadata": true, "PlanTier": true, "PlanRegistration": true,
	"BedrockKey": true, "UpstreamPaused": true, "Put": true, "BindAccountUUID": true, "SetPlan": true,
	"RejectUpstream": true, "SealNote": true, "OpenNote": true, "CanRefresh": true, "Refresh": true,
	"Peak": true, "MintRelayPass2": true}

// panicError is a route that panicked: answered 500 internal with ref.
type panicError struct{ ref string }

func (e *panicError) Error() string { return credgate.InternalWord + " (ref " + e.ref + ")" }

// panicked logs a route's panic and its stack under a new reference.
func (s *Server) panicked(route string, p any) error {
	ref := newRef()
	s.cfg.Logf("credgate: ref=%s %s panicked: %s\n%s", ref, route, oneLine(fmt.Sprint(p)), debug.Stack())
	return &panicError{ref: ref}
}

// vaultOff is the VaultOff refusal.
func vaultOff() error {
	return &credgate.Refusal{Status: http.StatusServiceUnavailable, Code: VaultOff,
		Message: "the credential vault is off on this core"}
}

// LockedWord is the lock's reason as a narrow caller reads it: a fixed word,
// never the KMS's error text.
const LockedWord = "the credential vault is locked"

// PassUnsignable refuses a SignPass whose claims are not the pass on record.
const PassUnsignable = "pass_unsignable"

// signable says why the core will not sign pc ("" = it will): a remote core
// signs only the pass it has a row for — the same person, session, machine and
// tenant, no provider the row lacks, no later expiry than the row's and none
// past the core's clock by more than PassTTL.
func (s *Server) signable(pc credgate.PassClaims) string {
	row, err := s.cfg.Store.SessionCredByID(pc.ID)
	if err != nil || row.ID == "" {
		return "no pass on record by that id"
	}
	now := s.cfg.Now()
	switch {
	case row.RevokedAt != nil:
		return "the pass on record is revoked"
	case row.PrincipalID != pc.Principal || row.WorkerID != pc.WorkerID || row.Machine != pc.Machine || row.Tenant != pc.Tenant:
		return "the claims are not the pass on record"
	case pc.Exp > row.ExpiresAt.Unix():
		return "the claims outlive the pass on record"
	case pc.Exp > now.Add(credgate.PassTTL).Unix() || pc.Iat > now.Add(time.Minute).Unix():
		return "the claims run past the core's clock"
	}
	for _, p := range pc.Providers {
		if !hasString(row.Providers, p) {
			return "the claims cover a provider the pass on record does not"
		}
	}
	return ""
}

var (
	ctxType    = reflect.TypeOf((*context.Context)(nil)).Elem()
	errType    = reflect.TypeOf((*error)(nil)).Elem()
	claimsType = reflect.TypeOf(credgate.Claims{})
	credType   = reflect.TypeOf(credgate.Credential{})
)

// call runs one route: a server-only route by name, a self pass for a
// pass:self caller, else the Core method by reflection — its context and its
// Claims supplied here (the verified claims ARE that argument), every other
// argument decoded in order.
func (s *Server) call(ctx context.Context, rt credgate.Route, caller *corestore.Caller, key *corestore.CallerKey, cl credgate.Claims, args []json.RawMessage) (out []json.RawMessage, err error) {
	// a panic is a bug: logged with its stack under a reference, answered
	// 500 internal (gw), never a dropped connection — and never read as
	// «the vault is off»: vaultRoutes answers that before the call (⑤b)
	defer func() {
		if p := recover(); p != nil {
			out, err = nil, s.panicked(rt.Name, p)
		}
	}()
	if h, ok := s.special(rt.Name); ok {
		return h(ctx, caller, key, cl, args)
	}
	// a caller that does not sign for people — short of the full range, or
	// without pass:mint (a borrowing core, a service): only its own sources,
	// its own pass, never a machine's lease
	narrow := !fullRange(caller) || !credgate.HasScope(caller, credgate.ScopePassMint)
	if narrow {
		switch rt.Name {
		case "Lease", "LeaseProbe", "LeaseIdentified":
			var owner, provider, account string
			if len(args) != 3 || decodeArgs(args, &owner, &provider, &account) != nil {
				return nil, &badArgs{"owner, provider, account"}
			}
			if !credgate.Lends(caller, owner, provider, account) {
				return nil, &credgate.Refusal{Status: http.StatusForbidden, Code: credgate.SourceNotLent,
					Message: "this caller's record does not lend that account"}
			}
		case "LeaseForMachine", "BedrockKey":
			return nil, &credgate.Refusal{Status: http.StatusForbidden, Code: "trusted_only",
				Message: "a machine's lease is the hub's to ask"}
		}
	}
	if s.cfg.Vault == nil && vaultRoutes[rt.Name] {
		// no vault on this core: the embedded methods would read a nil
		// vault (round 3, ④) — answer what a hub route answers then
		return nil, vaultOff()
	}
	core, hub := s.coreFor(&cl)
	if out, held, err := s.heldCall(core, rt.Name, args); held {
		return out, err
	}
	switch rt.Name {
	case "EvalBudgets":
		if fullRange(caller) {
			break // the hub: its documents name anyone (decided, §5.8)
		}
		// a narrow caller reads its own standing only (⑤a): every document
		// about svc:<its id> or a tenant on its record, every rule counting
		// that service's own ledger — on the core's clock
		var docs []credgate.BudgetDoc
		var asked time.Time
		if err := decodeArgs(args, &docs, &asked); err != nil {
			return nil, err
		}
		if why := ownBudgetDocs(caller, docs); why != "" {
			return nil, &credgate.Refusal{Status: http.StatusForbidden, Code: NotOwn, Message: why}
		}
		evs, err := core.EvalBudgets(docs, s.cfg.Now())
		return encodeOut(err, evs)
	case "Locked":
		// the lock's reason is the KMS's own text: a fixed word for every
		// caller, the hub too (round 3, ④; ⑤b) — the text in the core's log
		return encodeOut(nil, s.lockWord(core.Locked()))
	case "MintPass":
		if narrow {
			if !credgate.HasScope(caller, credgate.ScopePassSelf) {
				return nil, &credgate.Refusal{Status: http.StatusForbidden, Code: FullRangeOnly,
					Message: "only a pass:self caller mints a pass short of the full range: its own"}
			}
			var req credgate.MintRequest
			var asked time.Time // the caller's clock: the core mints on its own
			if err := decodeArgs(args, &req, &asked); err != nil {
				return nil, err
			}
			pc, tok, err := credgate.MintSelfPass(core, credgate.SelfPassRequest{Caller: *caller, KeyPrefix: key.Prefix,
				Tenant: cl.Tenant, MintRequest: req}, s.cfg.Now())
			return encodeOut(err, pc, tok)
		}
		// the core's clock and the core's longest life (③c security review,
		// item 3): the caller's now and TTL are not trusted
		var req credgate.MintRequest
		var asked time.Time
		if err := decodeArgs(args, &req, &asked); err != nil {
			return nil, err
		}
		if req.TTL <= 0 || req.TTL > credgate.PassTTL {
			req.TTL = credgate.PassTTL
		}
		pc, tok, err := core.MintPass(cl, req, s.cfg.Now())
		return encodeOut(err, pc, tok)
	case "LiveEndpointPasses":
		// the cutoff is the caller's «now» too (api/fleet_recycle.go asks
		// (kept, now, now)): moved onto the core's clock by the same step as
		// its now, so a pass the core issued since the caller's clock read is
		// counted (⑤b); embedded is unchanged
		var ep string
		var cutoff, asked time.Time
		if err := decodeArgs(args, &ep, &cutoff, &asked); err != nil {
			return nil, err
		}
		now := s.cfg.Now()
		n, err := core.LiveEndpointPasses(ep, cutoff.Add(now.Sub(asked)), now)
		return encodeOut(err, n)
	case "SignPass":
		var pc credgate.PassClaims
		if err := decodeArgs(args, &pc); err != nil {
			return nil, err
		}
		if why := s.signable(pc); why != "" {
			return nil, &credgate.Refusal{Status: http.StatusForbidden, Code: PassUnsignable, Message: why}
		}
		tok, err := core.SignPass(pc)
		return encodeOut(err, tok)
	case "RecordUsage":
		var u credgate.PoolUsage
		if err := decodeArgs(args, &u); err != nil {
			return nil, err
		}
		if u.OrgID == "" {
			// a document that cannot be read is an error, never «no organisation»
			p, err := credgate.PushedPrincipal(hub, u.Principal)
			if err != nil {
				return nil, err
			}
			if p != nil {
				u.OrgID = p.Org
			}
		}
		return encodeOut(core.RecordUsage(u))
	case "SealNote":
		var note json.RawMessage
		var principal, kind string
		if err := decodeArgs(args, &note, &principal, &kind); err != nil {
			return nil, err
		}
		blob, err := core.SealNote(note, principal, kind)
		return encodeOut(err, blob)
	case "OpenNote":
		var blob []byte
		var principal, kind string
		var skip json.RawMessage
		if err := decodeArgs(args, &blob, &skip, &principal, &kind); err != nil {
			return nil, err
		}
		var note json.RawMessage
		err := core.OpenNote(blob, &note, principal, kind)
		return encodeOut(err, note)
	case "BedrockFallback":
		var cr credgate.BedrockCaller
		var pc *credgate.PassClaims
		var model string
		var now time.Time
		if err := decodeArgs(args, &cr, &pc, &model, &now); err != nil {
			return nil, err
		}
		// round 2, item B: the switch, the cap, the profile and the trial
		// mark are the core's own pushed settings. Round 3 (④): the pass is
		// the token the proxy sent, verified here as the proxy's own
		// fallback route verifies it — provider, a revoked person or
		// machine, a service's key, on the core's clock; the claims the
		// caller sends are not read
		now = s.cfg.Now()
		if cr.Pass == "" {
			return encodeOut(nil, credproxy.Fallback{OK: false, Reason: "pass: the fallback carries no session pass"})
		}
		v, vc := core.VerifyPass(cr.Pass, "", credgate.Claude, false, now)
		if !v.Valid || vc == nil {
			return encodeOut(nil, credproxy.Fallback{OK: false, Reason: "pass: " + v.Reason})
		}
		if pc != nil && pc.ID != vc.ID {
			return encodeOut(nil, credproxy.Fallback{OK: false, Reason: "pass: the claims are not the pass"})
		}
		pc = vc
		cr, off, err := s.fallbackCaller(hub, pc)
		if err != nil {
			return nil, err
		}
		if off != "" {
			return encodeOut(nil, credproxy.Fallback{OK: false, Reason: off})
		}
		ans, err := core.BedrockFallback(cr, pc, model, now)
		return encodeOut(err, ans)
	}
	m := reflect.ValueOf(core).MethodByName(rt.Name)
	if !m.IsValid() {
		return nil, &badArgs{"no such method"}
	}
	mt := m.Type()
	ni := nowIndex(rt.Name, mt)
	in := make([]reflect.Value, 0, mt.NumIn())
	ai := 0
	for i := 0; i < mt.NumIn(); i++ {
		pt := mt.In(i)
		switch pt {
		case ctxType:
			in = append(in, reflect.ValueOf(ctx))
			continue
		case claimsType:
			in = append(in, reflect.ValueOf(cl))
			continue
		}
		if ai >= len(args) {
			return nil, &badArgs{"too few arguments"}
		}
		v := reflect.New(pt)
		if err := json.Unmarshal(args[ai], v.Interface()); err != nil {
			return nil, &badArgs{fmt.Sprintf("argument %d", ai)}
		}
		ai++
		if i == ni {
			v.Elem().Set(reflect.ValueOf(s.cfg.Now())) // the core's clock, never the caller's
		}
		s.rehydrate(v.Elem())
		in = append(in, v.Elem())
	}
	if ai != len(args) {
		return nil, &badArgs{"too many arguments"}
	}
	var res []reflect.Value
	if mt.IsVariadic() {
		res = m.CallSlice(in)
	} else {
		res = m.Call(in)
	}
	err = nil
	vals := make([]any, 0, len(res))
	for i, r := range res {
		if i == len(res)-1 && mt.Out(i) == errType {
			if !r.IsNil() {
				err = r.Interface().(error)
			}
			continue
		}
		vals = append(vals, r.Interface())
	}
	if resultsWithErr[rt.Name] {
		return encodeOutWithErr(err, vals...)
	}
	return encodeOut(err, vals...)
}

// rehydrate swaps a source the caller named for the core's own row: the
// sealed halves never cross the wire, and a caller never hands the core the
// ciphertext it decrypts.
func (s *Server) rehydrate(v reflect.Value) {
	one := func(c credgate.Credential) credgate.Credential {
		if row, err := s.cfg.Store.Credential(c.PrincipalID, c.Provider, c.Account); err == nil && row != nil {
			return *row
		}
		c.SecretSealed, c.AccessSealed = nil, nil
		return c
	}
	switch {
	case v.Type() == credType:
		v.Set(reflect.ValueOf(one(v.Interface().(credgate.Credential))))
	case v.Kind() == reflect.Pointer && v.Type().Elem() == credType && !v.IsNil():
		c := one(v.Elem().Interface().(credgate.Credential))
		v.Set(reflect.ValueOf(&c))
	case v.Kind() == reflect.Slice && v.Type().Elem() == credType:
		for i := 0; i < v.Len(); i++ {
			v.Index(i).Set(reflect.ValueOf(one(v.Index(i).Interface().(credgate.Credential))))
		}
	}
}

// failClosedBudget is the fallback's budget question on a remote core: the
// pushed documents; a read that fails refuses (as the hub's did).
func (s *Server) failClosedBudget(hub credgate.Hub, pc *credgate.PassClaims) func() (bool, error) {
	return func() (bool, error) {
		over, _, _, err := credgate.PushedBudget(hub, pc, s.cfg.Now())
		if err != nil {
			return true, err
		}
		return over, nil
	}
}

func decodeArgs(args []json.RawMessage, vs ...any) error {
	if len(args) != len(vs) {
		return &badArgs{fmt.Sprintf("%d arguments, want %d", len(args), len(vs))}
	}
	for i, v := range vs {
		if err := json.Unmarshal(args[i], v); err != nil {
			return &badArgs{fmt.Sprintf("argument %d", i)}
		}
	}
	return nil
}

// encodeOut is a method's results — none with an error (⑤b): what a caller
// reads beside a refusal is the refusal. Refresh alone hands its results back
// with its error (encodeOutWithErr), as the in-process method returns them
// (④: the secret it was given, which the vault stores again).
func encodeOut(err error, vals ...any) ([]json.RawMessage, error) {
	if err != nil {
		return nil, err
	}
	return encodeOutWithErr(nil, vals...)
}

// encodeOutWithErr is the results with the error too — Refresh's only. A
// value that does not encode is dropped, the error stands.
func encodeOutWithErr(err error, vals ...any) ([]json.RawMessage, error) {
	out := make([]json.RawMessage, 0, len(vals))
	for _, v := range vals {
		b, merr := json.Marshal(v)
		if merr != nil {
			if err != nil {
				return nil, err
			}
			return nil, merr
		}
		out = append(out, b)
	}
	return out, err
}

// resultsWithErr are the methods whose results travel beside their error.
var resultsWithErr = map[string]bool{"Refresh": true}

func writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(v)
}

// ---- the central proxy's four routes (paths and answers as the hub's)

// ProxyBodyMax bounds a proxy callback's body (the hub's routes read 64 KiB)
// — but resolve's, which carries a Codex session's continuation references
// (up to credproxy.MaxCodexReferences), takes credproxy.ResolveBodyMax.
const ProxyBodyMax = 64 << 10

// proxyBodyMax is the body bound of the proxy callback at path.
func proxyBodyMax(path string) int {
	if path == ProxyResolvePath {
		return credproxy.ResolveBodyMax
	}
	return ProxyBodyMax
}

// proxyRoute is a proxy callback as the gate reads it: scope proxy, action
// proxy, its own path.
func proxyRoute(path string) credgate.Route {
	return credgate.Route{Name: "proxy:" + path, Path: path, Scopes: []string{credgate.ScopeProxy}, Act: credgate.ActProxy}
}

// proxy admits the central proxy (§5.4, ⑤a): a narrow caller — scope proxy,
// no subjects needed — through the same four gates as every /v1/gw/ route:
// its key (CCQUOTA_FLEET_CREDPROXY_TOKEN), the scope, claims it signed over
// this method, path and body (CCQUOTA_CREDPROXY_CLAIMS_KEY), and the replay
// cache. What it reaches is what the session pass in the body names: the
// handlers below take the person, the session and the tenant from the
// verified pass, never from the body (docs/dev/CRED-GATEWAY.md §5.4).
func (s *Server) proxy(h func(w http.ResponseWriter, r *http.Request, caller *corestore.Caller)) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			writeJSON(w, http.StatusMethodNotAllowed, map[string]string{"error": "POST"})
			return
		}
		rt := proxyRoute(r.URL.Path)
		ck, ok := s.keyGate(w, r, rt)
		if !ok {
			return
		}
		max := proxyBodyMax(r.URL.Path)
		body, err := io.ReadAll(io.LimitReader(r.Body, int64(max)+1))
		if err != nil || len(body) > max {
			writeJSON(w, http.StatusRequestEntityTooLarge, map[string]string{"error": "invalid_argument", "code": "body"})
			return
		}
		if _, ok := s.claimsGate(w, r, rt, ck, body); !ok {
			return
		}
		r.Body = io.NopCloser(bytes.NewReader(body))
		defer func() {
			if p := recover(); p != nil {
				pe := s.panicked(rt.Name, p).(*panicError)
				writeJSON(w, http.StatusInternalServerError, map[string]string{"error": Internal, "code": Internal,
					"message": credgate.InternalWord, "ref": pe.ref})
			}
		}()
		h(w, r, ck.caller)
	})
}

func refuseJSON(w http.ResponseWriter, status int, code, msg string) {
	writeJSON(w, status, map[string]string{"error": code, "message": msg})
}

// core verdicts as the hub's credRefuse answered them; anything else is
// Internal — never the error's own text (⑤b)
func (s *Server) coreRefuse(w http.ResponseWriter, err error) {
	var rf *credgate.Refusal
	switch {
	case errors.As(err, &rf) && rf.Code != "":
		refuseJSON(w, rf.Status, rf.Code, rf.Message)
	case errors.As(err, &rf):
		writeJSON(w, rf.Status, map[string]string{"error": rf.Message})
	default:
		s.internal(w, err)
	}
}

// Internal is the code of an answer that is no verdict (500).
const Internal = "internal"

// internal answers 500 Internal with a fixed word and the reference of the
// core's log line that holds err's own text (⑤b).
func (s *Server) internal(w http.ResponseWriter, err error) {
	writeJSON(w, http.StatusInternalServerError, map[string]string{"error": Internal, "code": Internal,
		"message": credgate.InternalWord, "ref": s.keep(err)})
}

// ready is the shared preconditions: passes on, the vault on and unlocked.
func (s *Server) ready(w http.ResponseWriter, core credgate.Core) bool {
	if !core.PassOn() {
		refuseJSON(w, http.StatusServiceUnavailable, credgate.PassOff, "session passes are off on this core")
		return false
	}
	if !core.On() {
		refuseJSON(w, http.StatusServiceUnavailable, VaultOff, "the credential vault is off on this core")
		return false
	}
	if ls := core.Locked(); ls != nil {
		refuseJSON(w, http.StatusServiceUnavailable, "vault_locked", "the credential vault is locked")
		return false
	}
	return true
}

func hasString(list []string, v string) bool {
	for _, x := range list {
		if x == v {
			return true
		}
	}
	return false
}

func readJSON(r *http.Request, v any) error { return readJSONMax(r, v, 64<<10) }

// readJSONMax reads a JSON body of at most max bytes; a longer one is an
// error, never a truncated document.
func readJSONMax(r *http.Request, v any, max int) error {
	b, err := io.ReadAll(io.LimitReader(r.Body, int64(max)+1))
	if err != nil {
		return err
	}
	if len(b) > max {
		return errBodyTooLarge
	}
	if strings.TrimSpace(string(b)) == "" {
		return nil
	}
	return json.Unmarshal(b, v)
}

var errBodyTooLarge = errors.New("body too large")

func (s *Server) proxyResolve(w http.ResponseWriter, r *http.Request, _ *corestore.Caller) {
	var req credproxy.ResolveRequest
	if err := readJSONMax(r, &req, credproxy.ResolveBodyMax); err != nil || req.Cred == "" || !hasString(credgate.PassProviders, req.Provider) {
		refuseJSON(w, http.StatusBadRequest, "invalid_argument",
			"body must be {\"cred\": \"fcp-h1.…|fcp-h2.…\", \"provider\": \"claude|codex|deepseek\"}")
		return
	}
	if req.Rejected != nil && (req.Provider != credgate.Codex || !req.Rejected.Valid()) {
		refuseJSON(w, http.StatusBadRequest, "invalid_argument", "invalid upstream access rejection")
		return
	}
	core, _ := s.coreFor(nil)
	if !s.ready(w, core) {
		return
	}
	if held, ok := s.heldResolve(core, req, s.cfg.Now()); ok {
		writeJSON(w, http.StatusOK, held)
		return
	}
	out, err := core.Resolve(r.Context(), req, s.cfg.Now())
	if err != nil {
		s.coreRefuse(w, err)
		return
	}
	if out.Valid {
		s.markResolved(req.Cred, req.Provider, out.Owner, out.Account)
	}
	writeJSON(w, http.StatusOK, out)
}

func (s *Server) proxyRebind(w http.ResponseWriter, r *http.Request, _ *corestore.Caller) {
	var req credgate.RebindRequest
	if err := readJSON(r, &req); err != nil || req.Cred == "" || req.Account == "" || !hasString(credgate.PassProviders, req.Provider) {
		refuseJSON(w, http.StatusBadRequest, "invalid_argument",
			"body must be {\"cred\": \"fcp-h1.…\", \"provider\": \"claude|codex\", \"account\": \"…\"}")
		return
	}
	core, _ := s.coreFor(nil)
	if !s.ready(w, core) {
		return
	}
	if held, ok := s.heldResolve(core, credproxy.ResolveRequest{Cred: req.Cred, Provider: req.Provider}, s.cfg.Now()); ok {
		// held (L3 of #5896's second review): nothing marked, nothing moved
		writeJSON(w, http.StatusOK, credgate.CredProxyRebind{CredProxyResolve: held})
		return
	}
	// ⑤b 第 4 条: the account a 429 is reported on must be the one this
	// pass's session is bound to now — before the shared Rebind marks it at
	// its limit (resolve.go marks first; that order is the embedded core's
	// and stays). A pass that does not verify here is answered here, as
	// Rebind answers it — never handed on unchecked (⑤b review: a second
	// verify that passes after a passing error would mark without this check)
	v, c := core.VerifyPass(req.Cred, "", req.Provider, false, s.cfg.Now())
	if !v.Valid || c == nil {
		writeJSON(w, http.StatusOK, credgate.CredProxyRebind{CredProxyResolve: credgate.CredProxyResolve{Valid: false, Reason: v.Reason,
			ID: v.ID, Principal: v.Principal, WorkerID: v.WorkerID, Machine: v.Machine, Exp: v.Exp, Provider: req.Provider}})
		return
	}
	owner := req.Owner
	if owner == "" {
		owner = c.Principal
	}
	b, err := s.deps.SessionBindFor(c.WorkerID, req.Provider)
	if err != nil && !errors.Is(err, store.ErrNoSessionBind) {
		s.internal(w, err)
		return
	}
	if err != nil || b.Owner != owner || b.Account != req.Account {
		refuseJSON(w, http.StatusConflict, RebindNotBound, "the session is not bound to the account the 429 is reported on")
		return
	}
	out, err := core.Rebind(r.Context(), req, s.cfg.Now())
	if err != nil {
		s.coreRefuse(w, err)
		return
	}
	if out.Valid {
		s.markResolved(req.Cred, req.Provider, out.Owner, out.Account)
	}
	writeJSON(w, http.StatusOK, out)
}

// RebindNotBound (409) is a rebind naming an account the pass's session is
// not bound to (⑤b 第 4 条): nothing marked, nothing moved.
const RebindNotBound = "rebind_not_bound"

// The Bedrock fallback's settings, pushed verbatim (§8 #10).
const (
	bedrockOnKey      = "fleet.fallback.bedrock"
	bedrockCapKey     = "fleet.fallback.bedrock.cap_usd"
	bedrockProfileKey = "fleet.fallback.bedrock.profile"
	bedrockCapDefault = 200.0
)

// FallbackNoPerson is the fallback's «no» for a person the hub never pushed
// a document for (⑤b).
const FallbackNoPerson = "person: no pushed document for this person"

// fallbackCaller is the Bedrock fallback's terms for pc's person, all from
// what the core holds: the switch, the cap and the profile pushed verbatim
// (§8 #10), the trial mark from the person's pushed document, the budget the
// pushed documents (read failing → refused). off is why there is none.
func (s *Server) fallbackCaller(hub credgate.Hub, pc *credgate.PassClaims) (cr credgate.BedrockCaller, off string, err error) {
	pol := credgate.TablePolicies(credgate.StoreOf(s.cfg.Store))
	if on, _, _ := pol.Policy(bedrockOnKey); on != "on" {
		return cr, "off", nil
	}
	cr = credgate.BedrockCaller{On: true, CapUSD: bedrockCapDefault, Profile: credproxy.BedrockProfileGlobal}
	if v, ok, _ := pol.Policy(bedrockCapKey); ok {
		if f, err := strconv.ParseFloat(strings.TrimSpace(v), 64); err == nil && f >= 0 {
			cr.CapUSD = f
		}
	}
	if v, ok, _ := pol.Policy(bedrockProfileKey); ok && (v == credproxy.BedrockProfileGlobal || v == credproxy.BedrockProfileGeo) {
		cr.Profile = v
	}
	p, err := credgate.PushedPrincipal(hub, pc.Principal)
	if err != nil {
		return cr, "", err
	}
	if p == nil {
		// no pushed document: the core cannot tell a trial from a member,
		// and the fallback is the pool's money — refused (⑤b)
		return cr, FallbackNoPerson, nil
	}
	cr.Trial = p.Trial
	cr.Budget = s.failClosedBudget(hub, pc)
	return cr, "", nil
}

func (s *Server) proxyFallback(w http.ResponseWriter, r *http.Request, _ *corestore.Caller) {
	var req struct {
		Cred     string `json:"cred"`
		Provider string `json:"provider"`
		Model    string `json:"model"`
	}
	if err := readJSON(r, &req); err != nil || req.Cred == "" || !hasString(credgate.PassProviders, req.Provider) {
		refuseJSON(w, http.StatusBadRequest, "invalid_argument", "body must be {\"cred\": \"fcp-h1.…\", \"provider\": \"claude\", \"model\": \"…\"}")
		return
	}
	no := func(reason string) { writeJSON(w, http.StatusOK, credproxy.Fallback{OK: false, Reason: reason}) }
	if req.Provider != credgate.Claude {
		no("provider")
		return
	}
	core, hub := s.coreFor(nil)
	pol := credgate.TablePolicies(credgate.StoreOf(s.cfg.Store))
	if on, _, _ := pol.Policy(bedrockOnKey); on != "on" {
		no("off")
		return
	}
	if !core.PassOn() {
		no("pass: session passes are off on this core")
		return
	}
	if !core.On() || core.Locked() != nil {
		s.ready(w, core)
		return
	}
	now := s.cfg.Now()
	if _, ok := s.heldPass(core, req.Cred, req.Provider, now); ok {
		writeJSON(w, http.StatusOK, heldFallback()) // L3 of #5896's second review
		return
	}
	v, c := core.VerifyPass(req.Cred, "", req.Provider, false, now)
	if !v.Valid || c == nil {
		no("pass: " + v.Reason)
		return
	}
	cr, off, err := s.fallbackCaller(hub, c)
	if err != nil {
		s.internal(w, err)
		return
	}
	if off != "" {
		no(off)
		return
	}
	ans, err := core.BedrockFallback(cr, c, req.Model, now)
	if err != nil {
		s.internal(w, err)
		return
	}
	if ans.OK {
		s.markPass(c.ID, c.Exp, bedrockMark(ans.Account))
	}
	writeJSON(w, http.StatusOK, ans)
}

// UsageAnswer is the core's answer to a usage report: where the pass's person
// stands (the proxy reads over).
type UsageAnswer struct {
	Principal string `json:"principal,omitempty"`
	Over      bool   `json:"over"`
	Error     string `json:"error,omitempty"`
	Message   string `json:"message,omitempty"`
}

func (s *Server) proxyUsage(w http.ResponseWriter, r *http.Request, _ *corestore.Caller) {
	var rep struct {
		Cred       string `json:"cred"`
		Principal  string `json:"principal"`
		WorkerID   string `json:"worker_id"`
		Provider   string `json:"provider"`
		Owner      string `json:"owner"`
		Account    string `json:"account"`
		Model      string `json:"model"`
		In         int64  `json:"in"`
		CacheWrite int64  `json:"cache_write"`
		CacheRead  int64  `json:"cache_read"`
		Out        int64  `json:"out"`
		Source     string `json:"source"`
	}
	if err := readJSON(r, &rep); err != nil || !hasString(credgate.PassProviders, rep.Provider) ||
		!(rep.Source == "" || rep.Source == corestore.SourceSubscription || rep.Source == credgate.UsageSourceBedrock) {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "body must be {cred, provider, in, cache_write, cache_read, out, source?, …}"})
		return
	}
	for _, n := range []int64{rep.In, rep.CacheWrite, rep.CacheRead, rep.Out} {
		if n < 0 || n > UsageFieldMax {
			refuseJSON(w, http.StatusBadRequest, UsageOutOfRange, "a token count is out of range")
			return
		}
	}
	for _, word := range []string{rep.Principal, rep.WorkerID, rep.Owner, rep.Account, rep.Model} {
		if len(word) > UsageWordMax {
			refuseJSON(w, http.StatusBadRequest, UsageOutOfRange, "a field of the report is too long")
			return
		}
	}
	if rep.Cred == "" {
		refuseJSON(w, http.StatusForbidden, "pool_usage_refused", "a usage report carries the session pass it rode on")
		return
	}
	core, hub := s.coreFor(nil)
	now := s.cfg.Now()
	v, c := core.VerifyPass(rep.Cred, "", rep.Provider, false, now)
	expired := c != nil && v.Reason == "expired"
	switch {
	// a standing pass whose provider was closed since: its usage is still filed
	case c == nil || !(v.Valid || v.Revoked || expired || credgate.ProviderClosed(v.Reason)):
		refuseJSON(w, http.StatusForbidden, "pool_usage_refused", "session pass refused: "+v.Reason)
		return
	case expired && now.After(time.Unix(c.Exp, 0).Add(UsageGrace)):
		refuseJSON(w, http.StatusForbidden, UsagePassExpired, "the session pass expired longer ago than a request can run")
		return
	case rep.Principal != "" && rep.Principal != c.Principal:
		refuseJSON(w, http.StatusForbidden, "pool_usage_refused", "the report names another principal than its pass")
		return
	case rep.WorkerID != "" && rep.WorkerID != c.WorkerID:
		refuseJSON(w, http.StatusForbidden, "pool_usage_refused", "the report names another session than its pass")
		return
	}
	// revoked: like an expiry — a request already running when its pass (or
	// its person / machine) was revoked is still filed within UsageGrace of
	// the revocation, on the core's clock; the embedded hub files it too
	// (api/fleet_person_budget.go). What bounds an old pass is the grace, the
	// account its session was bound or resolved to and each count's cap.
	revokedAt, revoked, err := s.passRevokedAt(c.ID, now)
	if err != nil {
		s.internal(w, err)
		return
	}
	past := revoked && now.After(revokedAt.Add(UsageGrace))
	if v.Revoked && !revoked {
		// revoked where no row says when: from the first time the core saw it
		if past, err = s.revokedPastGrace(c, now); err != nil {
			s.internal(w, err)
			return
		}
	}
	if past {
		refuseJSON(w, http.StatusForbidden, UsagePassRevoked, "the session pass was revoked longer ago than a request can run")
		return
	}
	if rep.Source == credgate.UsageSourceBedrock {
		ok, err := s.seenMark(c.ID, bedrockMark(rep.Account), legacyBedrockMark(rep.Account), now)
		if err != nil {
			s.internal(w, err)
			return
		}
		if !ok || rep.Owner != credgate.PoolPrincipal {
			refuseJSON(w, http.StatusForbidden, UsageNotFallback, "this session pass was not granted the Bedrock fallback on that account")
			return
		}
	} else {
		owner := rep.Owner
		if owner == "" {
			owner = c.Principal
		}
		ok := false
		if rep.Account != "" {
			var err error
			if ok, err = s.usageBound(c, rep.Provider, owner, rep.Account, now); err != nil {
				s.internal(w, err)
				return
			}
		}
		if !ok {
			refuseJSON(w, http.StatusForbidden, UsageAccountNotBound, "the report names an account this session pass was never bound to")
			return
		}
	}
	u := credgate.PoolUsage{Principal: c.Principal, WorkerID: c.WorkerID, Account: rep.Account, Provider: rep.Provider,
		Model: rep.Model, In: rep.In, CacheWrite: rep.CacheWrite, CacheRead: rep.CacheRead, Out: rep.Out, Requests: 1, At: now,
		Source: rep.Source, Tenant: c.Tenant}
	if rep.Owner != "" && rep.Owner != c.Principal {
		u.Account = rep.Owner + "/" + rep.Account
	}
	if p, err := credgate.PushedPrincipal(hub, c.Principal); err != nil {
		s.internal(w, fmt.Errorf("usage report: the principal's pushed policy: %w", err))
		return
	} else if p != nil {
		u.OrgID = p.Org
	}
	if err := core.RecordUsage(u); err != nil {
		s.internal(w, err)
		return
	}
	over, code, msg, err := credgate.PushedBudget(hub, c, now)
	if err != nil {
		s.internal(w, err)
		return
	}
	writeJSON(w, http.StatusOK, UsageAnswer{Principal: c.Principal, Over: over, Error: code, Message: msg})
}

// ---- server-only routes

type specialFn func(ctx context.Context, caller *corestore.Caller, key *corestore.CallerKey, cl credgate.Claims, args []json.RawMessage) ([]json.RawMessage, error)

// PushDoc is a pushed document as policies/put and budgets/put take it: its
// body is the text the core reads back (a JSON document, or a setting's raw
// value pushed verbatim).
type PushDoc struct {
	Key     string `json:"key"`
	Body    string `json:"body"`
	Version int64  `json:"version"`
}

// bodySHA is a document body's sha256, hex (credgate.DocBump.SHA).
func bodySHA(body string) string {
	sum := sha256.Sum256([]byte(body))
	return hex.EncodeToString(sum[:])
}

// MaxVersionAhead is how far past the core's clock (in UnixMicro, the hub's
// version unit) a pushed document's version may run.
const MaxVersionAhead = time.Hour

// EventsMaxAge is how long the outbox keeps an event its caller may not
// have pulled yet.
const EventsMaxAge = 7 * 24 * time.Hour

// TombstoneMaxAge is how long a dropped document's tombstone is kept (Prune).
// It only has to outlive a push that read before the drop: a pass and an
// ensure run on 5 s clocks and a hub reads again past a stale answer, so
// nothing still in the air after a week can be the read the tombstone keeps
// out. A push older than that — none exists — would bring the document back
// until the next pass dropped it again.
const TombstoneMaxAge = 7 * 24 * time.Hour

func (s *Server) special(name string) (specialFn, bool) {
	st := s.cfg.Store
	forget := func() { core, _ := s.coreFor(nil); core.ForgetPass("") }
	put := func(half string, store func(corestore.Doc) (bool, error)) specialFn {
		return func(_ context.Context, _ *corestore.Caller, _ *corestore.CallerKey, _ credgate.Claims, args []json.RawMessage) ([]json.RawMessage, error) {
			var d PushDoc
			if err := decodeArgs(args, &d); err != nil {
				return nil, err
			}
			if d.Key == "" || d.Body == "" || d.Version <= 0 || len(d.Key) > 512 {
				// an empty body is a dropped document's mark, never a put: a
				// verdict on the document (400 args), not a core that is not
				// well (L5 of #5896's second review)
				return nil, &badArgs{"a document is {key, body, version > 0}"}
			}
			if d.Version > s.cfg.Now().Add(MaxVersionAhead).UnixMicro() {
				// a version past the core's clock would lock the key: no later
				// push could ever be newer (③c security review, item 2)
				return nil, &badArgs{"a document's version is past the core's clock"}
			}
			applied, err := store(corestore.Doc{Key: d.Key, Body: d.Body, Version: d.Version, UpdatedAt: s.cfg.Now()})
			if err != nil {
				return nil, err
			}
			if applied {
				s.holds.Drop(half + " " + d.Key) // the core takes it: the hold on it goes
				forget()
			}
			return encodeOut(nil, applied)
		}
	}
	// floor: a document table's floor (SetCredgateDocFloor) — a push or a
	// drop below it is stale from then on
	floor := func(table string) specialFn {
		return func(_ context.Context, _ *corestore.Caller, _ *corestore.CallerKey, _ credgate.Claims, args []json.RawMessage) ([]json.RawMessage, error) {
			var version int64
			if err := decodeArgs(args, &version); err != nil {
				return nil, err
			}
			if version < 0 {
				return nil, &badArgs{"a floor is a version > 0, or 0 to read it"}
			}
			if version == 0 {
				// a read: the floor as it is, nothing written (#5918 second
				// review G-a)
				f, err := st.CredgateDocFloor(table)
				if err != nil {
					return nil, err
				}
				return encodeOut(nil, f)
			}
			if version > s.cfg.Now().Add(MaxVersionAhead).UnixMicro() {
				return nil, &badArgs{"a floor past the core's clock"} // it would lock the table
			}
			// never far above what the table holds (M-F1): the hub's version
			// is a counter, not a clock — a floor at «now» would keep every
			// push out until the hub's counter got there
			top, err := st.CredgateDocTop(table)
			if err != nil {
				return nil, err
			}
			lim := top + credgate.FloorAhead
			if top > math.MaxInt64-credgate.FloorAhead {
				lim = math.MaxInt64 // never wraps negative (#5918 review 3)
			}
			if version > lim {
				version = lim
			}
			now, err := st.SetCredgateDocFloor(table, version)
			if err != nil {
				return nil, err
			}
			return encodeOut(nil, now)
		}
	}
	del := func(half, table string, get func(string) (*corestore.Doc, error), rm func(string, int64) (bool, error)) specialFn {
		return func(_ context.Context, _ *corestore.Caller, _ *corestore.CallerKey, _ credgate.Claims, args []json.RawMessage) ([]json.RawMessage, error) {
			var key string
			var version int64
			if err := decodeArgs(args, &key, &version); err != nil {
				return nil, err
			}
			if version > s.cfg.Now().Add(MaxVersionAhead).UnixMicro() {
				// as a push: a tombstone past the clock would lock the key,
				// and lift the table's highest version a floor is held near
				// (#5918 review 3)
				return nil, &badArgs{"a document's version is past the core's clock"}
			}
			cur, err := get(key)
			if err != nil {
				return nil, err
			}
			if cur == nil {
				return encodeOut(nil, false)
			}
			if cur.Version >= version { // an equal version is not newer: the pusher skips it too
				return nil, corestore.ErrStaleDoc
			}
			gone, err := rm(key, version) // its tombstone keeps an older push out
			if err != nil {
				return nil, err
			}
			if !gone {
				f, err := st.CredgateDocFloor(table)
				if err != nil {
					return nil, err // never «dropped» on a floor it could not read (#5916 review L-4)
				}
				if version < f {
					return nil, corestore.ErrStaleDoc // read before the table's floor
				}
			}
			s.holds.Drop(half + " " + key)
			forget()
			return encodeOut(nil, gone)
		}
	}
	// bump: the same text at a newer version (credgate.DocBump), as a
	// compare-and-set on the text and version read (BumpCredgateDoc): a push
	// that landed in between is never overwritten — the answer is then
	// BumpNewer or BumpOther, as for one that landed before. No hold dropped,
	// nothing forgotten: the text it moves is the text it read. The request's
	// context is looked at before each document.
	bump := func(table string, get func(string) (*corestore.Doc, error)) specialFn {
		return func(ctx context.Context, _ *corestore.Caller, _ *corestore.CallerKey, _ credgate.Claims, args []json.RawMessage) ([]json.RawMessage, error) {
			var docs []credgate.DocBump
			if err := decodeArgs(args, &docs); err != nil {
				return nil, err
			}
			if len(docs) > credgate.StampsMaxKeys {
				return nil, &badArgs{fmt.Sprintf("%d documents, at most %d", len(docs), credgate.StampsMaxKeys)}
			}
			limit := s.cfg.Now().Add(MaxVersionAhead).UnixMicro()
			for _, d := range docs {
				if d.Key == "" || len(d.Key) > 512 || d.SHA == "" || d.Version <= 0 {
					return nil, &badArgs{"a bump is {key, sha, version > 0}"}
				}
				if d.Version > limit {
					return nil, &badArgs{"a document's version is past the core's clock"}
				}
			}
			// word: what the core holds under a key, against a bump to v of
			// the text sha. The same text at v or later is as raised; another
			// text is newer only ABOVE v — at v itself it may be a push read
			// at the same version after a write's commit (#5916 review
			// M-F3: the hub bumps to the version before its read, and a
			// late write at that version is not newer than the hub's read)
			word := func(cur *corestore.Doc, sha string, v int64) int {
				if cur == nil {
					return credgate.BumpOther // none, or its tombstone: the hub pushes
				}
				same := bodySHA(cur.Body) == sha
				switch {
				case same && cur.Version >= v:
					return credgate.BumpRaised
				case !same && cur.Version > v:
					return credgate.BumpNewer
				}
				return credgate.BumpOther
			}
			out := make(map[string]int, len(docs))
			for _, d := range docs {
				if err := ctx.Err(); err != nil {
					return nil, err
				}
				cur, err := get(d.Key)
				if err != nil {
					return nil, err
				}
				if cur == nil || cur.Version >= d.Version || bodySHA(cur.Body) != d.SHA {
					out[d.Key] = word(cur, d.SHA, d.Version)
					continue
				}
				ok, err := st.BumpCredgateDoc(table, d.Key, cur.Body, cur.Version, d.Version)
				if err != nil {
					return nil, err
				}
				if ok {
					out[d.Key] = credgate.BumpRaised
					continue
				}
				// something landed in between
				if cur, err = get(d.Key); err != nil {
					return nil, err
				}
				out[d.Key] = word(cur, d.SHA, d.Version)
			}
			return encodeOut(nil, out)
		}
	}
	// stamps: every document's, or — one argument, a list of keys — only those
	// (a hub's ensure confirming what it is about to rely on); a key the core
	// does not hold (a tombstone too) is absent from the answer.
	stamps := func(all func(string) ([]corestore.Doc, error), one func(string) (*corestore.Doc, error)) specialFn {
		return func(_ context.Context, _ *corestore.Caller, _ *corestore.CallerKey, _ credgate.Claims, args []json.RawMessage) ([]json.RawMessage, error) {
			var docs []corestore.Doc
			if len(args) == 1 {
				var keys []string
				if err := decodeArgs(args, &keys); err != nil {
					return nil, err
				}
				if len(keys) > credgate.StampsMaxKeys {
					return nil, &badArgs{fmt.Sprintf("%d keys, at most %d", len(keys), credgate.StampsMaxKeys)}
				}
				for _, k := range keys {
					d, err := one(k)
					if err != nil {
						return nil, err
					}
					if d != nil {
						docs = append(docs, *d)
					}
				}
			} else {
				if err := decodeArgs(args); err != nil {
					return nil, err
				}
				var err error
				if docs, err = all(""); err != nil {
					return nil, err
				}
			}
			out := make(map[string]credgate.DocStamp, len(docs))
			for _, d := range docs {
				sum := sha256.Sum256([]byte(d.Body))
				out[d.Key] = credgate.DocStamp{Version: d.Version, SHA: hex.EncodeToString(sum[:])}
			}
			return encodeOut(nil, out)
		}
	}
	switch name {
	case credgate.GWPolicyKeys:
		return stamps(st.CredgatePolicies, st.CredgatePolicy), true
	case credgate.GWBudgetKeys:
		return stamps(st.CredgateBudgets, st.CredgateBudget), true
	case credgate.GWPutPolicy:
		return put("policy", st.PutCredgatePolicy), true
	case credgate.GWDeletePolicy:
		return del("policy", "credgate_policies", st.CredgatePolicy, st.DeleteCredgatePolicy), true
	case credgate.GWPutBudget:
		return put("budget", st.PutCredgateBudget), true
	case credgate.GWDeleteBudget:
		return del("budget", "credgate_budgets", st.CredgateBudget, st.DeleteCredgateBudget), true
	case credgate.GWFloorPolicy:
		return floor("credgate_policies"), true
	case credgate.GWFloorBudget:
		return floor("credgate_budgets"), true
	case credgate.GWBumpPolicy:
		return bump("credgate_policies", st.CredgatePolicy), true
	case credgate.GWBumpBudget:
		return bump("credgate_budgets", st.CredgateBudget), true
	case credgate.GWEvents:
		return func(_ context.Context, _ *corestore.Caller, _ *corestore.CallerKey, _ credgate.Claims, args []json.RawMessage) ([]json.RawMessage, error) {
			var after int64
			var limit int
			if err := decodeArgs(args, &after, &limit); err != nil {
				return nil, err
			}
			if limit <= 0 || limit > 1000 {
				limit = 1000
			}
			evs, err := st.CredgateEventsAfter(after, limit)
			if err != nil {
				return nil, err
			}
			if _, err := st.PruneCredgateEvents(s.cfg.Now().Add(-EventsMaxAge)); err != nil {
				s.cfg.Logf("credgate: prune events: %s", errLine(err))
			}
			if evs == nil {
				evs = []corestore.Event{}
			}
			return encodeOut(nil, evs)
		}, true
	case credgate.GWRevokeEndpoint:
		return func(_ context.Context, _ *corestore.Caller, _ *corestore.CallerKey, _ credgate.Claims, args []json.RawMessage) ([]json.RawMessage, error) {
			var endpoint, by, reason string
			if err := decodeArgs(args, &endpoint, &by, &reason); err != nil {
				return nil, err
			}
			if endpoint == "" {
				return nil, &badArgs{"no endpoint"}
			}
			n, err := st.RevokeEndpointSessionCreds(endpoint, by, reason, s.cfg.Now())
			if err != nil {
				return nil, err
			}
			forget()
			return encodeOut(nil, n)
		}, true
	case credgate.GWHoldStale:
		return func(_ context.Context, _ *corestore.Caller, _ *corestore.CallerKey, _ credgate.Claims, args []json.RawMessage) ([]json.RawMessage, error) {
			var hk string
			var scope credgate.PassScope
			var ttl time.Duration
			if err := decodeArgs(args, &hk, &scope, &ttl); err != nil {
				return nil, err
			}
			if hk == "" || len(hk) > 600 || (ttl > 0 && scope.Empty()) {
				return nil, &badArgs{"a hold is {document, a scope that names someone, ttl}"}
			}
			now := s.cfg.Now()
			if ttl < 0 {
				return encodeOut(nil, s.holds.LiftSeen(hk, -ttl, now))
			}
			var until time.Time
			if ttl > 0 {
				until = now.Add(min(ttl, credgate.StaleHoldMax)) // the core's clock, at most StaleHoldMax
			}
			if fresh := s.holds.Set(hk, scope, until, now); fresh && ttl > 0 {
				s.cfg.Logf("credgate: hold %s: the hub says it is refused past its window (until %s)", oneLine(hk), until.UTC().Format(time.RFC3339))
			}
			return encodeOut(nil, ttl > 0)
		}, true
	case credgate.GWRekey:
		return func(_ context.Context, _ *corestore.Caller, _ *corestore.CallerKey, _ credgate.Claims, args []json.RawMessage) ([]json.RawMessage, error) {
			var from, to string
			if err := decodeArgs(args, &from, &to); err != nil {
				return nil, err
			}
			moved, err := st.CredgateRekey(from, to)
			if err != nil {
				return nil, err
			}
			forget()
			return encodeOut(nil, moved)
		}, true
	case credgate.GWLedger:
		return func(_ context.Context, _ *corestore.Caller, _ *corestore.CallerKey, _ credgate.Claims, args []json.RawMessage) ([]json.RawMessage, error) {
			var after int64
			var limit int
			if err := decodeArgs(args, &after, &limit); err != nil {
				return nil, err
			}
			rows, err := st.PoolUsageAfter(after, limit)
			if err != nil {
				return nil, err
			}
			if rows == nil {
				rows = []store.LedgerRow{}
			}
			return encodeOut(nil, rows)
		}, true
	}
	return nil, false
}

// heldPass is the view of tok's pass when a hold covers it at now (ok
// false: no hold does, or it does not verify — the route answers that as
// always). A pass whose only fault is its expiry within PassRenewGrace is
// judged as of its last second, as RenewPass judges it: a pass that runs out
// during a hold is held — credgate_stale, retryable — and renews once the
// hold goes, never a hard 403 in between (L2 of #5896's second review).
func (s *Server) heldPass(core credgate.Core, tok, provider string, now time.Time) (credgate.PassView, bool) {
	if tok == "" || !s.anyHold(now) {
		return credgate.PassView{}, false
	}
	v, _ := core.VerifyPass(tok, "", provider, false, now)
	if !v.Valid {
		c, why := core.ParsePass(tok, now)
		if why != "expired" || c == nil || !time.Unix(c.Exp, 0).Add(credgate.PassRenewGrace).After(now) {
			return credgate.PassView{}, false
		}
		if v, _ = core.VerifyPass(tok, "", provider, false, time.Unix(c.Exp-1, 0)); !v.Valid {
			return credgate.PassView{}, false
		}
	}
	if s.holds.Held(v.Principal, v.Machine, now) == "" {
		return credgate.PassView{}, false
	}
	return v, true
}

// heldWord is a held pass's reason.
const heldWord = credgate.CredgateStale + ": a document this pass is judged by is not at the credential gateway core yet; retry"

// heldResolve is a resolve's answer for a pass a hold covers (gw.HoldStale):
// not valid, code credgate_stale — the central proxy answers its client 503,
// retry — and nothing about the pass changes. ok false: no hold covers it.
func (s *Server) heldResolve(core credgate.Core, req credproxy.ResolveRequest, now time.Time) (credgate.CredProxyResolve, bool) {
	v, ok := s.heldPass(core, req.Cred, req.Provider, now)
	if !ok {
		return credgate.CredProxyResolve{}, false
	}
	return credgate.CredProxyResolve{Valid: false, Error: credgate.CredgateStale, Retryable: true, Reason: heldWord,
		ID: v.ID, Principal: v.Principal, WorkerID: v.WorkerID, Machine: v.Machine, Exp: v.Exp, Provider: req.Provider,
		SessionPub: core.PassPub(), SessionPubPrev: core.PassPubPrev()}, true
}

// heldFallback is the Bedrock fallback's «no» for a held pass: the pool's
// money is not spent on terms the core may not hold (L3 of #5896's second
// review) — the proxy answers its client the first 429.
func heldFallback() credproxy.Fallback { return credproxy.Fallback{OK: false, Reason: heldWord} }

// anyHold: some hold is in force (the resolve path's one read while none).
func (s *Server) anyHold(now time.Time) bool { return s.holds.Any(now) }

// heldCall answers the hub's Resolve, Rebind, BedrockFallback and RenewPass
// for a held pass: the resolve and the rebind as heldResolve (a rebind
// marks nothing, moves nothing — L3 of #5896's second review), the fallback
// heldFallback, the renew a 503 credgate_stale refusal — the node's proxy
// keeps the pass and retries. held false: run the route.
func (s *Server) heldCall(core credgate.Core, name string, args []json.RawMessage) ([]json.RawMessage, bool, error) {
	switch name {
	case "Resolve", "Rebind", "BedrockFallback", "RenewPass":
	default:
		return nil, false, nil
	}
	now := s.cfg.Now()
	if !s.anyHold(now) {
		return nil, false, nil
	}
	var asked time.Time
	switch name {
	case "Resolve":
		var req credproxy.ResolveRequest
		if decodeArgs(args, &req, &asked) != nil {
			return nil, false, nil
		}
		held, ok := s.heldResolve(core, req, now)
		if !ok {
			return nil, false, nil
		}
		out, err := encodeOut(nil, held)
		return out, true, err
	case "Rebind":
		var req credgate.RebindRequest
		if decodeArgs(args, &req, &asked) != nil {
			return nil, false, nil
		}
		held, ok := s.heldResolve(core, credproxy.ResolveRequest{Cred: req.Cred, Provider: req.Provider}, now)
		if !ok {
			return nil, false, nil
		}
		out, err := encodeOut(nil, credgate.CredProxyRebind{CredProxyResolve: held})
		return out, true, err
	case "BedrockFallback":
		var cr credgate.BedrockCaller
		var pc *credgate.PassClaims
		var model string
		if decodeArgs(args, &cr, &pc, &model, &asked) != nil {
			return nil, false, nil
		}
		if _, ok := s.heldPass(core, cr.Pass, credgate.Claude, now); !ok {
			return nil, false, nil
		}
		out, err := encodeOut(nil, heldFallback())
		return out, true, err
	}
	var tok string
	if decodeArgs(args, &tok, &asked) != nil {
		return nil, false, nil
	}
	if _, ok := s.heldPass(core, tok, "", now); !ok {
		return nil, false, nil
	}
	return nil, true, &credgate.Refusal{Status: http.StatusServiceUnavailable, Code: credgate.CredgateStale,
		Message: "a document this pass is judged by is not at the credential gateway core yet; retry"}
}
