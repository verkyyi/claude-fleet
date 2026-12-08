package server

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate/corestore"
)

// What a request costs before its key is known (CRED-GATEWAY.md §7 ⑤b 第 5
// 条, BREAK-IT credgate-unknown-key-flood).

// readCount is a request body that counts the bytes read from it.
type readCount struct {
	r io.Reader
	n *atomic.Int64
}

func (c readCount) Read(p []byte) (int, error) {
	n, err := c.r.Read(p)
	c.n.Add(int64(n))
	return n, err
}

// countingKeys counts the key reads that reach the core's storage.
type countingKeys struct {
	corestore.CallerStore
	n *atomic.Int64
}

func (c countingKeys) CredgateCallerKeyBySHA(sha string) (*corestore.CallerKey, error) {
	c.n.Add(1)
	return c.CallerStore.CredgateCallerKeyBySHA(sha)
}

// serve sends one request straight to the server from src, its body counted.
func serve(srv *Server, path, key, claims, src string, body []byte) (int, string, int64) {
	n := &atomic.Int64{}
	req := httptest.NewRequest(http.MethodPost, path, readCount{bytes.NewReader(body), n})
	req.RemoteAddr = net.JoinHostPort(src, "40000")
	if key != "" {
		req.Header.Set("Authorization", "Bearer "+key)
	}
	if claims != "" {
		req.Header.Set(credgate.ClaimsHeader, claims)
	}
	rec := httptest.NewRecorder()
	srv.ServeHTTP(rec, req)
	var m map[string]any
	_ = json.Unmarshal(rec.Body.Bytes(), &m)
	code, _ := m["code"].(string)
	return rec.Code, code, n.Load()
}

func madeUpKey(prefix string) string {
	return credgate.CallerKeyWord + prefix + "_" + strings.Repeat("x", 40)
}

// TestKeyBeforeBody: on a /v1/gw/ route and on each proxy callback, a
// request with no key, a malformed one, an unknown one, a revoked one or one
// without the route's scope is refused with no byte of its body read; a good
// key's body is read.
func TestKeyBeforeBody(t *testing.T) {
	r := newRig(t)
	hub := r.caller(t, "hub", credgate.AllScopes, hubSubjects, nil)
	gone := r.caller(t, "gone", credgate.AllScopes, hubSubjects, nil)
	if _, err := r.st.RevokeCredgateCallerKey(gone.pfx, r.clk.now()); err != nil {
		t.Fatal(err)
	}
	narrow := r.caller(t, "narrow", []string{credgate.ScopeLease}, credgate.FullRangeSubjects, nil)
	body := bytes.Repeat([]byte(" "), 1<<20) // a megabyte nobody should read
	for _, path := range append([]string{"/v1/gw/revocations/list"}, proxyPaths...) {
		for _, c := range []struct {
			name   string
			key    string
			status int
			code   string
		}{
			{"no key", "", 401, credgate.KeyMissing},
			{"malformed", "fgk_nope", 401, credgate.KeyBad},
			{"unknown", madeUpKey("abcdef01"), 401, credgate.KeyUnknown},
			{"revoked", gone.key, 401, credgate.KeyRevoked},
			{"another scope", narrow.key, 403, "scope"},
		} {
			st, code, read := serve(r.srv, path, c.key, "", "192.0.2.1", body)
			if st != c.status || code != c.code || read != 0 {
				t.Errorf("%s · %s: %d %s, %d bytes read; want %d %s, none read", path, c.name, st, code, read, c.status, c.code)
			}
		}
	}
	// a good key: its body is read (and its claims judged on it)
	st, code, read := serve(r.srv, "/v1/gw/revocations/list", hub.key, "", "192.0.2.1", []byte(`{"args":[]}`))
	if st != http.StatusUnauthorized || code != credgate.ClaimsMissing || read == 0 {
		t.Fatalf("a good key with no claims: %d %s, %d read", st, code, read)
	}
}

