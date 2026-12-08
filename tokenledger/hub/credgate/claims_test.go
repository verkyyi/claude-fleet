package credgate

import (
	"crypto/ed25519"
	"crypto/rand"
	"strings"
	"testing"
	"time"
)

func testSigner(t *testing.T) (ed25519.PublicKey, ed25519.PrivateKey) {
	t.Helper()
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	return pub, priv
}

func TestClaimsSignVerify(t *testing.T) {
	pub, priv := testSigner(t)
	_, other := testSigner(t)
	now := time.Unix(1_800_000_000, 0)
	bh := RequestHash("POST", "/v1/gw/passes", []byte(`{"a":1}`))
	base := Claims{Iss: "hub", Aud: "core-1", Iat: now.Unix(), Exp: now.Unix() + 60, JTI: "n1", Act: ActMint, BH: bh, Sub: "gh:1"}
	want := ClaimsCheck{Pub: pub, Iss: "hub", Aud: "core-1", Act: ActMint, BH: bh, Now: now}
	sign := func(k ed25519.PrivateKey, c Claims) string {
		tok, err := SignClaims(k, c)
		if err != nil {
			t.Fatal(err)
		}
		return tok
	}
	tok := sign(priv, base)
	if !strings.HasPrefix(tok, ClaimsPrefix) {
		t.Fatal(tok)
	}
	got, err := VerifyClaims(tok, want)
	if err != nil || got.Sub != "gh:1" || got.JTI != "n1" {
		t.Fatal(got, err)
	}
	mod := func(f func(*Claims)) Claims { c := base; f(&c); return c }
	for _, tc := range []struct {
		name string
		tok  string
		w    func(*ClaimsCheck)
		code string
	}{
		{"empty", "", nil, ClaimsMissing},
		{"garbage", "fga1.???.???", nil, ClaimsMalformed},
		{"no prefix", strings.TrimPrefix(tok, "fga1."), nil, ClaimsMalformed},
		{"other key", sign(other, base), nil, ClaimsSignature},
		{"tampered", tok[:len(ClaimsPrefix)+3] + "A" + tok[len(ClaimsPrefix)+4:], nil, ""},
		{"issuer", tok, func(w *ClaimsCheck) { w.Iss = "svc" }, ClaimsIssuer},
		{"audience", sign(priv, mod(func(c *Claims) { c.Aud = "core-2" })), nil, ClaimsAudience},
		{"too long", sign(priv, mod(func(c *Claims) { c.Exp = c.Iat + 121 })), nil, ClaimsTooLong},
		{"no iat", sign(priv, mod(func(c *Claims) { c.Iat = 0 })), nil, ClaimsTooLong},
		{"expired", tok, func(w *ClaimsCheck) { w.Now = now.Add(91 * time.Second) }, ClaimsExpired},
		{"future", tok, func(w *ClaimsCheck) { w.Now = now.Add(-31 * time.Second) }, ClaimsExpired},
		{"action", tok, func(w *ClaimsCheck) { w.Act = ActLease }, ClaimsAction},
		{"body", tok, func(w *ClaimsCheck) { w.BH = RequestHash("POST", "/v1/gw/passes", []byte(`{"a":2}`)) }, ClaimsBody},
		{"route", tok, func(w *ClaimsCheck) { w.BH = RequestHash("POST", "/v1/gw/leases", []byte(`{"a":1}`)) }, ClaimsBody},
		{"no jti", sign(priv, mod(func(c *Claims) { c.JTI = "" })), nil, ClaimsMalformed},
	} {
		w := want
		if tc.w != nil {
			tc.w(&w)
		}
		_, err := VerifyClaims(tc.tok, w)
		if err == nil {
			t.Fatalf("%s: verified", tc.name)
		}
		if tc.code != "" && ClaimsCode(err) != tc.code {
			t.Fatalf("%s: %v; want %s", tc.name, err, tc.code)
		}
		if strings.Contains(err.Error(), tok) || strings.Contains(err.Error(), "gh:1") {
			t.Fatalf("%s: the error quotes the claim: %v", tc.name, err)
		}
	}
	// within the skew either side
	for _, d := range []time.Duration{-29 * time.Second, 89 * time.Second} {
		w := want
		w.Now = now.Add(d)
		if _, err := VerifyClaims(tok, w); err != nil {
			t.Fatalf("skew %s: %v", d, err)
		}
	}
}

func TestClaimsReplay(t *testing.T) {
	var r Replay
	now := time.Unix(1_800_000_000, 0)
	c := Claims{Iss: "hub", JTI: "x", Iat: now.Unix(), Exp: now.Unix() + 120}
	if !r.Spend(c, now) {
		t.Fatal("first spend refused")
	}
	if r.Spend(c, now.Add(time.Second)) {
		t.Fatal("replay accepted")
	}
	// kept for at least 2×TTL: still refused just before
	if r.Spend(c, now.Add(2*MaxClaimsTTL-time.Second)) {
		t.Fatal("replay accepted inside 2×TTL")
	}
	// another issuer's nonce is its own
	if !r.Spend(Claims{Iss: "svc", JTI: "x", Iat: c.Iat, Exp: c.Exp}, now) {
		t.Fatal("another issuer's jti refused")
	}
	// a full cache refuses live entries, forgets dead ones
	small := Replay{Max: 2}
	small.Spend(Claims{Iss: "a", JTI: "1", Exp: now.Unix() + 10}, now)
	small.Spend(Claims{Iss: "a", JTI: "2", Exp: now.Unix() + 10}, now)
	if small.Spend(Claims{Iss: "a", JTI: "3", Exp: now.Unix() + 10}, now) {
		t.Fatal("full cache accepted")
	}
	if !small.Spend(Claims{Iss: "a", JTI: "3", Exp: now.Unix() + 10}, now.Add(time.Hour)) {
		t.Fatal("expired entries not pruned")
	}
}
