package credgate

import (
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"strings"
	"sync"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate/corestore"
)

// Caller keys (docs/dev/CRED-GATEWAY.md §5.2, P1 ③c): who may call a remote
// core. A key is fgk_<8-character prefix>_<random>; the core keeps only the
// whole key's sha256 and its prefix (credgate_caller_keys), shows the key once
// at mint, and a caller holds at most two live keys at a time (rotation).

// CallerKeyWord starts every caller key.
const CallerKeyWord = "fgk_"

// Scopes a caller may hold (§5.2).
const (
	ScopePassMint     = "pass:mint"     // mint passes for any subject it may sign for
	ScopePassSelf     = "pass:self"     // mint passes for itself only (a service, §6.2)
	ScopeLease        = "lease"         // short-lived access tokens (§2.9, §6.1)
	ScopeUsageWrite   = "usage:write"   // the ledger's writes, readings
	ScopeProxy        = "proxy"         // the central proxy's four routes and selection
	ScopeRelay        = "relay"         // relay passes (§2.17)
	ScopeBudgetRead   = "budget:read"   // budget standings
	ScopeBudgetWrite  = "budget:write"  // pushed budget documents
	ScopePolicyWrite  = "policy:write"  // pushed policy documents, pausing
	ScopeLedgerRead   = "ledger:read"   // the ledger's reads
	ScopeSourcesAdmin = "sources:admin" // custody: sources, audit, capacity, logins
	ScopeEventsRead   = "events:read"   // the event outbox (§2.11)
)

// AllScopes is every scope: the hub's key holds them all (§5.2).
var AllScopes = []string{ScopePassMint, ScopePassSelf, ScopeLease, ScopeUsageWrite, ScopeProxy, ScopeRelay,
	ScopeBudgetRead, ScopeBudgetWrite, ScopePolicyWrite, ScopeLedgerRead, ScopeSourcesAdmin, ScopeEventsRead}

// ValidScope says whether s is a scope.
func ValidScope(s string) bool {
	for _, x := range AllScopes {
		if x == s {
			return true
		}
	}
	return false
}

// CallerKeyTTL is how long an authenticated key is believed without asking
// the store again: a revoked key is refused within it (§5.2).
const CallerKeyTTL = 30 * time.Second

// KeyError is a caller key that does not open the core. Code is the reason;
// the text never quotes the key.
type KeyError struct{ Code string }

func (e *KeyError) Error() string { return "caller key refused: " + e.Code }

// Key refusal codes.
const (
	KeyMissing  = "key_missing"
	KeyBad      = "key_malformed"
	KeyUnknown  = "key_unknown"
	KeyRevoked  = "key_revoked"
	KeyExpired  = "key_expired"
	KeyDisabled = "caller_disabled"
)

func keyErr(code string) error { return &KeyError{Code: code} }

// KeyCode is err's key refusal code, "" when err is no KeyError.
func KeyCode(err error) string {
	var ke *KeyError
	if errors.As(err, &ke) {
		return ke.Code
	}
	return ""
}

// KeySHA is a caller key's stored digest.
func KeySHA(key string) string {
	sum := sha256.Sum256([]byte(key))
	return hex.EncodeToString(sum[:])
}

// splitKey is a key's prefix; ok false when it is not fgk_<8>_<random>.
func splitKey(key string) (prefix string, ok bool) {
	rest, ok := strings.CutPrefix(key, CallerKeyWord)
	if !ok || len(key) > 256 {
		return "", false
	}
	prefix, random, ok := strings.Cut(rest, "_")
	if !ok || len(prefix) != 8 || len(random) < 32 {
		return "", false
	}
	return prefix, true
}

// KeyPrefix is a well-formed caller key's prefix, else "" — splitKey's own
// rule, for the core's unknown-key limiter.
func KeyPrefix(key string) string {
	p, _ := splitKey(key)
	return p
}

// MintCallerKey makes a key for callerID and records its digest. The key is
// returned once and never stored; at most two live keys per caller
// (corestore.ErrCallerKeyLimit).
func MintCallerKey(st corestore.CallerStore, callerID string, expires *time.Time, now time.Time) (string, corestore.CallerKey, error) {
	var p [6]byte
	var r [32]byte
	if _, err := rand.Read(p[:]); err != nil {
		return "", corestore.CallerKey{}, err
	}
	if _, err := rand.Read(r[:]); err != nil {
		return "", corestore.CallerKey{}, err
	}
	prefix := strings.ToLower(base64.RawURLEncoding.EncodeToString(p[:]))[:8]
	prefix = strings.NewReplacer("-", "x", "_", "y").Replace(prefix)
	key := CallerKeyWord + prefix + "_" + base64.RawURLEncoding.EncodeToString(r[:])
	k := corestore.CallerKey{Prefix: prefix, CallerID: callerID, SHA256: KeySHA(key), CreatedAt: now.UTC(), ExpiresAt: expires}
	if err := st.AddCredgateCallerKey(k); err != nil {
		return "", corestore.CallerKey{}, err
	}
	return key, k, nil
}

// CallerSelf is the subject every caller may sign for: itself.
func CallerSelf(id string) string { return "c:" + id }

// FullRangeSubjects is the subject range that covers everyone: a caller
// holding all four may sign for any person, service, machine and
// organisation — the hub. A core answers most routes only to such a caller
// (credgate/server's narrowRoutes is the rest).
var FullRangeSubjects = []string{"p:*", "svc:*", "m:*", "org:*"}

