// Package credproxy is the cluster credential proxy — 中心代理
// (claude-fleet#1973, EPIC #1967 C6).
//
// A session on an untrusted machine holds no subscription credential, only a
// hub-signed session pass (fcp-h1., C2; fcp-h2., which it verifies itself, #3698). Its machine's own proxy (C3) sends
// its requests here, pass in Authorization; this proxy asks the hub what the
// pass is worth — still valid? whose session? bound to which account? — and
// gets the account's short-lived access token from the hub's vault lease. It
// then sends the request on with that token in place of the pass, always
// through the Singapore relay (C7), and streams the answer back. The
// credential never leaves the cluster: not to the machine, not to the relay
// (the relay sees the pass in X-Fleet-Relay and checks it with the hub).
//
//	/v1/proxy/anthropic/<path>  → <relay>/anthropic/<path>      (api.anthropic.com)
//	/v1/proxy/codex/<path>      → <relay>/chatgpt/codex/<path>  (chatgpt.com/backend-api/codex)
//	/v1/proxy/deepseek/<path>   → <DeepSeekURL><path>           (api.deepseek.com/anthropic, ALWAYS direct)
//
// DeepSeek is a domestic provider: its requests never ride the Singapore
// relay. Its credential is an API key (the hub's access_token, no expiry),
// sent as x-api-key; there is no oauth beta, no rebind, no Bedrock fallback.
//
// It is stateless: no database, no vault key, nothing on disk. Each answer
// from the hub is cached ≤ CacheTTL (30 s at most) by the pass, so a
// revocation, a rebind or an account's refreshed token reaches it within
// that. When the hub cannot answer (a restart, a rollout), an answer already
// held keeps serving for up to StaleFor as long as its access token has not
// run out — a hub restart does not stop the sessions already running.
//
// Behaviour kept from the local proxy (EPIC #1967 共同约定 5): only the
// authentication is rewritten (Claude: Authorization + the oauth beta,
// x-api-key dropped; Codex: Authorization + chatgpt-account-id overwritten;
// DeepSeek: Authorization dropped, x-api-key set);
// the body passes byte for byte; the response streams chunk by chunk; a
// refusal before the body is read closes the connection; a permanent refusal (a forged /
// expired / revoked pass, no account) is a 403, which neither client retries;
// only a hub that cannot answer is a 503. Every request is one audit line —
// principal, worker_id, account, status, bytes — never a header or a body.
package credproxy

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/url"
	"path"
	"strings"
	"sync"
	"time"
)

// Providers, as the hub names them.
const (
	Claude   = "claude"
	Codex    = "codex"
	DeepSeek = "deepseek"
)

// DefaultDeepSeekURL is DeepSeek's Anthropic-compatible API.
const DefaultDeepSeekURL = "https://api.deepseek.com/anthropic"

// PassPrefix marks a hub-issued session pass.
const PassPrefix = "fcp-h1."

// Pass2Prefix marks one this proxy verifies itself (claude-fleet#3698): an
// Ed25519 signature by the hub's relay key over "fcp-h2.<claims>". A forged or
// expired one is refused here, the hub not asked; a good one is still
// resolved (its account binding and access token are the hub's), cached as
// any pass.
const Pass2Prefix = "fcp-h2."

// ResolvePath is the hub route the proxy asks (api.CredProxyResolvePath).
const ResolvePath = "/v1/fleet/credproxy/resolve"

// ClaudePoolUnavailable is capacity proven by the hub after pass, budget and
// policy checks; it must never be inferred from an authentication failure.
const ClaudePoolUnavailable = "claude_pool_unavailable"

// CredgateStale is a resolve's code for a pass the credential gateway core
// holds (credgate.CredgateStale): a document it is judged by has been refused
// past the hub's window. Not the pass's end — answered 503 with Retry-After,
// which a client retries; the pass resolves again once the core takes the
// document (CRED-GATEWAY §5.8 M1).
const CredgateStale = "credgate_stale"

// MaxCacheTTL bounds CacheTTL: the issue's "≤ 30 s" verify cache.
const MaxCacheTTL = 30 * time.Second

// oauthBeta is the beta Anthropic requires with an OAuth access token.
const oauthBeta = "oauth-2025-04-20"

// maxBody bounds one request body (a long conversation with images).
const maxBody = 64 << 20

// refusedDrain is the most of an unread body a refusal reads before it answers.
// A refusal before the body is read closes the connection (Connection: close),
// so the rest is never parsed as a next request (issue #1912).
const refusedDrain = 64 << 10

// bodyReadTimeout bounds reading one body. The server has no ReadTimeout — net/http
// cancels a request's context when the connection's read deadline passes, which
// would cut a stream that outlives it — so the deadline is set around the read only.
const bodyReadTimeout = 5 * time.Minute

