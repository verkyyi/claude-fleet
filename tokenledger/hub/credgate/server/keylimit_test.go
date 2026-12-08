package server

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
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
	req.RemoteAddr = src + ":40000"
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

// TestUnknownKeyFlood: made-up keys from one address — each new one a
// database read until the address's tries are spent, then 429
// key_rate_limited with no read; the same made-up key, or any key of a
// prefix no key has, answered from memory; another address, and a key the
// database has from the flooding address, go on; a real key's prefix with a
// wrong secret never shuts the real key out.
func TestUnknownKeyFlood(t *testing.T) {
	r := newRig(t)
	hub := r.caller(t, "hub", credgate.AllScopes, hubSubjects, nil)
	r.srv = New(Config{ID: coreID, Store: r.st, Vault: r.vault, SessionKey: make([]byte, 32), Logf: r.log.logf, Now: r.clk.now,
		KeyTryRate: 1, KeyTryBurst: 5})
	reads := &atomic.Int64{}
	r.srv.auth.Store = countingKeys{CallerStore: r.st, n: reads}
	path := "/v1/gw/revocations/list"
	good := func(src string) {
		t.Helper()
		tok := r.sign(hub, req{path: path})
		if st, code, _ := serve(r.srv, path, hub.key, tok, src, []byte(`{"args":[]}`)); st != http.StatusOK {
			t.Fatalf("the hub's key from %s: %d %s", src, st, code)
		}
	}
	good("192.0.2.50") // the hub's key is known before the flood (elsewhere)

	for i := 0; i < 5; i++ {
		if st, code, _ := serve(r.srv, path, madeUpKey(fmt.Sprintf("f100d%03d", i)), "", "198.51.100.7", nil); st != 401 || code != credgate.KeyUnknown {
			t.Fatalf("made-up key %d: %d %s; want 401 %s", i, st, code, credgate.KeyUnknown)
		}
	}
	before := reads.Load()
	for i := 5; i < 50; i++ {
		if st, code, _ := serve(r.srv, path, madeUpKey(fmt.Sprintf("f100d%03d", i)), "", "198.51.100.7", nil); st != http.StatusTooManyRequests || code != KeyLimited {
			t.Fatalf("made-up key %d past the tries: %d %s; want 429 %s", i, st, code, KeyLimited)
		}
	}
	if got := reads.Load(); got != before {
		t.Fatalf("a refused try read the database: %d reads, then %d", before, got)
	}
	// a key the database has, from the flooding address: through
	good("198.51.100.7")
	// another address: its own tries
	if st, code, _ := serve(r.srv, path, madeUpKey("0ther001"), "", "203.0.113.9", nil); st != 401 || code != credgate.KeyUnknown {
		t.Fatalf("another address: %d %s", st, code)
	}
	// the same made-up key, and other keys of its prefix: from memory
	before = reads.Load()
	for i := 0; i < 20; i++ {
		k := madeUpKey("0ther001")
		if i%2 == 1 {
			k = credgate.CallerKeyWord + "0ther001_" + strings.Repeat(fmt.Sprint(i%10), 40)
		}
		if st, code, _ := serve(r.srv, path, k, "", "203.0.113.9", nil); st != 401 || code != credgate.KeyUnknown {
			t.Fatalf("a remembered prefix (%d): %d %s", i, st, code)
		}
	}
	if got := reads.Load(); got != before {
		t.Fatalf("a remembered unknown key read the database: %d reads, then %d", before, got)
	}
	// the real key's prefix with a wrong secret: remembered by its digest
	// only — the real key still opens, at once, from any address
	wrong := credgate.CallerKeyWord + hub.pfx + "_" + strings.Repeat("z", 40)
	if st, code, _ := serve(r.srv, path, wrong, "", "203.0.113.10", nil); st != 401 || code != credgate.KeyUnknown {
		t.Fatalf("a wrong secret on a real prefix: %d %s", st, code)
	}
	good("203.0.113.10")
	// the memory runs out: read again
	r.clk.add(KeyUnknownTTL + time.Second)
	before = reads.Load()
	serve(r.srv, path, madeUpKey("0ther001"), "", "203.0.113.9", nil)
	if reads.Load() != before+1 {
		t.Fatalf("a forgotten unknown key was not read again")
	}
}

// TestKeyLimiterBounded: the limiter's tables are bounded and their entries
// expire — a full source table refuses a new source's tries until an entry
// has been idle KeyTryIdle; the memories never grow past keyMemoMax.
func TestKeyLimiterBounded(t *testing.T) {
	now := time.Date(2026, 12, 8, 12, 0, 0, 0, time.UTC)
	l := newKeyLimiter(1, 2, 3)
	for _, src := range []string{"a", "b", "c"} {
		if !l.try(src, now) {
			t.Fatalf("source %s refused with room", src)
		}
	}
	if l.try("d", now) {
		t.Fatal("a fourth source in a table of three")
	}
	if !l.try("a", now) {
		t.Fatal("a known source refused with tries left")
	}
	if l.try("d", now.Add(KeyTryIdle/2)) {
		t.Fatal("no entry idle yet, still taken")
	}
	if !l.try("d", now.Add(KeyTryIdle+time.Second)) {
		t.Fatal("a new source refused after the others went idle")
	}
	if len(l.buckets) > 3 {
		t.Fatalf("%d buckets in a table of three", len(l.buckets))
	}
	for i := 0; i < 3*keyMemoMax; i++ {
		l.markUnknown(fmt.Sprintf("sha:%d", i), now)
		l.markGood(fmt.Sprintf("g%d", i), now)
	}
	if len(l.unknown) > keyMemoMax || len(l.good) > keyMemoMax {
		t.Fatalf("memories past their bound: %d unknown, %d good", len(l.unknown), len(l.good))
	}
}
