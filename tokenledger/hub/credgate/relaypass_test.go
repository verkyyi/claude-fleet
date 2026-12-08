package credgate

import (
	"crypto/ed25519"
	"strings"
	"testing"
	"time"
)

// P1 ③b's relay pass methods, directly on the embedded core.

func TestEmbedRelayPass2(t *testing.T) {
	f := newFixture(t)
	now := time.Now()
	tok, word, exp, err := f.core.MintRelayPass2("mac", "alice", alice, now)
	if err != nil || !strings.HasPrefix(tok, RelayPass2Prefix) || !strings.HasPrefix(word, RelayPass2Word) || !exp.Equal(now.Add(RelayPassTTL)) {
		t.Fatal(tok, word, exp, err)
	}
	c, why := f.core.VerifyRelayPass2(tok, now)
	if why != "" || c.Machine != "mac" || c.Login != "alice" || c.Principal != alice || RelayPass2Word+c.JTI != word {
		t.Fatal(c, why)
	}
	if _, why := f.core.VerifyRelayPass2(tok, exp); why != "relay pass expired" {
		t.Fatal(why)
	}
	if _, why := f.core.VerifyRelayPass2("frl1.x", now); why != "not a relay pass" {
		t.Fatal(why)
	}
	_, other, _ := ed25519.GenerateKey(nil)
	forged := SignRelayPass2(*c, other)
	if _, why := f.core.VerifyRelayPass2(forged, now); why != "bad relay pass signature" {
		t.Fatal(why)
	}

	// a rotation: the retiring key's passes still verify
	d := f.core.(embedded).d
	d.SignPubPrev, d.SignKey = d.SignKey.Public().(ed25519.PublicKey), other
	rotated := EmbedWith(d)
	if _, why := rotated.VerifyRelayPass2(tok, now); why != "" {
		t.Fatal("the retiring key's pass:", why)
	}
	// no key: off
	d.SignKey = nil
	if _, why := EmbedWith(d).VerifyRelayPass2(tok, now); why != "relay passes v2 are off on this hub" {
		t.Fatal(why)
	}
}