// Resolution is the hub's answer for one pass + provider (api.CredProxyResolve).
type Resolution struct {
	CodexAffinityV1 bool       `json:"codex_affinity_v1,omitempty"`
	CredentialID    string     `json:"credential_id,omitempty"`
	Valid           bool       `json:"valid"`
	Reason          string     `json:"reason,omitempty"`
	Error           string     `json:"error,omitempty"`
	ID              string     `json:"id,omitempty"`
	Principal       string     `json:"principal,omitempty"`
	WorkerID        string     `json:"worker_id,omitempty"`
	Machine         string     `json:"machine,omitempty"`
	Exp             int64      `json:"exp,omitempty"`
	Provider        string     `json:"provider,omitempty"`
	Owner           string     `json:"owner,omitempty"`
	Account         string     `json:"account,omitempty"`
	BindRev         int64      `json:"bind_rev,omitempty"`
	AccessToken     string     `json:"access_token,omitempty"`
	AccountID       string     `json:"account_id,omitempty"`
	ExpiresAt       *time.Time `json:"expires_at,omitempty"`
	// SessionPub is the key fcp-h2 is signed with (base64), when the hub has one.
	SessionPub string `json:"session_pub,omitempty"`
	// SessionPubPrev is the key a rotation retires (claude-fleet#4138).
	SessionPubPrev string `json:"session_pub_prev,omitempty"`
	// Retryable says a not-valid answer is a wait, not a no: the proxy
	// answers its client 503 with Retry-After whatever Error says. A newer
	// core's retryable verdict (credgate_stale today) so reaches an older
	// proxy as a retry, never as the 403 an unknown code gets — the proxy
	// need not run the core's own tag (claude-fleet#5921 review 2).
	Retryable bool `json:"retryable,omitempty"`
	// PassRate / PassBurst are this pass's own limit (requests a second, the
	// bucket's size), per replica: a service's standing pass carries its
	// service's (fleet.svc.<name>.pass_rate, default 30/s burst 120). 0 ⇒ the
	// proxy's own (Config.PassRate), as before.
	PassRate  float64 `json:"pass_rate,omitempty"`
	PassBurst int     `json:"pass_burst,omitempty"`
}

// ErrHubUnavailable is a resolve the hub could not answer — the proxy rides
// it out on its cache.
var ErrHubUnavailable = errors.New("hub unavailable")

// Resolver asks the hub about a pass.
type Resolver interface {
	Resolve(ctx context.Context, pass, provider string) (Resolution, error)
}

// HubResolver is the Resolver over HTTP.
type HubResolver struct {
	URL    string // the hub's base URL (in the cluster: its Service)
	Token  string // CCQUOTA_FLEET_CREDPROXY_TOKEN
	Client *http.Client
	// Signer, set only when URL is the credential gateway core itself
	// (CCQUOTA_CREDPROXY_CLAIMS_KEY), signs each callback (coreclaims.go);
	// nil — the hub — the bearer alone, as before.
	Signer *CoreSigner
}

// Resolve posts {cred, provider} to the hub. A transport error, a 5xx or a 429
// is ErrHubUnavailable; any other non-200 is a configuration error. A 429 is the
// core's public entry limiting (claude-fleet#5923 review 1): a wait, ridden on the
// stale cache like a hub that is down — never a refusal (502).
func (h *HubResolver) Resolve(ctx context.Context, pass, provider string) (Resolution, error) {
	return h.resolveRequest(ctx, ResolveRequest{Cred: pass, Provider: provider})
}

func (h *HubResolver) resolveRequest(ctx context.Context, request ResolveRequest) (Resolution, error) {
	c := h.Client
	if c == nil {
		c = &http.Client{Timeout: 5 * time.Second}
	}
	body, _ := json.Marshal(request)
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, strings.TrimRight(h.URL, "/")+ResolvePath, bytes.NewReader(body))
	if err != nil {
		return Resolution{}, err
	}
	if err := h.authorize(req, body); err != nil {
		return Resolution{}, err
	}
	res, err := c.Do(req)
	if err != nil {
		return Resolution{}, fmt.Errorf("%w: %v", ErrHubUnavailable, err)
	}
	defer res.Body.Close()
	raw, _ := io.ReadAll(io.LimitReader(res.Body, 1<<20))
	if res.StatusCode >= 500 || res.StatusCode == http.StatusTooManyRequests {
		return Resolution{}, fmt.Errorf("%w: %d %s", ErrHubUnavailable, res.StatusCode, firstLine(raw))
	}
	if res.StatusCode != http.StatusOK {
		return Resolution{}, fmt.Errorf("hub refused the proxy: %d %s", res.StatusCode, firstLine(raw))
	}
	var r Resolution
	if err := json.Unmarshal(raw, &r); err != nil {
		return Resolution{}, fmt.Errorf("%w: unreadable answer: %v", ErrHubUnavailable, err)
	}
	return r, nil
}

func firstLine(b []byte) string {
	s := strings.TrimSpace(string(b))
	if i := strings.IndexByte(s, '\n'); i >= 0 {
		s = s[:i]
	}
	if len(s) > 200 {
		s = s[:200]
	}
	return s
}

// Config is a proxy.
type Config struct {
	Resolver Resolver
	// RelayURL is the Singapore relay (C7). Every request goes through it.
	RelayURL string
	// Direct sends to AnthropicURL / CodexURL instead of the relay — a test
	// seam and an operator's explicit choice, never a fallback.
	Direct       bool
	AnthropicURL string // default https://api.anthropic.com
	CodexURL     string // default https://chatgpt.com/backend-api/codex
	// DeepSeekURL is where /v1/proxy/deepseek/ goes — always, Direct or not:
	// DeepSeek is domestic and never rides the relay (default DefaultDeepSeekURL).
	DeepSeekURL string
	// CacheTTL is how long one hub answer is used (default and max 30 s).
	CacheTTL time.Duration
	// StaleFor is how long an answer may outlive CacheTTL while the hub
	// cannot answer (default 15 min; never past the access token's expiry).
	StaleFor time.Duration
	// Upstream sends the requests (default: a transport with no timeout on
	// the body — a stream lasts as long as it lasts).
	Upstream *http.Client
	// Audit receives one line per request (default: log.Print).
	Audit func(line string)
	Now   func() time.Time
	// SessionPub verifies fcp-h2 here (CCQUOTA_CREDPROXY_SESSION_PUB). None
	// given ⇒ learned from the hub's first answer that carries one; until then
	// an fcp-h2 goes to the hub like any pass.
	SessionPub ed25519.PublicKey
	// BedrockURL replaces https://bedrock-runtime.<region>.amazonaws.com for
	// the Bedrock fallback (task PNWW) — a test seam, or an operator's own
	// endpoint. Whether a request falls back at all is the hub's answer.
	BedrockURL string
	// AnthropicAllow is what a /v1/proxy/anthropic/ request off AnthropicAllowSpec
	// meets (CCQUOTA_CREDPROXY_ANTHROPIC_ALLOW): AnthropicAllowEnforce refuses it
	// (403); anything else lets it through with would_refuse on its audit line.
	AnthropicAllow string
	// PassRate / PassBurst limit each session pass (claude-fleet#5927):
	// requests a second and the bucket's size, per replica, counted by the
	// resolved pass id — Bearer and X-Api-Key alike. 0 ⇒ no limit.
	PassRate  float64
	PassBurst int
}