// floodRig is a core whose unknown-key share is 5 tries a second, its row
// reads and digest reads counted.
type floodRig struct {
	*rig
	hub     who
	reads   *atomic.Int64 // key rows read
	digests *atomic.Int64 // digest sets read
}

func (f *floodRig) restart(t *testing.T, sources int) {
	t.Helper()
	f.digests = &atomic.Int64{}
	f.srv = New(Config{ID: coreID, Store: f.st, Vault: f.vault, SessionKey: make([]byte, 32), Logf: f.log.logf, Now: f.clk.now,
		KeyTryRate: 1, KeyTryBurst: 5, KeyTrySources: sources})
	f.srv.auth.Store = countingKeys{CallerStore: f.st, n: f.reads}
	read := f.st.CredgateCallerKeyDigests
	f.srv.keyDigests = func() (map[string]string, error) { f.digests.Add(1); return read() }
}

func newFloodRig(t *testing.T, sources int) *floodRig {
	r := newRig(t)
	f := &floodRig{rig: r, hub: r.caller(t, "hub", credgate.AllScopes, hubSubjects, nil), reads: &atomic.Int64{}}
	f.restart(t, sources)
	return f
}

const floodPath = "/v1/gw/revocations/list"

// good sends one signed call with w's key from src: 200, or the test fails.
func (f *floodRig) good(t *testing.T, w who, src string) {
	t.Helper()
	tok := f.sign(w, req{path: floodPath})
	if st, code, _ := serve(f.srv, floodPath, w.key, tok, src, []byte(`{"args":[]}`)); st != http.StatusOK {
		t.Fatalf("%s's key from %s: %d %s; want 200", w.id, src, st, code)
	}
}

// flood sends made-up keys of prefixes no key has from src until the
// source's share is spent (the next one answered 429 key_rate_limited).
func (f *floodRig) flood(t *testing.T, src string, tag string) {
	t.Helper()
	for i := 0; ; i++ {
		st, code, _ := serve(f.srv, floodPath, madeUpKey(fmt.Sprintf("%s%03d", tag, i)), "", src, nil)
		if st == http.StatusTooManyRequests && code == KeyLimited {
			return
		}
		if st != http.StatusUnauthorized || code != credgate.KeyUnknown || i > 50 {
			t.Fatalf("made-up key %d from %s: %d %s; want 401 %s, then 429 %s", i, src, st, code, credgate.KeyUnknown, KeyLimited)
		}
	}
}

// TestUnknownKeyFlood: made-up keys from one address — each one row read
// until the address's tries are spent, then 429 key_rate_limited with no
// read; another address has its own; a made-up secret on a real key's
// prefix is answered without a row read, limited per prefix; none of it
// keeps the real key out.
func TestUnknownKeyFlood(t *testing.T) {
	f := newFloodRig(t, 0)
	before := f.reads.Load()
	f.flood(t, "198.51.100.7", "f100d")
	if got := f.reads.Load() - before; got != 5 {
		t.Fatalf("%d key rows read for a share of 5", got)
	}
	before = f.reads.Load()
	for i := 0; i < 40; i++ {
		if st, code, _ := serve(f.srv, floodPath, madeUpKey(fmt.Sprintf("a%07d", i)), "", "198.51.100.7", nil); st != http.StatusTooManyRequests || code != KeyLimited {
			t.Fatalf("made-up key past the tries: %d %s; want 429 %s", st, code, KeyLimited)
		}
	}
	if got := f.reads.Load(); got != before {
		t.Fatalf("a refused try read a key row: %d, then %d", before, got)
	}
	// the real key, from the flooding address: through
	f.good(t, f.hub, "198.51.100.7")
	// another address: its own tries
	if st, code, _ := serve(f.srv, floodPath, madeUpKey("0ther001"), "", "203.0.113.9", nil); st != http.StatusUnauthorized || code != credgate.KeyUnknown {
		t.Fatalf("another address: %d %s; want 401 %s", st, code, credgate.KeyUnknown)
	}
	// the real key's prefix with made-up secrets: no row read, 401 then 429
	// once the prefix's share is spent — from any address; the real key
	// still opens, at once
	before = f.reads.Load()
	for i := 0; i < 8; i++ {
		wrong := credgate.CallerKeyWord + f.hub.pfx + "_" + strings.Repeat(fmt.Sprint(i), 40)
		st, code, _ := serve(f.srv, floodPath, wrong, "", fmt.Sprintf("203.0.113.%d", 20+i), nil)
		want, wcode := http.StatusUnauthorized, credgate.KeyUnknown
		if i >= 5 {
			want, wcode = http.StatusTooManyRequests, KeyLimited
		}
		if st != want || code != wcode {
			t.Fatalf("made-up secret %d on the real prefix: %d %s; want %d %s", i, st, code, want, wcode)
		}
	}
	if got := f.reads.Load(); got != before {
		t.Fatalf("a made-up secret on a real prefix read a key row: %d, then %d", before, got)
	}
	f.good(t, f.hub, "203.0.113.20")
}

