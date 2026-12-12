package store

import (
	"errors"
	"testing"
	"time"
)

// RetireEndpointIfQuiet judges the heartbeat in the retire's own transaction:
// a heartbeat at or after the cutoff refuses (nothing retired); a quiet or
// never-heard endpoint is retired (hub-return-own-twin, #5937 L3).
func TestRetireEndpointIfQuiet(t *testing.T) {
	s := taskStore(t)
	now := time.Now().UTC()
	for _, ep := range []string{"heard", "quiet", "never"} {
		if err := s.Enroll(ep, ep, "hash-"+ep); err != nil {
			t.Fatal(err)
		}
	}
	if err := s.NodeConnected("heard", "mini", "root", "test", 1, 5000, now.Add(-30*time.Second)); err != nil {
		t.Fatal(err)
	}
	if err := s.NodeConnected("quiet", "mini", "root", "test", 1, 5000, now.Add(-10*time.Minute)); err != nil {
		t.Fatal(err)
	}
	cut := now.Add(-2 * time.Minute)
	_, err := s.RetireEndpointIfQuiet("heard", "t", "test", now, cut)
	var nq *NotQuietError
	if !errors.As(err, &nq) {
		t.Fatalf("a heard endpoint: %v; want NotQuietError", err)
	}
	if _, err := s.LiveEndpoint("heard"); err != nil {
		t.Fatalf("a refused retire retired it: %v", err)
	}
	for _, ep := range []string{"quiet", "never"} {
		res, err := s.RetireEndpointIfQuiet(ep, "t", "test", now, cut)
		if err != nil || !res.Retired {
			t.Fatalf("%s: %+v %v", ep, res, err)
		}
		if _, err := s.LiveEndpoint(ep); err == nil {
			t.Fatalf("%s still live", ep)
		}
	}
}