// AnthropicAllowEnforce is the AnthropicAllow that refuses (default: log only).
const AnthropicAllowEnforce = "enforce"

// Proxy is the handler.
type Proxy struct {
	cfg Config

	mu    sync.Mutex
	cache map[string]*entry
	pub   ed25519.PublicKey // fcp-h2's key given at start, under mu
	// learned are the keys the hub's newest answer named — current, then
	// the one a rotation retires (claude-fleet#4138) — under mu.
	learned []ed25519.PublicKey
	// seen is when an answer last named each key: one named within keySeen
	// still verifies — in a rolling deploy old and new replicas answer by
	// turns. Under mu.
	seen map[string]time.Time
	// unknownAt is when a pass no known key verifies was last let through to
	// the hub — at most once a keyRecheck — so a key rotated while this proxy
	// ran is learned from the hub's answer, and a forgery storm is not
	// forwarded (claude-fleet#4138). Under mu.
	unknownAt time.Time
	// fbOffAt is when the hub last said the Bedrock fallback is off; it is
	// not asked again for one CacheTTL (task PNWW). Under mu.
	fbOffAt time.Time
	// limit is the per-pass limiter (nil ⇒ none).
	limit *passLimiter
	// answered holds the buckets of passes whose answer carries its own limit.
	answered *passLimiter
}

// keyRecheck bounds how often a pass under an unknown key goes to the hub.
const keyRecheck = time.Minute

// keySeen is how long a key the hub named stays good after it stops naming it.
const keySeen = 10 * time.Minute

type entry struct {
	mu  sync.Mutex // one resolve at a time per pass
	res Resolution
	at  time.Time
	ok  bool
}

// New checks cfg and returns the proxy.
func New(cfg Config) (*Proxy, error) {
	if cfg.Resolver == nil {
		return nil, errors.New("credproxy: no resolver (the hub URL and token)")
	}
	if !cfg.Direct && cfg.RelayURL == "" {
		return nil, errors.New("credproxy: no relay URL — every request goes through the Singapore relay (or say --direct)")
	}
	for _, u := range []*string{&cfg.RelayURL, &cfg.AnthropicURL, &cfg.CodexURL, &cfg.DeepSeekURL, &cfg.BedrockURL} {
		*u = strings.TrimRight(*u, "/")
	}
	if cfg.AnthropicURL == "" {
		cfg.AnthropicURL = "https://api.anthropic.com"
	}
	if cfg.CodexURL == "" {
		cfg.CodexURL = "https://chatgpt.com/backend-api/codex"
	}
	if cfg.DeepSeekURL == "" {
		cfg.DeepSeekURL = DefaultDeepSeekURL
	}
	if cfg.CacheTTL <= 0 || cfg.CacheTTL > MaxCacheTTL {
		cfg.CacheTTL = MaxCacheTTL
	}
	if cfg.StaleFor <= 0 {
		cfg.StaleFor = 15 * time.Minute
	}
	if cfg.Upstream == nil {
		cfg.Upstream = &http.Client{Transport: &http.Transport{
			Proxy:                 nil,
			DialContext:           (&net.Dialer{Timeout: 10 * time.Second, KeepAlive: 30 * time.Second}).DialContext,
			TLSHandshakeTimeout:   10 * time.Second,
			ResponseHeaderTimeout: 10 * time.Minute,
			MaxIdleConnsPerHost:   32,
			IdleConnTimeout:       90 * time.Second,
			ForceAttemptHTTP2:     true,
			DisableCompression:    true, // bytes pass as the upstream sent them
		}}
	}
	if cfg.Audit == nil {
		cfg.Audit = func(l string) { log.Print(l) }
	}
	if cfg.Now == nil {
		cfg.Now = time.Now
	}
	return &Proxy{cfg: cfg, cache: map[string]*entry{}, pub: cfg.SessionPub,
		limit: newPassLimiter(cfg.PassRate, cfg.PassBurst), answered: &passLimiter{b: map[string]*bucket{}}}, nil
}

// ParseSessionPub reads a base64 Ed25519 public key ("" = none).
func ParseSessionPub(s string) (ed25519.PublicKey, error) {
	s = strings.TrimSpace(s)
	if s == "" {
		return nil, nil
	}
	for _, enc := range []*base64.Encoding{base64.StdEncoding, base64.RawStdEncoding, base64.URLEncoding, base64.RawURLEncoding} {
		if b, err := enc.DecodeString(s); err == nil && len(b) == ed25519.PublicKeySize {
			return ed25519.PublicKey(b), nil
		}
	}
	return nil, errors.New("session pub must be a 32-byte Ed25519 public key, base64 encoded")
}

// learnPub keeps the hub's fcp-h2 keys from an answer: each answer that
// names one replaces what the last did, so a rotated key is followed
// (claude-fleet#4138) — a pass signed by the retiring key still verifies
// while the hub names it as session_pub_prev.
func (p *Proxy) learnPub(r Resolution) {
	k, err := ParseSessionPub(r.SessionPub)
	if err != nil || k == nil {
		return
	}
	keys := []ed25519.PublicKey{k}
	if pk, err := ParseSessionPub(r.SessionPubPrev); err == nil && pk != nil {
		keys = append(keys, pk)
	}
	now := p.cfg.Now()
	p.mu.Lock()
	p.learned = keys
	if p.seen == nil {
		p.seen = map[string]time.Time{}
	}
	for k, at := range p.seen {
		if now.Sub(at) >= keySeen {
			delete(p.seen, k)
		}
	}
	for _, k := range keys {
		p.seen[string(k)] = now
	}
	p.mu.Unlock()
}

