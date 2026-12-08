package server

import (
	"net"
	"net/http"
	"strings"
	"sync"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
)

// What a request costs before its key is known (CRED-GATEWAY.md §7 ⑤b 第 5
// 条): the key is checked before the body is read, so a request with no key
// or an unknown one never has its body read; and a key the core has not
// seen open a door is limited per source address, with a short memory of the
// unknown ones, so a flood of made-up keys cannot make each request a
// database read.

// KeyLimited (429) is a source address past its share of unknown-key tries.
const KeyLimited = "key_rate_limited"

// The defaults of the unknown-key limiter (Config overrides each).
const (
	// DefaultKeyTryRate / DefaultKeyTryBurst: tries per second a source
	// address may make with a key not known good, and how many at once —
	// far above a caller misconfigured, far below a flood.
	DefaultKeyTryRate  = 20.0
	DefaultKeyTryBurst = 200
	// DefaultKeyTrySources bounds the limiter's table; a full table refuses
	// a new source's unknown-key tries (known-good keys always pass).
	DefaultKeyTrySources = 4096
	// KeyTryIdle is how long a source's entry outlives its last try.
	KeyTryIdle = 10 * time.Minute
	// KeyUnknownTTL is how long an unknown key (or a prefix no key has) is
	// answered key_unknown without a database read: short, so a key minted
	// in another process opens within it.
	KeyUnknownTTL = 10 * time.Second
	// KeyGoodTTL is how long a key the database has (live, revoked, run
	// out or its caller disabled) passes the limiter: KeyAuth believes its
	// row for CallerKeyTTL and reads it again after, one read per key.
	KeyGoodTTL = 24 * time.Hour
	keyMemoMax = 4096
)

type keyBucket struct {
	tokens float64
	last   time.Time
}

// keyLimiter is the unknown-key limiter: per-source buckets, the recently
// unknown keys and prefixes, the keys seen good. Every table is bounded and
// every entry expires.
type keyLimiter struct {
	rate    float64
	burst   float64
	sources int

	mu      sync.Mutex
	buckets map[string]*keyBucket
	unknown map[string]time.Time // "sha:<sha>" / "pfx:<prefix>" → until
	good    map[string]time.Time // sha → until
}

func newKeyLimiter(rate float64, burst, sources int) *keyLimiter {
	if rate <= 0 {
		rate = DefaultKeyTryRate
	}
	if burst <= 0 {
		burst = DefaultKeyTryBurst
	}
	if sources <= 0 {
		sources = DefaultKeyTrySources
	}
	return &keyLimiter{rate: rate, burst: float64(burst), sources: sources,
		buckets: map[string]*keyBucket{}, unknown: map[string]time.Time{}, good: map[string]time.Time{}}
}

// isGood is whether sha is a key the database had within KeyGoodTTL.
func (l *keyLimiter) isGood(sha string, now time.Time) bool {
	l.mu.Lock()
	defer l.mu.Unlock()
	until, ok := l.good[sha]
	return ok && now.Before(until)
}

func (l *keyLimiter) markGood(sha string, now time.Time) {
	l.mu.Lock()
	defer l.mu.Unlock()
	if len(l.good) >= keyMemoMax {
		sweep(l.good, now)
		if len(l.good) >= keyMemoMax {
			l.good = map[string]time.Time{}
		}
	}
	l.good[sha] = now.Add(KeyGoodTTL)
	delete(l.unknown, "sha:"+sha)
}

// knownUnknown is whether sha, or its prefix, was unknown within KeyUnknownTTL.
func (l *keyLimiter) knownUnknown(sha, prefix string, now time.Time) bool {
	l.mu.Lock()
	defer l.mu.Unlock()
	for _, k := range []string{"sha:" + sha, "pfx:" + prefix} {
		if until, ok := l.unknown[k]; ok && now.Before(until) {
			return true
		}
	}
	return false
}

func (l *keyLimiter) markUnknown(key string, now time.Time) {
	l.mu.Lock()
	defer l.mu.Unlock()
	if len(l.unknown) >= keyMemoMax {
		sweep(l.unknown, now)
		if len(l.unknown) >= keyMemoMax {
			l.unknown = map[string]time.Time{}
		}
	}
	l.unknown[key] = now.Add(KeyUnknownTTL)
}

func sweep(m map[string]time.Time, now time.Time) {
	for k, until := range m {
		if !now.Before(until) {
			delete(m, k)
		}
	}
}

