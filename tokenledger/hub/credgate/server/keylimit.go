package server

import (
	"container/list"
	"net"
	"net/http"
	"strings"
	"sync"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
)

// What a request costs before its key is known (CRED-GATEWAY.md §7 ⑤b 第 5
// 条, and the ⑤b review): the key is checked before the body is read, so a
// request with no key or an unknown one never has its body read; and the core
// keeps the digests of every key its database has in memory — loaded at
// start, read again every KeyKnownRefresh, and at most once every
// KeyKnownMinGap when a digest it does not hold arrives — so:
//
//   - a key the database has never meets the limiter: one row read (KeyAuth
//     keeps it for CallerKeyTTL) and through, the first request after a
//     restart included, whatever floods its source address;
//   - a made-up secret on a real key's prefix costs no row read: 401
//     key_unknown, that prefix limited (429 key_rate_limited past its share);
//   - a key of a prefix no key has costs one row read, its source address
//     limited (429 past its share): a key minted since the last read opens,
//     and is held with the rest.
//
// The limiter's tables are bounded; a full source table forgets its least
// recently used entry (a list, O(1)) rather than refusing a new source. An
// IPv6 source is its /64 (one host holds a whole /64). Above every source,
// one global bucket (KeyTryGlobalFactor × a source's share) bounds the row
// reads unknown keys cost however many sources send them: past it every
// key of a prefix no key has is 429 — a key the database has, and a real
// prefix, never touch it.

// KeyLimited (429) is a source address — or a real key's prefix — past its
// share of unknown-key tries.
const KeyLimited = "key_rate_limited"

// The defaults of the unknown-key limiter (Config overrides the first three).
const (
	// DefaultKeyTryRate / DefaultKeyTryBurst: tries per second a source
	// address (or a prefix) may make with a key the core does not have, and
	// how many at once — far above a caller misconfigured, far below a flood.
	DefaultKeyTryRate  = 20.0
	DefaultKeyTryBurst = 200
	// DefaultKeyTrySources bounds the limiter's source table; full, it
	// forgets its least recently used source.
	DefaultKeyTrySources = 4096
	// KeyTryGlobalFactor: the global bucket's rate and burst, in sources'
	// shares (20/s and 200 a source by default: 200/s, 2000 at once).
	KeyTryGlobalFactor = 10
	// KeyKnownRefresh is how old the key digests may be before any request
	// reads them again; KeyKnownMinGap the least time between two reads
	// asked for by an unknown digest (a key minted by `ccquota credgate key
	// mint`, another process, opens within it).
	KeyKnownRefresh = 10 * time.Second
	KeyKnownMinGap  = time.Second
)

type keyBucket struct {
	tokens float64
	last   time.Time
}

type srcBucket struct {
	src string
	b   keyBucket
}

// keyLimiter is the unknown-key limiter: per-source buckets for keys of a
// prefix no key has, per-prefix buckets for made-up secrets on a real
// prefix, and the digests of every key the database has.
type keyLimiter struct {
	rate    float64
	burst   float64
	sources int

	mu       sync.Mutex
	buckets  map[string]*list.Element // source (an IPv6 one's /64) → its *srcBucket in lru
	lru      *list.List               // front = most recently tried
	global   keyBucket                // every source's unknown keys together
	pbuckets map[string]*keyBucket    // a real prefix → bucket (bounded by the keys there are)
	known    map[string]string        // key SHA-256 → prefix
	prefixes map[string]bool
	loaded   bool
	loadedAt time.Time // the last read, ok or not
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
		buckets: map[string]*list.Element{}, lru: list.New(), global: keyBucket{tokens: float64(burst) * KeyTryGlobalFactor},
		pbuckets: map[string]*keyBucket{},
		known:    map[string]string{}, prefixes: map[string]bool{}}
}

// refresh reads the key digests again when they are older than KeyKnownRefresh
// — or, with eager (an unknown digest asked), older than KeyKnownMinGap. A
// read that fails keeps the last set (logf says so); none ever read: loaded
// stays false and every key goes to the database as before the set.
func (l *keyLimiter) refresh(now time.Time, eager bool, read func() (map[string]string, error), logf func(string, ...any)) {
	if read == nil {
		return
	}
	l.mu.Lock()
	age := now.Sub(l.loadedAt)
	due := !l.loaded && age >= KeyKnownMinGap || age >= KeyKnownRefresh || eager && age >= KeyKnownMinGap || age < 0
	if !due {
		l.mu.Unlock()
		return
	}
	l.loadedAt = now
	l.mu.Unlock()
	known, err := read()
	if err != nil {
		logf("credgate: the caller key digests: %s", errLine(err))
		return
	}
	prefixes := make(map[string]bool, len(known))
	for _, p := range known {
		prefixes[p] = true
	}
	l.mu.Lock()
	l.known, l.prefixes, l.loaded = known, prefixes, true
	for p := range l.pbuckets {
		if !prefixes[p] {
			delete(l.pbuckets, p)
		}
	}
	l.mu.Unlock()
}

// lookup says whether the set was ever loaded, whether sha is a key the
// database has, and whether prefix is a real key's.
func (l *keyLimiter) lookup(sha, prefix string) (loaded, key, realPrefix bool) {
	l.mu.Lock()
	defer l.mu.Unlock()
	_, key = l.known[sha]
	return l.loaded, key, l.prefixes[prefix]
}

// take spends one try of b (refilled at the limiter's rate).
func (l *keyLimiter) take(b *keyBucket, now time.Time) bool {
	return l.takeScaled(b, now, 1)
}