// checkPass2 is "" for an fcp-h2 that verifies here and has not run out, the
// reason it is refused otherwise, or "-" when no key is known yet (ask the hub).
func (p *Proxy) checkPass2(pass string, now time.Time) string {
	p.mu.Lock()
	var keys []ed25519.PublicKey
	if len(p.pub) == ed25519.PublicKeySize {
		keys = append(keys, p.pub)
	}
	keys = append(keys, p.learned...)
	for k, at := range p.seen {
		if now.Sub(at) < keySeen && !now.Before(at) {
			keys = append(keys, ed25519.PublicKey(k))
		}
	}
	p.mu.Unlock()
	if len(keys) == 0 {
		return "-"
	}
	parts := strings.Split(pass, ".")
	if len(parts) != 3 {
		return "malformed"
	}
	sig, err := base64.RawURLEncoding.DecodeString(strings.TrimRight(parts[2], "="))
	if err != nil {
		return "signature does not verify (not issued by this hub)"
	}
	good := false
	for _, pub := range keys {
		if good = ed25519.Verify(pub, []byte(parts[0]+"."+parts[1]), sig); good {
			break
		}
	}
	if !good {
		p.mu.Lock()
		ask := p.unknownAt.IsZero() || now.Sub(p.unknownAt) >= keyRecheck || now.Before(p.unknownAt)
		if ask {
			p.unknownAt = now
		}
		p.mu.Unlock()
		if ask {
			return "-" // perhaps a key the hub rotated to: its answer teaches it
		}
		return "signature does not verify (not issued by this hub)"
	}
	raw, err := base64.RawURLEncoding.DecodeString(strings.TrimRight(parts[1], "="))
	var c struct {
		V   int    `json:"v"`
		ID  string `json:"id"`
		Exp int64  `json:"exp"`
	}
	if err != nil || json.Unmarshal(raw, &c) != nil || c.V != 2 || c.ID == "" {
		return "malformed claims"
	}
	if !time.Unix(c.Exp, 0).After(now) {
		return "expired"
	}
	return ""
}

// Handler mounts the proxy routes and /healthz (which never asks the hub).
func (p *Proxy) Handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("/healthz", func(w http.ResponseWriter, _ *http.Request) { _, _ = io.WriteString(w, "ok\n") })
	mux.HandleFunc("/v1/proxy/anthropic/", func(w http.ResponseWriter, r *http.Request) { p.serve(w, r, Claude) })
	codex := func(w http.ResponseWriter, r *http.Request) { p.serve(w, r, Codex) }
	mux.HandleFunc("/v1/proxy/codex/", codex)
	mux.HandleFunc("/v1/proxy/deepseek/", func(w http.ResponseWriter, r *http.Request) { p.serve(w, r, DeepSeek) })
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		// past the mux's own clean-and-redirect: a /codex/ path is judged by
		// codexRefused as it was sent, a 403 — never a 301 to its clean spelling
		if strings.HasPrefix(r.URL.EscapedPath(), "/v1/proxy/codex/") {
			codex(w, r)
			return
		}
		mux.ServeHTTP(w, r)
	})
}

// CodexAllowSpec is what a session may reach under /v1/proxy/codex/ (claude-fleet#4611):
// the provider-relative paths Codex CLI (0.162) calls on its model provider, each
// with its methods. ONE list: bin/fleet-cred-proxy.py's CODEX_ALLOW_SPEC is the
// same line (TestCodexAllowMatchesPython).
const CodexAllowSpec = "POST responses, POST responses/compact, POST alpha/search, GET models"

var codexAllow = parseAllowSpec(CodexAllowSpec)

// AnthropicAllowSpec is what a session reaches under /v1/proxy/anthropic/: the
// requests Claude Code and fleet's own callers make. Off the list is logged
// (would_refuse) unless Config.AnthropicAllow is AnthropicAllowEnforce.
const AnthropicAllowSpec = "POST v1/messages, POST v1/messages/count_tokens, GET api/hello"

var anthropicAllow = parseAllowSpec(AnthropicAllowSpec)

func parseAllowSpec(spec string) map[string]map[string]bool {
	m := map[string]map[string]bool{}
	for _, e := range strings.Split(spec, ",") {
		f := strings.Fields(e)
		if m[f[1]] == nil {
			m[f[1]] = map[string]bool{}
		}
		m[f[1]][f[0]] = true
	}
	return m
}

// codexRefused says why a /v1/proxy/codex/ request is refused, or "": one
// spelling per path — no %, \, //, ./ or ../ (the node broker's rule), never an
// absolute URI — on the list, by its method.
func codexRefused(r *http.Request) string {
	return allowRefused(r, "/v1/proxy/codex/", codexAllow, "Codex CLI")
}

// anthropicRefused is codexRefused for /v1/proxy/anthropic/.
func anthropicRefused(r *http.Request) string {
	return allowRefused(r, "/v1/proxy/anthropic/", anthropicAllow, "Claude Code")
}

