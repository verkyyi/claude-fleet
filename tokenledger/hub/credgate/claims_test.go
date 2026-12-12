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

func TestReplayUntil(t *testing.T) {
	now := time.Unix(1_800_000_000, 0)
	c := Claims{Iss: "hub", JTI: "x", Iat: now.Unix(), Exp: now.Unix() + 120}
	// past exp + skew, and at least 2×TTL
	if got := ReplayUntil(c, now); !got.Equal(now.Add(2 * MaxClaimsTTL)) {
		t.Fatalf("until %v", got)
	}
	c.Exp = now.Unix() + 1000
	if got := ReplayUntil(c, now); !got.Equal(time.Unix(c.Exp, 0).Add(ClaimsSkew)) {
		t.Fatalf("a long exp: until %v", got)
	}
}

// A lease narrowed to some providers (the hub's fleet.cred_route.<machine>)
// carries lease_providers through the signature; every other lease's claims
// do not name the field at all — so a core older than it, which refuses an
// unknown field, still verifies them.
func TestClaimsLeaseProviders(t *testing.T) {
	pub, priv := testSigner(t)
	now := time.Unix(1_800_000_000, 0)
	bh := RequestHash("POST", "/v1/gw/leases", nil)
	c := Claims{Iss: "hub", Aud: "core-1", Iat: now.Unix(), Exp: now.Unix() + 60, JTI: "n1", Act: ActLease, BH: bh, Sub: "gh:1"}
	want := ClaimsCheck{Pub: pub, Iss: "hub", Aud: "core-1", Act: ActLease, BH: bh, Now: now}
	plain, err := SignClaims(priv, c)
	if err != nil {
		t.Fatal(err)
	}
	body, _, _, err := splitClaims(plain)
	if err != nil {
		t.Fatal(err)
	}
	if body.LeaseProviders != nil {
		t.Fatalf("unnarrowed claims carry lease_providers: %+v", body)
	}
	if raw, _ := b64.DecodeString(strings.SplitN(strings.TrimPrefix(plain, ClaimsPrefix), ".", 2)[0]); strings.Contains(string(raw), "lease_providers") {
		t.Fatalf("unnarrowed claims name the field: %s", raw)
	}
	c.LeaseProviders = []string{"github"}
	tok, err := SignClaims(priv, c)
	if err != nil {
		t.Fatal(err)
	}
	got, err := VerifyClaims(tok, want)
	if err != nil || len(got.LeaseProviders) != 1 || got.LeaseProviders[0] != "github" {
		t.Fatal(got, err)
	}
}
