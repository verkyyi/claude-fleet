package api

import (
	"encoding/json"
	"fmt"
	"log"
	"net/http"
	"strings"
)

// LoginTokenNodePath is where a managed, trusted machine asks for the node
// token of one of ITS OWN logins — a hub switch (docs/dev/CREDGATE-CUTOVER.md
// C, step 3): the road `account adopt <login> --rejoin` takes when the machine
// has just joined a hub that has never seen that login. The login's own road
// (fleet-login.py node-pass, #2212/#2501) cannot serve that case — the new hub
// knows neither the login's device key (404 unknown_device) nor an endpoint
// bound to it, and a fresh enrollment under a trusted machine's name is
// refused (409 trusted_name) — so without this door every login needed a
// browser scan after a hub switch.
const LoginTokenNodePath = "/v1/node/login-token"

// handleNodeLoginToken serves LoginTokenNodePath. The machine vouches for its
// own login, nothing more (BREAK-IT machine-login-token-misissued):
//   - only the machine's own node program asks (nodeSelf.Machine: enrolled as
//     root by an operator's or the hub's code) — a login's or a device's token
//     is refused;
//   - only a machine the hub TRUSTS (machineTrusted, the operator's word), never
//     a person's pod;
//   - only for THIS machine: the endpoint is the one enrolled as (or pinned to)
//     the asker's ENROLLED name, never a name in the body or a report — so one
//     machine can never mint a token that speaks for a login on another;
//   - only a person's login name: never root, never the admin role account
//     (its own door, AdminTokenNodePath), never punctuation;
//   - a live endpoint of that login on this machine gets a new token (the old
//     one resolves for ReissueTokenGrace), else one is enrolled pinned to the
//     machine. Who the login is for is not decided here: the machine's account
//     rows (fleet_accounts, nodeLoginPrincipal) answer as for any login, so a
//     login the hub has no row for gets a token that leases nothing.
//
// What this adds to a machine's power is nothing it did not hold: root on the
// machine already reads every managed login's token (logins/<login>.env) and
// runs as it. Every issue is one fleet_audit line.
func (s *Server) handleNodeLoginToken(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		w.Header().Set("Allow", "POST")
		httpError(w, http.StatusMethodNotAllowed, "POST")
		return
	}
	w.Header().Set("Cache-Control", "no-store")
	ep, _, ok := s.nodeEndpointOr(w, r, "the machine's node token is required", "unrecognised node token")
	if !ok {
		return
	}
	self := s.nodeSelf(ep)
	link := false
	if c := s.nodes.get(ep.ID); c != nil && c.machineLink {
		link = true
	}
	if !self.Machine && !self.machineByLegacy(link) {
		httpError(w, http.StatusForbidden, "only the machine's own node token asks for one of its logins' tokens")
		return
	}
	if s.podEndpoint(ep.ID) {
		httpError(w, http.StatusForbidden, "a person's pod asks for no login's token")
		return
	}
	host := self.EnrolledHost
	if host == "" {
		httpError(w, http.StatusConflict, "this machine has not said its name yet — wait for its first heartbeat")
		return
	}
	now := s.joinNow()
	settings, err := s.trustSettings(now)
	if err != nil {
		httpError(w, http.StatusInternalServerError, err.Error())
		return
	}
	if !s.machineTrusted(host, settings) {
		httpError(w, http.StatusForbidden, firstLabel(host)+" is not a trusted machine on this hub — its logins get their tokens by their own join")
		return
	}
	var req struct {
		Login string `json:"login"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 4<<10)).Decode(&req); err != nil {
		httpError(w, http.StatusBadRequest, "the body must be one JSON object")
		return
	}
	login := strings.TrimSpace(req.Login)
	switch {
	case login == "" || sanitizeJoinLogin(login) != login:
		httpError(w, http.StatusBadRequest, "login must be one OS login name")
		return
	case login == "root" || strings.EqualFold(login, self.EnrolledUser):
		httpError(w, http.StatusForbidden, "the machine's own account is no login")
		return
	case adminRoleLogins[login]:
		httpError(w, http.StatusForbidden, "the admin role account has its own door ("+AdminTokenNodePath+")")
		return
	}
	out, err := s.issueAdminToken(r, host, login, s.seatOf(host, login), now)
	if err != nil {
		httpError(w, http.StatusInternalServerError, err.Error())
		return
	}
	what := fmt.Sprintf("%s %s on %s · machine-vouched login token", strings.ToUpper(out.Outcome), login, firstLabel(host))
	if err := s.Store.FleetAudit("node:root@"+firstLabel(host), "login_token", "endpoint:"+out.EndpointID, what, "", now); err != nil {
		log.Printf("login token audit: %v", err)
	}
	writeJSON(w, http.StatusOK, out)
}