func allowRefused(r *http.Request, pfx string, allow map[string]map[string]bool, client string) string {
	if !strings.HasPrefix(r.RequestURI, "/") {
		return "absolute-URI proxying disabled"
	}
	bare := r.URL.EscapedPath()
	if strings.ContainsAny(bare, "%\\") || path.Clean(bare) != bare || !strings.HasPrefix(bare, pfx) {
		return "not a plain " + pfx + " path"
	}
	meths, ok := allow[strings.TrimPrefix(bare, pfx)]
	if !ok {
		return bare + " is not a path " + client + " uses"
	}
	if !meths[r.Method] {
		return r.Method + " " + bare + " is not a request " + client + " makes"
	}
	return ""
}

// resolve answers from the cache, the hub, or — when the hub cannot answer —
// a stale answer still worth using. stale says which.
func (p *Proxy) resolve(ctx context.Context, pass, provider string) (res Resolution, stale bool, err error) {
	sum := sha256.Sum256([]byte(provider + "\x00" + pass))
	key := hex.EncodeToString(sum[:])
	now := p.cfg.Now()
	p.mu.Lock()
	e := p.cache[key]
	if e == nil {
		e = &entry{}
		p.cache[key] = e
	}
	p.mu.Unlock()

	e.mu.Lock()
	defer e.mu.Unlock()
	if e.ok && now.Sub(e.at) < p.cfg.CacheTTL && !now.Before(e.at) {
		return e.res, false, nil
	}
	r, err := p.cfg.Resolver.Resolve(ctx, pass, provider)
	if err == nil {
		p.learnPub(r)
		e.res, e.at, e.ok = r, now, true
		p.sweep(now)
		return r, false, nil
	}
	if errors.Is(err, ErrHubUnavailable) && e.ok && e.res.Valid && now.Sub(e.at) < p.cfg.CacheTTL+p.cfg.StaleFor &&
		(e.res.ExpiresAt == nil || e.res.ExpiresAt.After(now)) && (e.res.Exp == 0 || time.Unix(e.res.Exp, 0).After(now)) {
		return e.res, true, nil
	}
	if !e.ok {
		p.mu.Lock()
		delete(p.cache, key)
		p.mu.Unlock()
	}
	return Resolution{}, false, err
}

// sweep drops answers too old to serve even stale.
func (p *Proxy) sweep(now time.Time) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if len(p.cache) < 256 {
		return
	}
	for k, e := range p.cache {
		if e.mu.TryLock() {
			if e.ok && now.Sub(e.at) > p.cfg.CacheTTL+p.cfg.StaleFor {
				delete(p.cache, k)
			}
			e.mu.Unlock()
		}
	}
}

// hop-by-hop headers, and what a hop through the cluster's front door adds.
var dropAlways = map[string]bool{
	"connection": true, "keep-alive": true, "proxy-connection": true, "transfer-encoding": true,
	"te": true, "trailer": true, "upgrade": true, "host": true, "content-length": true,
	"proxy-authorization": true, "authorization": true, "x-api-key": true, "cookie": true,
	"x-fleet-relay": true, "x-forwarded-for": true, "x-forwarded-host": true, "x-forwarded-proto": true,
	"x-forwarded-port": true, "x-forwarded-scheme": true, "x-real-ip": true, "x-original-forwarded-for": true,
	"x-scheme": true, "x-request-id": true, "forwarded": true,
}

