package api

import (
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net/http"
	"strconv"
	"strings"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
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

// The door's bounds: at most LoginTokenRate tokens per machine in any
// LoginTokenWindow, and no new login past LoginTokenMaxLogins on one machine
// (a reissue of one it holds is never capped). The rate is above the cap, so
// a machine with every login it may hold follows a hub switch in one run.
// Variables only so a test can reach them.
var (
	LoginTokenRate      = 80
	LoginTokenWindow    = 10 * time.Minute
	LoginTokenMaxLogins = 64
)

// machineVouch is what a door that mints a token FOR a machine asks of the
// caller beyond nodeSelf (BREAK-IT machine-login-token-misissued): a hostname
// is anybody's to report, so a machine's word is
//   - its endpoint's OWN trust record: a trusted code's (join_code) or the
//     operator's (operator) when strict; never one a code marked untrusted —
//     the machine setting alone is what any endpoint enrolled under that name
//     would inherit;
//   - its machine key: the request is FleetSig-signed (nodeAuth has already
//     checked the key is THIS endpoint's) — always when strict, else once the
//     endpoint has registered a key;
//   - alone: no other live root endpoint (any road but a device's) is enrolled
//     under the same machine name — two programs claiming one machine is for
//     the operator to settle (retire one), not for the hub to pick.
//
// 0 = go on; else the HTTP status and the refusal.
func (s *Server) machineVouch(r *http.Request, ep *store.Endpoint, host string, strict bool) (int, string) {
	_, signed := parseNodeSig(r.Header.Get("Authorization"))
	if !signed {
		need := strict
		if !need {
			if _, err := s.Store.NodeKeyOf(ep.ID); err == nil {
				need = true
			} else if !errors.Is(err, store.ErrNoNodeKey) {
				return http.StatusInternalServerError, err.Error()
			}
		}
		if need {
			return http.StatusUnauthorized, "sign this request with the machine's key (FleetSig, <state>/machine.key) — its bare token is not enough here"
		}
	}
	et, err := s.Store.EndpointTrustOf(ep.ID)
	if err != nil {
		return http.StatusInternalServerError, err.Error()
	}
	if et.Trust == TrustUntrusted {
		return http.StatusForbidden, "this endpoint joined with an untrusted code — it speaks for no machine's accounts"
	}
	if strict && (et.Trust != TrustTrusted || (et.Source != store.TrustSourceJoinCode && et.Source != store.TrustSourceOperator)) {
		return http.StatusForbidden, "this endpoint did not join with a trusted code (nor did the operator trust it) — a trusted machine's name is not enough"
	}
	dup, err := s.Store.MachineProgramEnrolledAs(ep.ID, host)
	if err != nil {
		return http.StatusInternalServerError, err.Error()
	}
	if dup {
		return http.StatusConflict, "another live root endpoint is enrolled as " + firstLabel(host) + " — the operator retires the stale one (/nodes), or, when its operator says it is this machine's own earlier one, the machine proves it (install --retire-previous, " + RetirePreviousNodePath + ") — before it vouches for anything"
	}
	return 0, ""
}

// RootTwinCode is the code of machineVouch's 409: another live root endpoint
// under the same machine name. The machine's answer is RetirePreviousNodePath
// (its own earlier endpoint, proved by the key it set aside), else the operator.
const RootTwinCode = "root_twin"

// RootTwin is one live root endpoint under the asker's machine name, as the
// 409 root_twin names it: enough for an operator (or the machine's install) to
// decide whether it is this machine's own earlier one before retiring it.
type RootTwin struct {
	EndpointID    string     `json:"endpoint_id"`
	EnrolledAt    time.Time  `json:"enrolled_at"`
	LastHeartbeat *time.Time `json:"last_heartbeat,omitempty"`
	Connected     bool       `json:"connected"`
}

// rootTwins lists the live root endpoints enrolled as host besides ep.
func (s *Server) rootTwins(ep *store.Endpoint, host string) []RootTwin {
	ids, err := s.Store.MachineProgramsEnrolledAs(ep.ID, host)
	if err != nil {
		return nil
	}
	out := make([]RootTwin, 0, len(ids))
	for _, id := range ids {
		t := RootTwin{EndpointID: id, Connected: s.nodes.get(id) != nil}
		if e, err := s.Store.LiveEndpoint(id); err == nil {
			t.EnrolledAt = e.EnrolledAt.UTC()
		}
		if n := s.nodeRow(id); n != nil && n.LastHeartbeat != nil {
			hb := n.LastHeartbeat.UTC()
			t.LastHeartbeat = &hb
		}
		out = append(out, t)
	}
	return out
}

// vouchRefuse writes machineVouch's refusal. Its 409 carries RootTwinCode, the
// twins (id · enrolled · last heard · connected) and the addresses this hub is
// configured under (hubs: what a retire proof may name — the machine signs
// only its own machine.env's hub, and only when it is one of them). The
// machine retires a twin only when its operator named it
// (install --retire-previous=<endpoint id>).
func (s *Server) vouchRefuse(w http.ResponseWriter, r *http.Request, ep *store.Endpoint, host string, code int, why string) {
	if code == http.StatusConflict {
		writeJSON(w, code, map[string]any{"error": why, "code": RootTwinCode,
			"twins": s.rootTwins(ep, host), "hubs": s.retirePreviousHubs()})
		return
	}
	httpError(w, code, why)
}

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
//   - a live endpoint of that login on this machine — never one a person's
//     device enrolled — gets a new token (the old one resolves for
//     ReissueTokenGrace), else one is enrolled pinned to the
//     machine. Who the login is for is not decided here: the machine's account
//     rows (fleet_accounts, nodeLoginPrincipal) answer as for any login, so a
//     login the hub has no row for gets a token that leases nothing.
//
// What this adds to a machine's power is nothing it did not hold: root on the
// machine already reads every managed login's token (logins/<login>.env) and
// runs as it. Every ask that passes the rules is one fleet_audit line
// (login_token, written before the token is minted — the rate counts them),
// every issue a second (login_token_issued, its endpoint).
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
	if code, why := s.machineVouch(r, ep, host, true); code != 0 {
		s.vouchRefuse(w, r, ep, host, code, why)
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
	actor := "node:root@" + firstLabel(host)
	if n, err := s.Store.FleetAuditCount(actor, "login_token", now.Add(-LoginTokenWindow)); err != nil {
		httpError(w, http.StatusInternalServerError, err.Error())
		return
	} else if n >= LoginTokenRate {
		w.Header().Set("Retry-After", strconv.Itoa(int(LoginTokenWindow/time.Second)))
		httpError(w, http.StatusTooManyRequests, fmt.Sprintf("%s asked for %d login tokens in the last %s — wait", firstLabel(host), n, LoginTokenWindow))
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
	seat := s.seatOf(host, login)
	if seat == "" {
		if n, err := s.Store.LoginsEnrolledOn(host); err != nil {
			httpError(w, http.StatusInternalServerError, err.Error())
			return
		} else if n >= LoginTokenMaxLogins {
			httpError(w, http.StatusConflict, fmt.Sprintf("%s already holds %d logins on this hub — retire one before another is opened", firstLabel(host), n))
			return
		}
	}
	// The ask is counted BEFORE anything is minted (the rate reads these
	// lines): an audit that cannot be written mints nothing, so a failing
	// audit is never a way past the rate.
	asked := fmt.Sprintf("ASKED %s on %s · machine-vouched login token", login, firstLabel(host))
	if err := s.Store.FleetAudit(actor, "login_token", "login:"+login, asked, "", now); err != nil {
		httpError(w, http.StatusInternalServerError, "login token audit: "+err.Error())
		return
	}
	// A login of a managed machine is a managed node, as the hub's own account
	// road types it (fleet_accounts.go) — never left untyped (REPORT-3 F8).
	role := ""
	if et, err := s.Store.EndpointTrustOf(ep.ID); err == nil && et.Role == store.NodeRoleManaged {
		role = store.NodeRoleManaged
	}
	out, err := s.issueSeatToken(r, host, login, seat, role, now)
	if err != nil {
		httpError(w, http.StatusInternalServerError, err.Error())
		return
	}
	what := fmt.Sprintf("%s %s on %s · machine-vouched login token", strings.ToUpper(out.Outcome), login, firstLabel(host))
	if err := s.Store.FleetAudit(actor, "login_token_issued", "endpoint:"+out.EndpointID, what, "", now); err != nil {
		log.Printf("login token audit: %v", err)
	}
	writeJSON(w, http.StatusOK, out)
}