// try spends one of src's tries; false = past its share, or the table full.
func (l *keyLimiter) try(src string, now time.Time) bool {
	l.mu.Lock()
	defer l.mu.Unlock()
	b, ok := l.buckets[src]
	if !ok {
		if len(l.buckets) >= l.sources {
			for k, e := range l.buckets {
				if now.Sub(e.last) >= KeyTryIdle {
					delete(l.buckets, k)
				}
			}
			if len(l.buckets) >= l.sources {
				return false
			}
		}
		b = &keyBucket{tokens: l.burst, last: now}
		l.buckets[src] = b
	}
	if d := now.Sub(b.last); d > 0 {
		b.tokens += d.Seconds() * l.rate
		if b.tokens > l.burst {
			b.tokens = l.burst
		}
	}
	b.last = now
	if b.tokens < 1 {
		return false
	}
	b.tokens--
	return true
}

// sourceOf is the request's source address (its host, no port).
func sourceOf(r *http.Request) string {
	if h, _, err := net.SplitHostPort(r.RemoteAddr); err == nil {
		return h
	}
	return r.RemoteAddr
}

// keySource is the address a key try is counted against: the request's own,
// or — from a trusted proxy in front of TLS — the address that proxy appended
// last to X-Forwarded-For (anything before it the client could have written).
func (s *Server) keySource(r *http.Request) string {
	src := sourceOf(r)
	if !s.cfg.TLSForwarded {
		return src
	}
	ip := net.ParseIP(src)
	trusted := false
	for _, n := range s.cfg.TrustedProxies {
		trusted = trusted || (ip != nil && n.Contains(ip))
	}
	vals := r.Header.Values("X-Forwarded-For")
	if !trusted || len(vals) == 0 {
		return src
	}
	hops := strings.Split(vals[len(vals)-1], ",")
	if last := net.ParseIP(strings.TrimSpace(hops[len(hops)-1])); last != nil {
		return last.String()
	}
	return src
}

// keyPrefix is a well-formed caller key's prefix, else "".
func keyPrefix(key string) string {
	rest, ok := strings.CutPrefix(key, credgate.CallerKeyWord)
	if !ok {
		return ""
	}
	p, _, ok := strings.Cut(rest, "_")
	if !ok || len(p) != 8 {
		return ""
	}
	return p
}

// keyGate is the first gate — the caller's key and its scope for rt —
// before the body is read (keyCaller), or false, answered.
func (s *Server) keyGate(w http.ResponseWriter, r *http.Request, rt credgate.Route) (*callerKey, bool) {
	ck, status, code := s.keyCaller(r)
	if ck == nil {
		s.refusal(w, r, "", status, code)
		return nil, false
	}
	scoped := false
	for _, sc := range rt.Scopes {
		scoped = scoped || credgate.HasScope(ck.caller, sc)
	}
	if !scoped {
		s.refusal(w, r, ck.caller.ID, http.StatusForbidden, "scope")
		return nil, false
	}
	return ck, true
}

// keyCaller is the caller the request's key opens, or the status and code of
// why not. A well-formed key not known good spends one of its source's
// tries; an unknown one is remembered (by its prefix when no key has it, else
// by its digest) and answered from memory for KeyUnknownTTL.
func (s *Server) keyCaller(r *http.Request) (*callerKey, int, string) {
	now := s.cfg.Now()
	key := bearer(r)
	sha := credgate.KeySHA(key)
	// only a well-formed key not known good can cost a database read: one
	// remembered unknown is answered from memory, any other spends a try (a
	// missing or malformed key is refused below without one)
	if pfx := keyPrefix(key); pfx != "" && !s.keys.isGood(sha, now) {
		if s.keys.knownUnknown(sha, pfx, now) {
			return nil, http.StatusUnauthorized, credgate.KeyUnknown
		}
		if !s.keys.try(s.keySource(r), now) {
			return nil, http.StatusTooManyRequests, KeyLimited
		}
	}
	caller, k, err := s.auth.Authenticate(key, now)
	if err != nil {
		code := credgate.KeyCode(err)
		switch code {
		case "":
			s.cfg.Logf("credgate: %s %s key check: %v", r.Method, r.URL.Path, err)
			code = "key_unreadable"
		case credgate.KeyUnknown:
			s.rememberUnknown(key, sha, now)
		case credgate.KeyRevoked, credgate.KeyExpired, credgate.KeyDisabled:
			// a key the database has: KeyAuth answers it from its own cache
			s.keys.markGood(sha, now)
		}
		return nil, http.StatusUnauthorized, code
	}
	s.keys.markGood(sha, now)
	return &callerKey{caller: caller, key: k}, 0, ""
}

// rememberUnknown keeps an unknown key: its prefix when no key has it (a
// made-up key's every variant answered at once), else its digest only (a
// real key's prefix with a wrong secret must not shut the real key out).
func (s *Server) rememberUnknown(key, sha string, now time.Time) {
	pfx := keyPrefix(key)
	if pfx == "" {
		return
	}
	if known, err := s.cfg.Store.CredgateCallerKeyPrefixKnown(pfx); err == nil && !known {
		s.keys.markUnknown("pfx:"+pfx, now)
		return
	}
	s.keys.markUnknown("sha:"+sha, now)
}
