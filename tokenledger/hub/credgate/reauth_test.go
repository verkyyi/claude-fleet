package credgate

import (
	"testing"
	"time"
)

// P1 ③b's login-flow methods, directly on the embedded core.

func TestEmbedReauthMarkAndLift(t *testing.T) {
	f := newFixture(t)
	c := f.put(t, PoolPrincipal, Claude, "p")
	id := f.core.CredentialID(c)
	at := time.Now().UTC().Truncate(time.Second)
	why := QuotaReauthPrefix + "3 in a row"

	// another identity than the read's: nothing marked
	if ok, err := f.core.MarkReauth(PoolPrincipal, Claude, "p", "other-id", why, "hub", at); ok || err != nil {
		t.Fatal(ok, err)
	}
	if ok, err := f.core.MarkReauth(PoolPrincipal, Claude, "p", id, why, "hub", at); !ok || err != nil {
		t.Fatal(ok, err)
	}
	row, _ := f.core.Source(PoolPrincipal, Claude, "p")
	if !row.ReauthRequired || row.RefreshError != why {
		t.Fatalf("%+v", row)
	}
	// already marked, or gone: nothing
	if ok, _ := f.core.MarkReauth(PoolPrincipal, Claude, "p", id, why, "hub", at); ok {
		t.Fatal("marked twice")
	}
	if ok, _ := f.core.MarkReauth(PoolPrincipal, Claude, "gone", id, why, "hub", at); ok {
		t.Fatal("marked a missing row")
	}

	// the quota reader's mark is lifted by a good read, once
	if !f.core.LiftReauth(PoolPrincipal, Claude, "p", "hub", "cleared", at.Add(time.Minute)) {
		t.Fatal("not lifted")
	}
	if f.core.LiftReauth(PoolPrincipal, Claude, "p", "hub", "cleared", at.Add(time.Minute)) {
		t.Fatal("lifted twice")
	}

	// a refresh token the provider refused (not the reader's mark) stays
	if ok, _ := f.core.MarkReauth(PoolPrincipal, Claude, "p", id, "refresh refused", "hub", at); !ok {
		t.Fatal("re-mark")
	}
	if f.core.LiftReauth(PoolPrincipal, Claude, "p", "hub", "cleared", at.Add(time.Minute)) {
		t.Fatal("lifted a provider's refusal")
	}

	// every mark and lift is an audit row on the endpoint
	rows, _ := f.core.AuditLog(PoolPrincipal, 50)
	var n int
	for _, r := range rows {
		if r.Action == CredReauth && r.EndpointID == "hub" {
			n++
		}
	}
	if n != 3 {
		t.Fatalf("%d reauth audit rows; want 3", n)
	}
}

func TestEmbedSpendLoginState(t *testing.T) {
	f := newFixture(t)
	now := time.Now()
	if ok, err := f.core.SpendLoginState("n1", now.Add(time.Minute), now); !ok || err != nil {
		t.Fatal(ok, err)
	}
	if ok, err := f.core.SpendLoginState("n1", now.Add(time.Minute), now); ok || err != nil {
		t.Fatal("spent twice", ok, err)
	}
	if ok, _ := f.core.SpendLoginState("n2", now.Add(time.Minute), now); !ok {
		t.Fatal("another state")
	}
}