func (p *Proxy) serve(w http.ResponseWriter, r *http.Request, provider string) {
	t0 := p.cfg.Now()
	a := audit{provider: provider, method: r.Method}
	defer func() {
		a.ms = p.cfg.Now().Sub(t0).Milliseconds()
		p.cfg.Audit(a.line())
	}()
	// The body is read once the request has shown it is worth reading: a path
	// on the list, a pass of the right shape (an fcp-h2 verified here) and —
	// for a request whose resolve does not need the body — the hub's yes.
	// Until then w answers with Connection: close after reading at most
	// refusedDrain, so an unread body is never parsed as the next request
	// (issue #1912) and a refused one is never held in memory.
	direct := w
	w = &unreadBody{ResponseWriter: direct, body: r.Body}
	var body []byte
	read := false
	readBody := func() bool {
		if read {
			return true
		}
		rc := http.NewResponseController(direct)
		_ = rc.SetReadDeadline(time.Now().Add(bodyReadTimeout)) // unsupported (a test recorder): no deadline
		b, err := io.ReadAll(io.LimitReader(r.Body, maxBody+1))
		_ = rc.SetReadDeadline(time.Time{})
		a.in = int64(len(b))
		if err != nil {
			a.status, a.why = refuse(w, provider, http.StatusBadRequest, "invalid_request_error", "could not read the request body")
			return false
		}
		if len(b) > maxBody {
			a.status, a.why = refuse(w, provider, http.StatusRequestEntityTooLarge, "invalid_request_error", "request body too large")
			return false
		}
		body, read, w = b, true, direct
		return true
	}
	var err error
	if provider == Codex {
		if why := codexRefused(r); why != "" {
			a.status, a.why = refuse(w, provider, http.StatusForbidden, "permission_error", why)
			return
		}
	}
	if provider == Claude {
		if why := anthropicRefused(r); why != "" {
			if p.cfg.AnthropicAllow == AnthropicAllowEnforce {
				a.status, a.why = refuse(w, provider, http.StatusForbidden, "permission_error", why)
				return
			}
			a.wouldRefuse = why
		}
	}
	pass := ""
	if h := r.Header.Get("Authorization"); len(h) > 7 && strings.EqualFold(h[:7], "bearer ") {
		pass = strings.TrimSpace(h[7:])
	}
	if pass == "" {
		pass = strings.TrimSpace(r.Header.Get("X-Api-Key"))
	}
	if !strings.HasPrefix(pass, PassPrefix) && !strings.HasPrefix(pass, Pass2Prefix) {
		a.status, a.why = refuse(w, provider, http.StatusForbidden, "permission_error",
			"the cluster credential proxy takes a hub session pass (fcp-h1. / fcp-h2.) only")
		return
	}
	if strings.HasPrefix(pass, Pass2Prefix) {
		if why := p.checkPass2(pass, t0); why != "" && why != "-" {
			// verified here: a forged or lapsed pass never reaches the hub
			a.status, _ = refuse(w, provider, http.StatusForbidden, "permission_error", "session pass refused: "+why)
			a.why = why
			return
		}
	}
	if provider == Codex && !readBody() {
		return // Codex's resolve reads the body: its continuation refs route it
	}
	if provider == Codex && strings.HasSuffix(r.URL.Path, "/alpha/search") && !codexRoute(r, body).Independent {
		a.status, a.why = refuse(w, provider, http.StatusConflict, "invalid_request_error", "standalone search requires self-contained search_query input")
		return
	}
	var res Resolution
	var stale bool
	if router, ok := p.cfg.Resolver.(CodexRouter); provider == Codex && ok {
		// Affinity is shared by all replicas. Never use a pass-only cached answer
		// (including stale fallback) for a request carrying provider state.
		res, err = router.ResolveCodex(r.Context(), pass, codexRoute(r, body))
		if err == nil {
			p.learnPub(res)
		}
	} else if provider == Codex && !codexRoute(r, body).Independent {
		res = Resolution{Error: CodexContinuationUnavailable, Reason: "affinity_protocol_unavailable"}
	} else {
		res, stale, err = p.resolve(r.Context(), pass, provider)
	}
	a.stale = stale
	if err != nil {
		if errors.Is(err, ErrHubUnavailable) {
			a.status, a.why = refuse(w, provider, http.StatusServiceUnavailable, "api_error", "the hub cannot check this pass right now; retry")
		} else {
			a.status, a.why = refuse(w, provider, http.StatusBadGateway, "api_error", "the credential proxy is misconfigured")
			log.Printf("credproxy: resolve: %v", err)
		}
		return
	}
	a.principal, a.worker, a.pass = res.Principal, res.WorkerID, res.ID
	if rate, burst := answerLimit(res); rate > 0 || p.limit != nil {
		if k := passKey(res, pass); k != "" {
			var ok bool
			var wait time.Duration
			if rate > 0 { // the answer's own limit (a service's standing pass)
				ok, wait = p.answered.takeAt(k, t0, rate, burst)
			} else {
				ok, wait = p.limit.take(k, t0)
			}
			if !ok {
				w.Header().Set("Retry-After", retryAfter(wait))
				a.status, _ = refuseCode(w, provider, http.StatusTooManyRequests, "rate_limit_error", PassRateLimited,
					"this session pass is over the proxy's per-pass limit; retry")
				a.why = PassRateLimited
				return
			}
		}
	}
	if !res.Valid && provider == Claude && res.Error == ClaudePoolUnavailable {
		// no subscription can take it: Bedrock may, when the hub allows (PNWW)
		if !readBody() {
			return
		}
		if p.tryBedrock(w, r, pass, body, &a) {
			return
		}
		a.status, _ = refuseCode(w, provider, http.StatusTooManyRequests, "rate_limit_error", ClaudePoolUnavailable,
			"Claude subscription pool unavailable ("+ClaudePoolUnavailable+")")
		a.why = ClaudePoolUnavailable
		return
	}
	if !res.Valid && (res.Error == PersonBudgetExceeded || res.Error == OrgBudgetExceeded) {
		// the person (or their organization, task PNWW) is over budget
		// (claude-fleet#1977): the hub's own line, under its own code, with
		// a status no client retries
		a.status, _ = refuseCode(w, provider, http.StatusForbidden, "permission_error", res.Error, res.Reason)
		a.why = res.Error
		return
	}
	if !res.Valid && res.Error == CredgateStale {
		w.Header().Set("Retry-After", "30")
		a.status, _ = refuseCode(w, provider, http.StatusServiceUnavailable, "api_error", CredgateStale,
			"the credential gateway is catching up with a policy change; retry")
		a.why = CredgateStale
		return
	}
	if !res.Valid && res.Retryable {
		// a wait under a code this proxy does not know (a newer core's)
		w.Header().Set("Retry-After", "30")
		code := res.Error
		if code == "" {
			code = "retry"
		}
		a.status, _ = refuseCode(w, provider, http.StatusServiceUnavailable, "api_error", code,
			"the credential gateway cannot answer for this pass right now; retry")
		a.why = code
		return
	}
	if !res.Valid && res.Error == CodexContinuationUnavailable {
		a.status, _ = refuseCode(w, provider, http.StatusConflict, "invalid_request_error", CodexContinuationUnavailable,
			"Cannot establish the original subscription for this continuation: "+res.Reason)
		a.why = res.Reason
		return
	}
	if !res.Valid {
		msg := "session pass refused: " + res.Reason
		if res.Error == "no_credential" {
			msg = "no subscription account for this session: " + res.Reason
		}
		a.status, _ = refuse(w, provider, http.StatusForbidden, "permission_error", msg)
		a.why = res.Reason
		return
	}
	a.account = res.Account
	if res.Owner != "" && res.Owner != res.Principal {
		a.account = res.Owner + "/" + res.Account
	}
	if res.AccessToken == "" {
		a.status, a.why = refuse(w, provider, http.StatusForbidden, "permission_error", "no access token for account "+res.Account)
		return
	}

	if !readBody() {
		return
	}
	target, route := p.target(provider, r.URL)
	a.route = route
	send := func(res Resolution) (*http.Response, error) {
		out, err := http.NewRequestWithContext(r.Context(), r.Method, target, bytes.NewReader(body))
		if err != nil {
			return nil, err
		}
		out.ContentLength = int64(len(body))
		if len(body) == 0 {
			out.Body = http.NoBody
		}
		var betas []string
		for k, vs := range r.Header {
			lk := strings.ToLower(k)
			if dropAlways[lk] || (provider == Codex && lk == "chatgpt-account-id") {
				continue
			}
			if provider == Claude && lk == "anthropic-beta" {
				for _, v := range vs {
					for _, b := range strings.Split(v, ",") {
						if b = strings.TrimSpace(b); b != "" {
							betas = append(betas, b)
						}
					}
				}
				continue
			}
			out.Header[k] = vs
		}
		if provider == DeepSeek {
			// an API key, never a bearer: DeepSeek's Anthropic API reads x-api-key
			out.Header.Set("X-Api-Key", res.AccessToken)
		} else {
			out.Header.Set("Authorization", "Bearer "+res.AccessToken)
		}
		// a metered answer must be readable here (claude-fleet#3407): Claude
		// Code asks for br / zstd, which the meter cannot open
		out.Header.Set("Accept-Encoding", meterAccept(r.Header.Values("Accept-Encoding")))
		if provider == Codex {
			out.Header.Set("Accept-Encoding", "identity")
		}
		if provider == Claude {
			if !contains(betas, oauthBeta) {
				betas = append(betas, oauthBeta)
			}
			out.Header.Set("Anthropic-Beta", strings.Join(betas, ","))
		}
		if provider == Codex && res.AccountID != "" {
			// ALWAYS the bound account's: a session never picks its workspace (#1912)
			out.Header.Set("Chatgpt-Account-Id", res.AccountID)
		}
		if route == "relay" {
			// the relay's forward_auth checks the pass with the hub (C7); it
			// never sees the credential, which rides inside TLS to the provider
			out.Header.Set("X-Fleet-Relay", pass)
		}
		if provider == Codex {
			// net/http must not replay a buffered inference body on a redirect or
			// a reused-connection retry, including requests with idempotency headers.
			out.GetBody = nil
			client := *p.cfg.Upstream
			client.CheckRedirect = func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }
			return client.Do(out)
		}
		return p.cfg.Upstream.Do(out)
	}
	if _, err := http.NewRequest(r.Method, target, nil); err != nil {
		a.status, a.why = refuse(w, provider, http.StatusBadRequest, "invalid_request_error", "bad request path")
		return
	}
	resp, err := send(res)
	if err == nil && resp.StatusCode == http.StatusUnauthorized && provider == Codex {
		resp = p.refreshRejected(r.Context(), resp, pass, provider, &res)
	} else if err == nil && resp.StatusCode == http.StatusTooManyRequests && provider != DeepSeek {
		// DeepSeek is one API key: no other account to move to, its 429 passes through
		resp = p.rebind(r.Context(), resp, pass, provider, &res, &a, send)
	}
	if err != nil {
		if r.Context().Err() != nil {
			a.status, a.why = 499, "client gone"
			return
		}
		a.status, _ = refuse(w, provider, http.StatusBadGateway, "api_error", "upstream ("+route+") unreachable")
		a.why = "upstream: " + errClass(err)
		return
	}
	defer resp.Body.Close()
	if provider == Claude && resp.StatusCode == http.StatusTooManyRequests {
		// still limited after the one rebind: Bedrock may take it (PNWW);
		// otherwise the 429 below goes out unchanged
		if p.tryBedrock(w, r, pass, body, &a) {
			return
		}
	}
	if provider == Codex && resp.StatusCode >= 300 && resp.StatusCode < 400 {
		// Do not hand the redirect to the Agent either: its HTTP client could
		// automatically resend the same body to the Location target.
		a.status, _ = refuseCode(w, provider, http.StatusBadRequest, "invalid_request_error", "codex_redirect_refused", "upstream redirect refused; request was not replayed")
		a.why = "codex_redirect_refused"
		return
	}
	responseBody := io.Reader(resp.Body)
	if router, ok := p.cfg.Resolver.(CodexRouter); provider == Codex && ok && resp.StatusCode/100 == 2 {
		record := func(refs []string) error {
			if len(refs) == 0 {
				return nil
			}
			ctx, cancel := context.WithTimeout(r.Context(), 5*time.Second)
			defer cancel()
			return router.RecordCodexAffinity(ctx, pass, res, refs)
		}
		var refs []string
		for _, name := range []string{"x-codex-turn-state", "x-codex-routing-hint"} {
			for _, value := range resp.Header.Values(name) {
				if value != "" {
					refs = append(refs, CodexReference("header:"+name, value))
				}
			}
		}
		err = record(refs)
		if encoding := resp.Header.Get("Content-Encoding"); encoding != "" && encoding != "identity" {
			err = errors.New("affinity_encoding_unsupported")
		}
		if err == nil {
			responseBody, err = codexResponseReader(resp.Body, resp.Header.Get("Content-Type"), func(v map[string]any) error {
				refs, err := codexOutputReferences(v)
				if err != nil {
					return err
				}
				return record(refs)
			})
		}
		if err != nil {
			a.status, _ = refuse(w, provider, http.StatusBadGateway, "api_error", "could not establish continuation source")
			a.why = "affinity_record_unavailable: " + affinityWhy(err)
			return
		}
	}

	for k, vs := range resp.Header {
		lk := strings.ToLower(k)
		if lk == "connection" || lk == "keep-alive" || lk == "transfer-encoding" || lk == "trailer" ||
			lk == "upgrade" || lk == "proxy-connection" || lk == "te" {
			continue
		}
		w.Header()[k] = vs
	}
	w.WriteHeader(resp.StatusCode)
	a.status = resp.StatusCode
	if resp.StatusCode/100 != 2 {
		a.out = stream(w, resp.Body)
		return
	}
	m := newMeter()
	mw := m.decoder(resp.Header.Get("Content-Encoding"))
	a.out = stream(w, io.TeeReader(responseBody, mw))
	if reader, ok := responseBody.(*codexAffinityReader); ok && reader.failed {
		a.why = "affinity_stream_stopped"
	}
	mw.Close()
	u := m.usage()
	a.tokens = u.Tokens()
	u.Cred, u.Principal, u.WorkerID, u.Provider, u.Owner, u.Account = pass, res.Principal, res.WorkerID, provider, res.Owner, res.Account
	p.report(u)
}

