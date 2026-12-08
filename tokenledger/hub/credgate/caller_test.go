package credgate

import (
	"errors"
	"strings"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate/corestore"
)

func TestCallerKeys(t *testing.T) {
	f := newFixture(t)
	now := time.Now().UTC().Truncate(time.Second)
	if err := f.st.PutCredgateCaller(corestore.Caller{ID: "hub", Name: "hub", Scopes: AllScopes, Subjects: []string{"p:*"}, Enabled: true}, now); err != nil {
		t.Fatal(err)
	}
	key, k, err := MintCallerKey(f.st, "hub", nil, now)
	if err != nil {
		t.Fatal(err)
	}
	if p, ok := splitKey(key); !ok || p != k.Prefix || !strings.HasPrefix(key, "fgk_"+k.Prefix+"_") {
		t.Fatalf("key shape %q (prefix %q)", key, k.Prefix)
	}
	// only the digest and the prefix are stored
	rows, _ := f.st.CredgateCallerKeys("hub")
	if len(rows) != 1 || rows[0].SHA256 != KeySHA(key) || strings.Contains(rows[0].SHA256, key) {
		t.Fatalf("stored %+v", rows)
	}
	auth := &KeyAuth{Store: f.st}
	c, _, err := auth.Authenticate(key, now)
	if err != nil || c.ID != "hub" {
		t.Fatal(c, err)
	}
	for _, tc := range []struct{ key, code string }{
		{"", KeyMissing},
		{"fgk_short", KeyBad},
		{"Bearer " + key, KeyBad},
		{key[:len(key)-1] + "X", KeyUnknown},
		{"fgk_abcdefgh_" + strings.Repeat("A", 43), KeyUnknown},
	} {
		if _, _, err := auth.Authenticate(tc.key, now); KeyCode(err) != tc.code {
			t.Fatalf("%q: %v; want %s", tc.key, err, tc.code)
		}
		if _, _, err := auth.Authenticate(tc.key, now); err != nil && tc.key != "" && strings.Contains(err.Error(), tc.key) {
			t.Fatal("the error quotes the key")
		}
	}
	// a second key: the limit is two live
	key2, _, err := MintCallerKey(f.st, "hub", nil, now)
	if err != nil {
		t.Fatal(err)
	}
	if _, _, err := MintCallerKey(f.st, "hub", nil, now); !errors.Is(err, corestore.ErrCallerKeyLimit) {
		t.Fatalf("third live key: %v", err)
	}
	// revoked: refused once the believed answer is older than the TTL
	if ok, err := f.st.RevokeCredgateCallerKey(k.Prefix, now); !ok || err != nil {
		t.Fatal(ok, err)
	}
	if _, _, err := auth.Authenticate(key, now.Add(CallerKeyTTL)); KeyCode(err) != KeyRevoked {
		t.Fatalf("revoked key after the TTL: %v", err)
	}
	if _, _, err := (&KeyAuth{Store: f.st}).Authenticate(key, now); KeyCode(err) != KeyRevoked {
		t.Fatalf("revoked key, fresh cache: %v", err)
	}
	if _, _, err := auth.Authenticate(key2, now); err != nil {
		t.Fatalf("the other key: %v", err)
	}
	// with one revoked, a new one may be minted; expiry is honoured
	exp := now.Add(time.Minute)
	key3, _, err := MintCallerKey(f.st, "hub", &exp, now)
	if err != nil {
		t.Fatal(err)
	}
	if _, _, err := auth.Authenticate(key3, now); err != nil {
		t.Fatal(err)
	}
	if _, _, err := (&KeyAuth{Store: f.st}).Authenticate(key3, exp); KeyCode(err) != KeyExpired {
		t.Fatalf("expired: %v", err)
	}
	// a disabled caller's keys open nothing
	if err := f.st.PutCredgateCaller(corestore.Caller{ID: "hub", Name: "hub", Enabled: false}, now); err != nil {
		t.Fatal(err)
	}
	if _, _, err := (&KeyAuth{Store: f.st}).Authenticate(key2, now); KeyCode(err) != KeyDisabled {
		t.Fatalf("disabled: %v", err)
	}
}

func TestCallerSubjects(t *testing.T) {
	hub := &corestore.Caller{ID: "hub", Subjects: []string{"p:*", "org:*", "svc:*", "m:*"}}
	svc := &corestore.Caller{ID: "space", Subjects: []string{"svc:space", "svc:space/*"}}
	for _, tc := range []struct {
		c    *corestore.Caller
		sub  string
		want bool
	}{
		{hub, "p:gh:1", true}, {hub, "org:acme", true}, {hub, "svc:x", true}, {hub, "c:hub", true},
		{hub, "p:", false}, {hub, "c:space", false}, {hub, "x:1", false}, {hub, "", false},
		{svc, "svc:space", true}, {svc, "svc:space/t1", true}, {svc, "svc:spacey", false},
		{svc, "svc:other", false}, {svc, "p:gh:1", false}, {svc, "c:space", true},
	} {
		if got := MaySign(tc.c, tc.sub); got != tc.want {
			t.Errorf("%s may sign %q = %v", tc.c.ID, tc.sub, got)
		}
	}
	got := ClaimsSubjects(Claims{Sub: "gh:1", Machine: "Mac-A", Policies: []string{"m:mac-a"}, Budgets: []string{"org:acme"}})
	if strings.Join(got, " ") != "p:gh:1 m:mac-a m:mac-a org:acme" {
		t.Fatal(got)
	}
	if got := ClaimsSubjects(Claims{Sub: "svc:space", Svc: "svc:space", Tenant: "t1"}); strings.Join(got, " ") != "svc:space svc:space svc:space/t1" {
		t.Fatal(got)
	}
}
