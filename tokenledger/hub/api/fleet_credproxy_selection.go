package api

import (
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// Codex account selection (codex-capacity-v2) moved into the credential
// gateway core in P1 ③a (hub/credgate/codex.go); these names keep the
// hub's callers and tests reading as before.
type (
	codexQuotaInput    = credgate.CodexQuotaInput
	codexWindowInput   = credgate.CodexWindowInput
	codexCapacityInput = credgate.CodexCapacityInput
)

var (
	codexQuota         = credgate.CodexQuota
	codexOrder         = credgate.CodexOrder
	codexChoose        = credgate.CodexChoose
	applyCodexCapacity = credgate.ApplyCodexCapacity
	codexComparable    = credgate.CodexComparable
	codexAutoBinding   = credgate.CodexAutoBinding
)

const (
	codexStickyHold = credgate.CodexStickyHold
	codexQuotaFresh = credgate.CodexQuotaFresh
)

func (s *Server) codexQuotaFor(c store.Credential, now time.Time) codexQuotaInput {
	return s.cred().CodexQuotaFor(c, now)
}

func (s *Server) codexQuotaForCatalog(c store.Credential, now time.Time, cat store.PlanCapacityCatalog) codexQuotaInput {
	return s.cred().CodexQuota(c, now, cat)
}

func (s *Server) codexSelectionInputs(choices []store.Credential, b store.SessionBind, now time.Time, cat store.PlanCapacityCatalog) []codexQuotaInput {
	return s.cred().CodexInputs(choices, b, now, cat)
}

func (s *Server) codexSelect(choices []store.Credential, b store.SessionBind, now time.Time, boundary bool) (store.Credential, string) {
	return s.cred().CodexSelect(choices, b, now, boundary)
}