// target is where a request goes, and by which road.
func (p *Proxy) target(provider string, u *url.URL) (string, string) {
	pfx := map[string]string{Claude: "/v1/proxy/anthropic", Codex: "/v1/proxy/codex", DeepSeek: "/v1/proxy/deepseek"}[provider]
	rest := strings.TrimPrefix(u.EscapedPath(), pfx)
	base, route := "", "relay"
	switch {
	case provider == DeepSeek:
		// domestic: never the relay, whatever Direct says
		base, route = p.cfg.DeepSeekURL, "direct"
	case p.cfg.Direct && provider == Claude:
		base, route = p.cfg.AnthropicURL, "direct"
	case p.cfg.Direct:
		base, route = p.cfg.CodexURL, "direct"
	case provider == Claude:
		base = p.cfg.RelayURL + "/anthropic"
	default:
		base = p.cfg.RelayURL + "/chatgpt/codex"
	}
	t := base + rest
	if u.RawQuery != "" {
		t += "?" + u.RawQuery
	}
	return t, route
}

// stream copies the response chunk by chunk, flushing each one.
func stream(w http.ResponseWriter, body io.Reader) int64 {
	f, _ := w.(http.Flusher)
	buf := make([]byte, 32<<10)
	var n int64
	for {
		k, err := body.Read(buf)
		if k > 0 {
			if _, werr := w.Write(buf[:k]); werr != nil {
				return n
			}
			n += int64(k)
			if f != nil {
				f.Flush()
			}
		}
		if err != nil {
			return n
		}
	}
}

