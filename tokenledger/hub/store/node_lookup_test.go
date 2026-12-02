package store

import (
	"fmt"
	"reflect"
	"testing"
	"time"
)

// Node and NodesOf answer exactly Nodes' rows for one endpoint, or one login
// on one machine — a retired endpoint is not on the roster either way — by
// reading those rows alone (claude-fleet#5749).
func TestNodeLookupsMatchTheRoster(t *testing.T) {
	s := newStoreFrom(t, "fleet", (*Store).EnsureNodes)
	at := time.Now().UTC().Truncate(time.Second)
	for i, n := range []struct{ host, user string }{
		{"mac-a", "alice"}, {"mac-a", "alice"}, {"mac-a", "bob"}, {"Mac-A", "alice"}, {"mac-b", "alice"},
	} {
		id := fmt.Sprintf("ep_%d", i)
		if err := s.Enroll(id, id, "hash-"+id); err != nil {
			t.Fatal(err)
		}
		if err := s.NodeConnected(id, n.host, n.user, "v1", 5, 1000, at); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := s.RetireEndpoint("ep_1"); err != nil {
		t.Fatal(err)
	}
	all, err := s.Nodes()
	if err != nil {
		t.Fatal(err)
	}
	if len(all) != 4 {
		t.Fatalf("roster has %d rows, want 4 (one retired)", len(all))
	}
	for _, want := range all {
		got, err := s.Node(want.EndpointID)
		if err != nil || got == nil || !reflect.DeepEqual(*got, want) {
			t.Fatalf("Node(%s) = %+v %v, want %+v", want.EndpointID, got, err, want)
		}
	}
	for _, id := range []string{"ep_1", "ep_none"} {
		if got, err := s.Node(id); err != nil || got != nil {
			t.Fatalf("Node(%s) = %+v %v, want none", id, got, err)
		}
	}
	for _, q := range []struct{ host, user string }{{"mac-a", "alice"}, {"Mac-A", "alice"}, {"mac-a", "bob"}, {"mac-c", "alice"}} {
		var want []Node
		for _, n := range all {
			if n.Hostname == q.host && n.OSUser == q.user {
				want = append(want, n)
			}
		}
		got, err := s.NodesOf(q.host, q.user)
		if err != nil {
			t.Fatal(err)
		}
		if len(got) != len(want) || (len(want) > 0 && !reflect.DeepEqual(got, want)) {
			t.Fatalf("NodesOf(%s, %s) = %+v, want %+v", q.host, q.user, got, want)
		}
	}
}
