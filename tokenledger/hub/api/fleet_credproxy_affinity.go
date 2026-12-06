package api

import (
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/credproxy"
)

// Codex continuation affinity moved into the credential gateway core in P1
// ③a (hub/credgate/affinity.go).

func (s *Server) codexAffinityChoice(principal, endpoint string, affinity store.CodexAffinity, now time.Time, route bool) (store.Credential, error) {
	return s.cred().AffinityChoice(principal, endpoint, affinity, now, route)
}

func (s *Server) codexAffinityBind(worker, principal, endpoint string, route credproxy.CodexRoute, now time.Time) (store.SessionBind, store.CodexAffinity, error) {
	return s.cred().AffinityBind(worker, principal, endpoint, route, now)
}