// unreadBody is the ResponseWriter until the body is read: an answer before
// then reads at most refusedDrain of it and closes the connection.
type unreadBody struct {
	http.ResponseWriter
	body    io.Reader
	drained bool
}

func (u *unreadBody) WriteHeader(code int) {
	if !u.drained {
		u.drained = true
		u.Header().Set("Connection", "close")
		_, _ = io.CopyN(io.Discard, u.body, refusedDrain)
	}
	u.ResponseWriter.WriteHeader(code)
}

func (u *unreadBody) Write(b []byte) (int, error) {
	if !u.drained {
		u.WriteHeader(http.StatusOK)
	}
	return u.ResponseWriter.Write(b)
}

// refuse answers in the provider's own error shape.
func refuse(w http.ResponseWriter, provider string, code int, typ, msg string) (int, string) {
	return refuseCode(w, provider, code, typ, typ, msg)
}

// refuseCode is refuse with a code of its own (Claude's shape carries it only
// when it differs from the type, so every older refusal is byte for byte).
func refuseCode(w http.ResponseWriter, provider string, code int, typ, ecode, msg string) (int, string) {
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(code)
	var v any
	if provider == Codex {
		v = map[string]any{"error": map[string]string{"type": typ, "code": ecode, "message": msg}}
	} else if ecode != typ {
		v = map[string]any{"type": "error", "error": map[string]string{"type": typ, "code": ecode, "message": msg}}
	} else {
		v = map[string]any{"type": "error", "error": map[string]string{"type": typ, "message": msg}}
	}
	_ = json.NewEncoder(w).Encode(v)
	return code, msg
}

func contains(l []string, s string) bool {
	for _, x := range l {
		if x == s {
			return true
		}
	}
	return false
}

// affinityWhy is a record failure's own words for the audit line: the hub's
// refusal code and reason, or the transport's class — never a header or body.
func affinityWhy(err error) string {
	msg := err.Error()
	if !strings.HasPrefix(msg, "continuation record refused") && !strings.HasPrefix(msg, "affinity_") && !strings.HasPrefix(msg, "hub ") {
		return errClass(err)
	}
	if len(msg) > 200 {
		msg = msg[:200]
	}
	return msg
}

func errClass(err error) string {
	var ne net.Error
	switch {
	case errors.As(err, &ne) && ne.Timeout():
		return "timeout"
	case errors.Is(err, context.Canceled):
		return "canceled"
	}
	var oe *net.OpError
	if errors.As(err, &oe) {
		return oe.Op
	}
	return "error"
}

// audit is one request's line: who, which account, what happened — never a
// header, a pass, a token or a body.
type audit struct {
	provider, method, route string
	principal, worker, pass string
	account, why            string
	rebindFrom              string
	fallback, fallbackFrom  string
	wouldRefuse             string
	status                  int
	in, out, ms, tokens     int64
	stale                   bool
}

func (a audit) line() string {
	m := map[string]any{
		"ev": "credproxy", "provider": a.provider, "m": a.method, "route": a.route,
		"principal": a.principal, "worker_id": a.worker, "pass": a.pass, "account": a.account,
		"status": a.status, "bytes_in": a.in, "bytes_out": a.out, "ms": a.ms, "stale": a.stale,
		"why": a.why, "tokens": a.tokens,
	}
	if a.rebindFrom != "" {
		m["rebind_from"] = a.rebindFrom // a quota 429 moved the session (claude-fleet#2115)
	}
	if a.fallback != "" {
		m["fallback"] = a.fallback // the Bedrock fallback, taken or why not (PNWW)
	}
	if a.fallbackFrom != "" {
		m["fallback_from"] = a.fallbackFrom
	}
	if a.wouldRefuse != "" {
		m["would_refuse"] = a.wouldRefuse // off AnthropicAllowSpec, let through (log only)
	}
	b, _ := json.Marshal(m)
	return string(b)
}
