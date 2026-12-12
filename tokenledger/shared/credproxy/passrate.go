package credproxy

import (
	"crypto/sha256"
	"encoding/hex"
	"math"
	"strconv"
	"sync"
	"time"
)

// passLimiter is the per-pass limit (claude-fleet#5927): one token bucket per
// session pass, keyed AFTER the pass is resolved — by the pass id the hub (or
// the core) answered — so a pass sent as Authorization: Bearer and the same
// pass sent as X-Api-Key are one bucket, two passes are two, and a made-up
// pass (no id) never makes a bucket of its own (the address limit in front of
// the public road bounds those). In memory, one per replica: N replicas let a
// pass through at up to N × the rate. Rate 0 ⇒ no limiter at all, byte for byte.
type passLimiter struct {
	rate  float64 // tokens a second
	burst float64

	mu    sync.Mutex
	b     map[string]*bucket
	swept time.Time
}

type bucket struct {
	tokens float64
	at     time.Time
}

func newPassLimiter(rate float64, burst int) *passLimiter {
	if rate <= 0 {
		return nil
	}
	if burst < 1 {
		burst = int(math.Ceil(rate))
	}
	return &passLimiter{rate: rate, burst: float64(burst), b: map[string]*bucket{}}
}

// passKey is the bucket a resolved answer spends from ("" = none).
func passKey(res Resolution, pass string) string {
	if res.ID != "" {
		return "id:" + res.ID
	}
	if !res.Valid {
		return "" // not a pass the hub knows: refused below, never bucketed
	}
	sum := sha256.Sum256([]byte(pass))
	return "sum:" + hex.EncodeToString(sum[:])
}

// take spends one token for key at now: ok, or how long until one is there.
func (l *passLimiter) take(key string, now time.Time) (bool, time.Duration) {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.sweep(now)
	b := l.b[key]
	if b == nil {
		b = &bucket{tokens: l.burst, at: now}
		l.b[key] = b
	}
	if d := now.Sub(b.at); d > 0 {
		b.tokens = math.Min(l.burst, b.tokens+d.Seconds()*l.rate)
		b.at = now
	}
	if b.tokens >= 1 {
		b.tokens--
		return true, 0
	}
	return false, time.Duration((1 - b.tokens) / l.rate * float64(time.Second))
}

// sweep drops buckets that have been full again for a while (at most once a minute).
func (l *passLimiter) sweep(now time.Time) {
	if now.Sub(l.swept) < time.Minute {
		return
	}
	l.swept = now
	full := time.Duration(l.burst/l.rate*float64(time.Second)) + time.Minute
	for k, b := range l.b {
		if now.Sub(b.at) > full {
			delete(l.b, k)
		}
	}
}

// retryAfter is a Retry-After value: whole seconds, at least 1.
func retryAfter(d time.Duration) string {
	s := int(math.Ceil(d.Seconds()))
	if s < 1 {
		s = 1
	}
	return strconv.Itoa(s)
}

// PassRateLimited is the code a request over its pass's limit is refused with (429).
const PassRateLimited = "pass_rate_limited"