// TestRealKeyThroughFlood: a flood of made-up keys from the address every
// caller shares (the core behind a local TLS proxy) never keeps a real key
// out — the first request after a restart, and a key minted (in another
// process) while the flood runs.
func TestRealKeyThroughFlood(t *testing.T) {
	f := newFloodRig(t, 0)
	const shared = "127.0.0.1"
	f.flood(t, shared, "aaaa0")
	f.restart(t, 0) // the core restarts: no memory of the hub's key
	if !f.srv.keys.loaded || len(f.srv.keys.known) == 0 {
		t.Fatal("the key digests not read at start")
	}
	f.flood(t, shared, "bbbb0")
	f.good(t, f.hub, shared)
	// a key minted while the flood runs: through within KeyKnownMinGap
	proxy := f.caller(t, "proxy2", credgate.AllScopes, hubSubjects, nil)
	f.flood(t, shared, "cccc0")
	f.clk.add(KeyKnownMinGap)
	f.good(t, proxy, shared)
	// the made-up keys keep costing nothing but one digest read a gap
	n := f.digests.Load()
	for i := 0; i < 50; i++ {
		serve(f.srv, floodPath, madeUpKey(fmt.Sprintf("dddd%04d", i)), "", shared, nil)
	}
	if got := f.digests.Load() - n; got > 1 {
		t.Fatalf("%d digest reads within one gap", got)
	}
}

// TestSourceTableFull: the source table full of flooding addresses — a new
// address still gets its tries (the oldest entry is forgotten), and a real
// key from it opens.
func TestSourceTableFull(t *testing.T) {
	f := newFloodRig(t, 3)
	for i := 0; i < 3; i++ {
		f.flood(t, fmt.Sprintf("2001:db8:%d::1", i+1), fmt.Sprintf("e%04d", i)) // oss-ok: a documentation prefix
	}
	if st, code, _ := serve(f.srv, floodPath, madeUpKey("new00001"), "", "2001:db8:99::1", nil); st != http.StatusUnauthorized || code != credgate.KeyUnknown { // oss-ok: a documentation prefix
		t.Fatalf("a new address with the table full: %d %s; want 401 %s", st, code, credgate.KeyUnknown)
	}
	f.good(t, f.hub, "2001:db8:98::1") // oss-ok: a documentation prefix
	if n := len(f.srv.keys.buckets); n > 3 {
		t.Fatalf("%d sources in a table of three", n)
	}
}

