package api

import (
	"strings"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// A machine's credential route (fleet.cred_route.<machine>): the operator
// sends every session on a TRUSTED machine through the cluster's central
// proxy without taking its trust away. Untrusted already routes central, but
// it also refuses the whole lease — the person's own GitHub token with it —
// and trust gates more than the road (relay passes, joins, desired state).
//
//	central   the lease carries only the person's GitHub row (the core is
//	          asked for nothing else: Claims.LeaseProviders); every Claude /
//	          Codex copy the node still holds is pruned by its next lease;
//	          /v1/node/self (and the roster) say cred_route=central, which the
//	          node's proxy reads to pick the central road
//	""        no key: the lease, the roster and /v1/node/self byte for byte
//	          as before
//
// The machine is matched like trust (sameMachine: the whole name or its first
// label), on the name the endpoint enrolled as AND the name it reports now:
// central is the narrower road, so either name asking for it is enough — a
// node cannot step off it by reporting another hostname.
const (
	// CredRoutePrefix names the per-machine credential route setting.
	CredRoutePrefix = "fleet.cred_route."
	// CredRouteCentral: the machine's sessions take the central proxy.
	CredRouteCentral = "central"
)

// credRouteLeaseProviders is what a central-route machine still leases: the
// person's own GitHub token (gh / git on the machine), never a subscription.
var credRouteLeaseProviders = []string{"github"}

// credRouteOf is the route the settings give any of names: central when a
// key naming one of them says so, else "".
func credRouteOf(settings map[string]string, names ...string) string {
	for k, v := range settings {
		if !strings.HasPrefix(k, CredRoutePrefix) || strings.TrimSpace(v) != CredRouteCentral {
			continue
		}
		key := k[len(CredRoutePrefix):]
		for _, n := range names {
			if n != "" && (sameMachine(n, key) || strings.EqualFold(n, key)) {
				return CredRouteCentral
			}
		}
	}
	return ""
}

// nodeCredRoute is one endpoint's route: its enrolled machine's, or the
// reported host's.
func nodeCredRoute(host string, et store.EndpointTrust, settings map[string]string) string {
	return credRouteOf(settings, enrolledMachine(et), host)
}

// endpointCredRoute reads one endpoint's record and judges it. An unreadable
// record judges by the reported host alone.
func (s *Server) endpointCredRoute(endpointID, host string, settings map[string]string) string {
	et, _ := s.Store.EndpointTrustOf(endpointID)
	return nodeCredRoute(host, et, settings)
}

// credRouteKeep narrows a lease answer to what a central-route machine may
// hold — the hub's own guard beside the claims the core already honoured.
func credRouteKeep(creds []credgate.NodeCredential) []credgate.NodeCredential {
	out := creds[:0:0]
	for _, c := range creds {
		for _, p := range credRouteLeaseProviders {
			if c.Provider == p {
				out = append(out, c)
				break
			}
		}
	}
	return out
}
