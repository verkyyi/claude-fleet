package api

import (
	"context"
	"net/http"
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
//	          Codex copy the node still holds is pruned by its next lease —
//	          the write wakes every node to lease at once (BroadcastCreds);
//	          /v1/node/self (and the roster) say cred_route=central
//	""        no key: the lease, the roster and /v1/node/self byte for byte
//	          as before
//
// It is the WHOLE machine: every login on it (every endpoint enrolled as or
// reporting that name) switches together; other machines and their logins
// are untouched.
//
// The node's own proxy does not read cred_route yet (M2 of the simpler-target
// plan): until it does, a central machine would lose its subscription copies
// while its proxy still sends sessions direct — every session fails. So the
// hub refuses to set central until credRouteNodeReads (M2 turns it on); ""
// is always accepted. It also refuses while the remote core does not name
// credgate.CapLeaseProviders: an older core refuses claims carrying
// lease_providers, which would fail the whole lease, the GitHub row too.
//
// The machine is matched like trust's own names (sameName: the first label,
// either side — "mac-c" and "mac-c.example" are one machine), on the name the
// endpoint enrolled as AND the name it reports now: central is the narrower
// road, so either name asking for it is enough — a node cannot step off it by
// reporting another hostname.
const (
	// CredRoutePrefix names the per-machine credential route setting.
	CredRoutePrefix = "fleet.cred_route."
	// CredRouteCentral: the machine's sessions take the central proxy.
	CredRouteCentral = "central"
)

// credRouteNodeReads is whether nodes act on cred_route=central (M2). Until
// then the hub refuses to set it (the refusal says why); a test turns it on.
var credRouteNodeReads = false

// credRouteNotYet is the refusal while credRouteNodeReads is off.
const credRouteNotYet = "fleet.cred_route.<machine>=central is not settable yet: the node's proxy does not read it (M2) — the machine would lose its subscription copies while its sessions still go direct. \"\" is accepted"

// credRouteCoreReady says whether the core understands a lease narrowed by
// provider: the embedded core always does; a remote one must name
// credgate.CapLeaseProviders (an older core refuses the whole lease). The
// string is the refusal, "" = ready; status is its HTTP code.
func (s *Server) credRouteCoreReady(ctx context.Context) (status int, why string) {
	if s.CredRemote == nil {
		return 0, ""
	}
	caps, err := s.CredRemote.Caps(ctx)
	if err != nil {
		return http.StatusServiceUnavailable, "cannot ask the credential gateway core whether it reads lease_providers (" + err.Error() + "); retry"
	}
	if !credgate.HasCap(caps, credgate.CapLeaseProviders) {
		return http.StatusConflict, "the credential gateway core is older than lease_providers: it would refuse this machine's whole lease, the GitHub row too — move the core to this hub's version first"
	}
	return 0, ""
}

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
			if sameName(n, key) {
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
