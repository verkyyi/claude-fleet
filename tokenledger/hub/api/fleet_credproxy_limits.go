package api

import (
	"net/http"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// An account at its limit is not picked (claude-fleet#2115, EPIC #2133 C2).
//
// The first pick of a session's account (sessionBind) used to take the first
// choice by name, so a pool account at its weekly limit kept being handed out
// and every session on it opened onto a 429. Now the pick puts an account
// known to be at its limit after the rest:
//
//   - its latest reading (limit_snapshots, by the credential identity) has the five-hour or the seven-day
//     window at 100% and that window has not reset yet; or
//   - the cluster proxy reported a quota 429 for it (POST
//     /v1/fleet/credproxy/rebind), remembered until the reset the answer
//     carried, else for limitMemoDefault.
//
// Every account full ⇒ the old order. Codex also uses the conservative dual-
// window policy at request boundaries (fleet_credproxy_selection.go). On 429 the proxy
// asks once per request, the hub moves the binding only while it still names
// the account that answered 429 (so concurrent 429s on one session move it
// once), to the first choice not at its limit; none ⇒ nothing moves and the
// proxy passes the 429 on.

// CredProxyRebindPath is the route the proxy reports a quota 429 to.
const CredProxyRebindPath = "/v1/fleet/credproxy/rebind"

// The 429 memory and the limit readings moved into the credential gateway
// core in P1 ③a (hub/credgate/selection.go); the hub keeps the route.

// credAtLimit says why one vault account is known to be at its limit, or "".
func (s *Server) credAtLimit(c store.Credential, now time.Time) string {
	return s.cred().AtLimit(c, now)
}

// credPeak is the fuller of one vault account's two windows, in percent.
func (s *Server) credPeak(c store.Credential, now time.Time) float64 { return s.cred().Peak(c, now) }

// byHeadroom is choices with every account known to be at its limit last.
func (s *Server) byHeadroom(choices []store.Credential, now time.Time) []store.Credential {
	return s.cred().ByHeadroom(choices, now)
}

// CredProxyRebind is rebind's answer (credgate.CredProxyRebind).
type CredProxyRebind = credgate.CredProxyRebind

// handleCredProxyRebind is POST /v1/fleet/credproxy/rebind
// {cred, provider, account, owner?, reset_at?}: the proxy saw a quota 429 on
// account for this pass's session. The decision is the core's
// (credgate Rebind); the hub checks the proxy's bearer and the body.
func (s *Server) handleCredProxyRebind(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	if r.Method != http.MethodPost {
		httpError(w, http.StatusMethodNotAllowed, "POST {cred, provider, account}")
		return
	}
	if s.CredProxyToken == "" {
		sessionCredRefuse(w, http.StatusServiceUnavailable, CredProxyOff,
			"the cluster credential proxy is off on this hub (no CCQUOTA_FLEET_CREDPROXY_TOKEN)")
		return
	}
	if !constantTimeEqual(bearer(r), s.CredProxyToken) {
		sessionCredRefuse(w, http.StatusUnauthorized, "unauthenticated", "the credential proxy's token is required")
		return
	}
	var req credgate.RebindRequest
	if err := readOptionalJSON(r, &req); err != nil || req.Cred == "" || req.Account == "" || !hasString(sessionCredProviders, req.Provider) {
		sessionCredRefuse(w, http.StatusBadRequest, "invalid_argument",
			"body must be {\"cred\": \"fcp-h1.…\", \"provider\": \"claude|codex\", \"account\": \"…\"}")
		return
	}
	if len(s.SessionCredKey) == 0 {
		sessionCredRefuse(w, http.StatusServiceUnavailable, SessionCredOff, "session passes are off on this hub")
		return
	}
	if s.vaultOff(w) || s.vaultLocked(w) {
		return
	}
	out, err := s.cred().Rebind(r.Context(), req, time.Now())
	if err != nil {
		credRefuse(w, err)
		return
	}
	writeJSON(w, http.StatusOK, out)
}