// SubjectOf is the subject a principal is judged as (§0 «主体»): a service is
// already svc:<name>; a person is p:<principal>; "" is no subject.
func SubjectOf(principal string) string {
	switch {
	case principal == "":
		return ""
	case IsSvcPrincipal(principal), strings.HasPrefix(principal, "c:"):
		return principal
	}
	return "p:" + principal
}

// ClaimsSubjects is every subject c speaks for: its sub, the service tenant,
// the machine, and each policy and budget key it names.
func ClaimsSubjects(c Claims) []string {
	var out []string
	add := func(s string) {
		if s != "" {
			out = append(out, s)
		}
	}
	add(SubjectOf(c.Sub))
	if c.Svc != "" {
		add(SubjectOf(c.Svc))
		if c.Tenant != "" {
			add(SubjectOf(c.Svc) + "/" + c.Tenant)
		}
	}
	if c.Machine != "" {
		add("m:" + strings.ToLower(c.Machine))
	}
	for _, s := range c.Policies {
		add(s)
	}
	for _, s := range c.Budgets {
		add(s)
	}
	return out
}

// HasScope says whether c holds scope.
func HasScope(c *corestore.Caller, scope string) bool {
	for _, s := range c.Scopes {
		if s == scope {
			return true
		}
	}
	return false
}

// MaySign says whether caller c may sign claims about subject: its own self,
// or a pattern on its record — exact, or a prefix ending in "*" ("p:*").
func MaySign(c *corestore.Caller, subject string) bool {
	if subject == "" || strings.ContainsAny(subject, "\x00\n") {
		return false
	}
	if subject == CallerSelf(c.ID) {
		return true
	}
	for _, p := range c.Subjects {
		if pre, wild := strings.CutSuffix(p, "*"); wild {
			if pre != "" && strings.HasPrefix(subject, pre) && len(subject) > len(pre) {
				return true
			}
		} else if p == subject {
			return true
		}
	}
	return false
}

// CallerPub is a caller's public key; nil when it has none.
func CallerPub(c *corestore.Caller) ed25519.PublicKey {
	b, err := base64.StdEncoding.DecodeString(c.PublicKey)
	if err != nil || len(b) != ed25519.PublicKeySize {
		return nil
	}
	return ed25519.PublicKey(b)
}

// KeyAuth authenticates caller keys against the core's own tables, believing
// an answer for at most CallerKeyTTL.
type KeyAuth struct {
	Store corestore.CallerStore
	TTL   time.Duration

	mu    sync.Mutex
	cache map[string]keyAuthEntry
}

type keyAuthEntry struct {
	caller corestore.Caller
	key    corestore.CallerKey
	at     time.Time
}

// Authenticate is the caller a key opens, or a KeyError.
func (a *KeyAuth) Authenticate(key string, now time.Time) (*corestore.Caller, *corestore.CallerKey, error) {
	if key == "" {
		return nil, nil, keyErr(KeyMissing)
	}
	prefix, ok := splitKey(key)
	if !ok {
		return nil, nil, keyErr(KeyBad)
	}
	sha := KeySHA(key)
	ttl := a.TTL
	if ttl <= 0 {
		ttl = CallerKeyTTL
	}
	a.mu.Lock()
	e, hit := a.cache[sha]
	a.mu.Unlock()
	if !hit || now.Sub(e.at) >= ttl || now.Before(e.at) {
		k, err := a.Store.CredgateCallerKeyBySHA(sha)
		if errors.Is(err, corestore.ErrNoCallerKey) {
			return nil, nil, keyErr(KeyUnknown)
		}
		if err != nil {
			return nil, nil, err
		}
		c, err := a.Store.CredgateCaller(k.CallerID)
		if errors.Is(err, corestore.ErrNoCaller) {
			return nil, nil, keyErr(KeyUnknown)
		}
		if err != nil {
			return nil, nil, err
		}
		e = keyAuthEntry{caller: *c, key: *k, at: now}
		a.mu.Lock()
		if a.cache == nil {
			a.cache = map[string]keyAuthEntry{}
		}
		if len(a.cache) > 4096 {
			a.cache = map[string]keyAuthEntry{}
		}
		a.cache[sha] = e
		a.mu.Unlock()
	}
	// the lookup was by digest; the comparison is constant time all the same
	if subtle.ConstantTimeCompare([]byte(e.key.SHA256), []byte(sha)) != 1 ||
		subtle.ConstantTimeCompare([]byte(e.key.Prefix), []byte(prefix)) != 1 {
		return nil, nil, keyErr(KeyUnknown)
	}
	switch {
	case e.key.RevokedAt != nil && !now.Before(*e.key.RevokedAt):
		return nil, nil, keyErr(KeyRevoked)
	case e.key.ExpiresAt != nil && !now.Before(*e.key.ExpiresAt):
		return nil, nil, keyErr(KeyExpired)
	case !e.caller.Enabled:
		return nil, nil, keyErr(KeyDisabled)
	}
	c, k := e.caller, e.key
	return &c, &k, nil
}

// Forget drops every believed answer (a revoke on this process).
func (a *KeyAuth) Forget() {
	a.mu.Lock()
	a.cache = nil
	a.mu.Unlock()
}