// TestKeyLimiterBounded: the source table never grows past its size — a
// full one forgets its idle entries, else its least recently used — and a
// prefix's bucket goes with the prefix.
func TestKeyLimiterBounded(t *testing.T) {
	now := time.Date(2026, 12, 8, 12, 0, 0, 0, time.UTC)
	l := newKeyLimiter(1, 2, 3)
	for i, src := range []string{"a", "b", "c"} {
		if !l.try(src, now.Add(time.Duration(i)*time.Second)) {
			t.Fatalf("source %s refused with room", src)
		}
	}
	if !l.try("d", now.Add(5*time.Second)) {
		t.Fatal("a fourth source refused in a full table")
	}
	if _, kept := l.buckets["a"]; kept || len(l.buckets) != 3 {
		t.Fatalf("the least recently used source kept: %v", l.buckets)
	}
	// a source tried again moves to the front: the next to go is the oldest
	l.try("b", now.Add(6*time.Second))
	l.try("e", now.Add(7*time.Second))
	if _, kept := l.buckets["c"]; kept {
		t.Fatal("c, the least recently used, kept")
	}
	if _, kept := l.buckets["b"]; !kept {
		t.Fatal("b, tried again, forgotten")
	}
	for i := 0; i < 1000; i++ {
		l.try(fmt.Sprintf("s%d", i), now.Add(10*time.Second))
	}
	if len(l.buckets) > 3 {
		t.Fatalf("%d buckets in a table of three", len(l.buckets))
	}
	l.refresh(now, false, func() (map[string]string, error) { return map[string]string{"sha1": "p1"}, nil }, t.Logf)
	l.tryPrefix("p1", now)
	l.refresh(now.Add(KeyKnownRefresh), false, func() (map[string]string, error) { return map[string]string{}, nil }, t.Logf)
	if len(l.pbuckets) != 0 {
		t.Fatalf("a gone prefix's bucket kept: %v", l.pbuckets)
	}
}

// TestMadeUpKeyNotKnown (verification): a key the database has no row for
// never joins the known set — a malformed one (a short secret on a
// well-shaped prefix) is no prefix at all, costs no row read and no try; a
// revoked key, whose row the database has, does join.
func TestMadeUpKeyNotKnown(t *testing.T) {
	f := newFloodRig(t, 0)
	known, prefixes := len(f.srv.keys.known), len(f.srv.keys.prefixes)
	before := f.reads.Load()
	for i := 0; i < 50; i++ {
		short := credgate.CallerKeyWord + fmt.Sprintf("m%07d", i) + "_short"
		if st, code, _ := serve(f.srv, floodPath, short, "", "198.51.100.8", nil); st != http.StatusUnauthorized || code != credgate.KeyBad {
			t.Fatalf("a short secret: %d %s; want 401 %s", st, code, credgate.KeyBad)
		}
	}
	if len(f.srv.keys.known) != known || len(f.srv.keys.prefixes) != prefixes || f.reads.Load() != before {
		t.Fatalf("malformed keys: known %d→%d, prefixes %d→%d, %d rows read", known, len(f.srv.keys.known), prefixes, len(f.srv.keys.prefixes), f.reads.Load()-before)
	}
	gone := f.caller(t, "gone", credgate.AllScopes, hubSubjects, nil)
	if _, err := f.st.RevokeCredgateCallerKey(gone.pfx, f.clk.now()); err != nil {
		t.Fatal(err)
	}
	f.clk.add(KeyKnownRefresh)
	if st, code, _ := serve(f.srv, floodPath, gone.key, "", "198.51.100.8", nil); st != http.StatusUnauthorized || code != credgate.KeyRevoked {
		t.Fatalf("a revoked key: %d %s; want 401 %s", st, code, credgate.KeyRevoked)
	}
	if !f.srv.keys.prefixes[gone.pfx] {
		t.Fatal("a revoked key's prefix is not in the set")
	}
}