// takeScaled spends one try of b, refilled at f × the limiter's rate up to f
// × its burst.
func (l *keyLimiter) takeScaled(b *keyBucket, now time.Time, f float64) bool {
	if b.last.IsZero() {
		b.last = now
	}
	if d := now.Sub(b.last); d > 0 {
		b.tokens += d.Seconds() * l.rate * f
		if b.tokens > l.burst*f {
			b.tokens = l.burst * f
		}
	}
	b.last = now
	if b.tokens < 1 {
		return false
	}
	b.tokens--
	return true
}

// try spends one of src's tries, then one of the global bucket's; false =
// past either share. A full table forgets its least recently used source: a
// new source is never refused for want of room.
func (l *keyLimiter) try(src string, now time.Time) bool {
	l.mu.Lock()
	defer l.mu.Unlock()
	var sb *srcBucket
	if e, ok := l.buckets[src]; ok {
		l.lru.MoveToFront(e)
		sb = e.Value.(*srcBucket)
	} else {
		if l.lru.Len() >= l.sources {
			old := l.lru.Back()
			l.lru.Remove(old)
			delete(l.buckets, old.Value.(*srcBucket).src)
		}
		sb = &srcBucket{src: src, b: keyBucket{tokens: l.burst, last: now}}
		l.buckets[src] = l.lru.PushFront(sb)
	}
	return l.take(&sb.b, now) && l.takeScaled(&l.global, now, KeyTryGlobalFactor)
}

// add puts a key the database answered for into the set.
func (l *keyLimiter) add(sha, prefix string) {
	l.mu.Lock()
	defer l.mu.Unlock()
	if !l.loaded {
		return
	}
	l.known[sha] = prefix
	l.prefixes[prefix] = true
}

// tryPrefix spends one of a real prefix's tries (a made-up secret on it).
func (l *keyLimiter) tryPrefix(prefix string, now time.Time) bool {
	l.mu.Lock()
	defer l.mu.Unlock()
	b, ok := l.pbuckets[prefix]
	if !ok {
		b = &keyBucket{tokens: l.burst, last: now}
		l.pbuckets[prefix] = b
	}
	return l.take(b, now)
}

// sourceOf is the request's source address (its host, no port).
func sourceOf(r *http.Request) string {
	if h, _, err := net.SplitHostPort(r.RemoteAddr); err == nil {
		return h
	}
	return r.RemoteAddr
}

// limitSource is the source a try is counted against: an IPv4 address, or
// an IPv6 address's /64; anything else as it is.
func limitSource(addr string) string {
	ip := net.ParseIP(addr)
	if ip == nil || ip.To4() != nil {
		return addr
	}
	return (&net.IPNet{IP: ip.Mask(net.CIDRMask(64, 128)), Mask: net.CIDRMask(64, 128)}).String()
}

// keySource is the address a key try is counted against: the request's own,
// or — from a trusted proxy in front of TLS — the address that proxy appended
// last to X-Forwarded-For (anything before it the client could have written;
// the proxy must OVERWRITE the header, the checklist in CRED-GATEWAY.md §7).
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

// keyPrefix is a well-formed caller key's prefix, else "" — the same rule
// KeyAuth reads a key by (a made-up key of any other shape costs no row read).
func keyPrefix(key string) string { return credgate.KeyPrefix(key) }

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
// why not. A well-formed key the database has goes straight to KeyAuth; a
// made-up secret on a real prefix is answered without a row read after a try
// of that prefix; a key of a prefix no key has spends a try of its source
// address, then KeyAuth reads it.
func (s *Server) keyCaller(r *http.Request) (*callerKey, int, string) {
	now := s.cfg.Now()
	key := bearer(r)
	if pfx := keyPrefix(key); pfx != "" {
		sha := credgate.KeySHA(key)
		s.keys.refresh(now, false, s.keyDigests, s.cfg.Logf)
		loaded, known, realPrefix := s.keys.lookup(sha, pfx)
		if loaded && !known {
			// minted since the last read? read again (at most once a gap)
			s.keys.refresh(now, true, s.keyDigests, s.cfg.Logf)
			loaded, known, realPrefix = s.keys.lookup(sha, pfx)
		}
		switch {
		case !loaded:
			// the digests were never read (the database is down): KeyAuth
			// answers, as it would have anyway
		case known:
		case realPrefix:
			if !s.keys.tryPrefix(pfx, now) {
				return nil, http.StatusTooManyRequests, KeyLimited
			}
			return nil, http.StatusUnauthorized, credgate.KeyUnknown
		default:
			// a prefix no key has (as of the last read, at most KeyKnownMinGap
			// ago): one row read, the source's try spent — a key minted
			// within the gap opens, a flood of made-up ones is held per source
			if !s.keys.try(limitSource(s.keySource(r)), now) {
				return nil, http.StatusTooManyRequests, KeyLimited
			}
		}
	}
	caller, k, err := s.auth.Authenticate(key, now)
	// only a key whose row the database answered (valid, revoked, expired,
	// its caller disabled) joins the set — never a malformed or unknown one
	if code := credgate.KeyCode(err); err == nil || code == credgate.KeyRevoked || code == credgate.KeyExpired || code == credgate.KeyDisabled {
		if pfx := keyPrefix(key); pfx != "" {
			s.keys.add(credgate.KeySHA(key), pfx) // the database has its row
		}
	}
	if err != nil {
		code := credgate.KeyCode(err)
		if code == "" {
			s.cfg.Logf("credgate: %q %q key check: %s", r.Method, r.URL.Path, errLine(err))
			code = "key_unreadable"
		}
		return nil, http.StatusUnauthorized, code
	}
	return &callerKey{caller: caller, key: k}, 0, ""
}
