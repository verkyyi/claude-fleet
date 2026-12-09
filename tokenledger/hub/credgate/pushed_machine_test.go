package credgate

import (
	"strings"
	"testing"
)

type mapPolicies map[string]string

func (m mapPolicies) Policy(k string) (string, bool, error) { v, ok := m[k]; return v, ok, nil }
func (m mapPolicies) Policies(prefix string) (map[string]string, error) {
	out := map[string]string{}
	for k, v := range m {
		if strings.HasPrefix(k, prefix) {
			out[k] = v
		}
	}
	return out, nil
}

// TestPushedMachineOfPrefersClaimed (#5881 review round 5, BREAK-IT
// credgate-machine-renamed): one endpoint listed by two m: documents — the
// core judges by the one for the machine the request's claims name; with no
// claims (the proxy's routes), or claims for another endpoint, the first by
// key, as before.
func TestPushedMachineOfPrefersClaimed(t *testing.T) {
	pol := mapPolicies{
		PolicyMachineNS + "a-old": `{"machine":"a-old","endpoints":["e1"]}`,
		PolicyMachineNS + "z-new": `{"machine":"z-new","endpoints":["e1","e2"]}`,
	}
	for _, c := range []struct {
		claims *Claims
		want   string
	}{
		{&Claims{Endpoint: "e1", Machine: "z-new.local"}, "z-new"},
		{&Claims{Endpoint: "e1", Machine: "a-old"}, "a-old"},
		{&Claims{Endpoint: "e1", Machine: "elsewhere"}, "a-old"},
		{&Claims{Endpoint: "e2", Machine: "z-new"}, "a-old"},
		{nil, "a-old"},
	} {
		h := PushedHub(PushedHubDeps{Policies: pol, Claims: c.claims}).(*pushedHub)
		m, err := h.machineOf("e1")
		if err != nil || m == nil || m.Machine != c.want {
			t.Fatalf("claims %+v: %+v %v; want %s", c.claims, m, err, c.want)
		}
	}
}