// TestKeyLimiterIPv6AndGlobal (verification): an IPv6 source is its /64 —
// changing the address inside it buys no new share; and one global bucket
// bounds unknown keys from every source together: past it a fresh source's
// unknown key is 429, while a real key and a made-up secret on a real prefix
// never meet it.
func TestKeyLimiterIPv6AndGlobal(t *testing.T) {
	f := newFloodRig(t, 0)
	f.flood(t, "2001:db8:5:5::1", "v6a00")                                                                                                                 // oss-ok: a documentation prefix
	if st, code, _ := serve(f.srv, floodPath, madeUpKey("v6b00001"), "", "2001:db8:5:5::2", nil); st != http.StatusTooManyRequests || code != KeyLimited { // oss-ok: a documentation prefix
		t.Fatalf("another address of the same /64: %d %s; want 429 %s", st, code, KeyLimited)
	}
	if st, code, _ := serve(f.srv, floodPath, madeUpKey("v6c00001"), "", "2001:db8:5:6::1", nil); st != http.StatusUnauthorized || code != credgate.KeyUnknown { // oss-ok: a documentation prefix
		t.Fatalf("another /64: %d %s; want 401 %s", st, code, credgate.KeyUnknown)
	}
	// many sources, each within its own share: the global bucket (10 shares
	// of 5) runs out
	g := newFloodRig(t, 0)
	before := g.reads.Load()
	limited := 0
	for i := 0; i < 20; i++ {
		for j := 0; j < 4; j++ {
			st, code, _ := serve(g.srv, floodPath, madeUpKey(fmt.Sprintf("g%02d%05d", i, j)), "", fmt.Sprintf("198.51.100.%d", i+1), nil)
			if st == http.StatusTooManyRequests && code == KeyLimited {
				limited++
			}
		}
	}
	if got := g.reads.Load() - before; got > 5*KeyTryGlobalFactor || limited == 0 {
		t.Fatalf("80 unknown keys from 20 sources: %d rows read, %d limited; want at most %d reads", got, limited, 5*KeyTryGlobalFactor)
	}
	if st, code, _ := serve(g.srv, floodPath, madeUpKey("fresh001"), "", "203.0.113.50", nil); st != http.StatusTooManyRequests || code != KeyLimited {
		t.Fatalf("a fresh source past the global share: %d %s; want 429 %s", st, code, KeyLimited)
	}
	g.good(t, g.hub, "203.0.113.50")
	wrong := credgate.CallerKeyWord + g.hub.pfx + "_" + strings.Repeat("z", 40)
	if st, code, _ := serve(g.srv, floodPath, wrong, "", "203.0.113.51", nil); st != http.StatusUnauthorized || code != credgate.KeyUnknown {
		t.Fatalf("a made-up secret on a real prefix past the global share: %d %s; want 401 %s", st, code, credgate.KeyUnknown)
	}
}

// TestKeyLimitBeforeLoad (verification): while the key digests have never
// been read (unreadable since start), every well-formed key is charged to its
// source as an unknown one is — a flood is held, not one row read past the
// share; a real key from another source opens.
func TestKeyLimitBeforeLoad(t *testing.T) {
	f := newFloodRig(t, 0)
	f.srv.keys = newKeyLimiter(1, 5, 0)
	f.srv.keyDigests = func() (map[string]string, error) { f.digests.Add(1); return nil, errors.New("down") }
	before := f.reads.Load()
	f.flood(t, "198.51.100.9", "pre00")
	for i := 0; i < 20; i++ {
		if st, code, _ := serve(f.srv, floodPath, madeUpKey(fmt.Sprintf("pre1%04d", i)), "", "198.51.100.9", nil); st != http.StatusTooManyRequests || code != KeyLimited {
			t.Fatalf("before the digests load, past the share: %d %s; want 429 %s", st, code, KeyLimited)
		}
	}
	if got := f.reads.Load() - before; got != 5 {
		t.Fatalf("%d key rows read before the digests load, for a share of 5", got)
	}
	if f.srv.keys.loaded {
		t.Fatal("loaded from a reader that fails")
	}
	f.good(t, f.hub, "203.0.113.60")
}
