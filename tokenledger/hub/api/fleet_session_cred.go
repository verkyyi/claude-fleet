package api

import (
	"database/sql"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"os"
	"strings"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/fleetid"
)

// 会话通行证 — a session pass for a session on an untrusted machine
// (claude-fleet#1969, EPIC #1967 C2).
//
// C1 stopped handing subscription credentials to a machine the operator has
// not marked trusted. A session there still has to work, so it borrows a
// pass: good for ONE person and ONE session, at most a day, renewable while
// the session lives, and revocable at any moment. The machine's local proxy
// (C3/C5) hands it to the cluster credential proxy (C6) or the Singapore
// relay (C7) in place of a credential; they ask this hub whether it still
// holds, and swap in the real credential themselves — the credential never
// leaves the cluster.
//
//	fcp-h1.<base64url claims JSON>.<base64url HMAC-SHA256>
//
// keyed with SessionCredKey, which only the hub holds
// (CCQUOTA_FLEET_SESSION_CRED_KEY[_FILE]). Claims: v, id, principal,
// worker_id, machine, providers, iat, exp. The hub also keeps one row per
// pass (fleet_session_creds), which is what a revocation writes.
//
// fcp-h2 (claude-fleet#3698, EPIC #3500 C19) is the same pass a relay and the
// cluster credential proxy can verify THEMSELVES:
//
//	fcp-h2.<base64url claims JSON>.<base64url Ed25519 signature>
//
// signed with the hub's relay signing key (CCQUOTA_FLEET_RELAY_SIGN_KEY, the
// key frl2 uses — the prefix is inside the signed bytes, so neither kind can
// pass for the other), claims as fcp-h1 with v = 2. Its public half rides the
// revocation list (`relay_pub`) and the credproxy resolve answer
// (`session_pub`); a revocation still lands as the list's `fcp:<id>`. Minted
// only for a node that asks ({"kind":"fcp-h2"}) and only with the key; renew
// keeps a pass's kind, and /renew, /verify take both.
// No relay key ⇒ fcp-h1, byte for byte (TestSessionCredH2OffAddsNothing).
//
// Routes (all under /v1/fleet/session-cred):
//
//	POST   ""        issue — the node's enrollment token + the session's own
//	                 worker assertion (X-Fleet-Worker, #1810); body
//	                 {providers?, ttl_seconds?, kind?}
//	POST   /pod      a person's own pod, for an agent started outside any
//	                 session (bare `codex`): the node's token alone, checked
//	                 against the pod and its person (fleet_session_cred_pod.go)
//	GET    /target   the issuing node: ?provider= → would a session started
//	                 now be issued a pass and an account (a switch's preflight)
//	POST   /renew    the issuing node: {cred} → the same pass, a new exp
//	POST   /verify   the verifiers (CCQUOTA_FLEET_SESSION_CRED_VERIFY_TOKEN)
//	                 or the operator: {cred, principal?, provider?} →
//	                 {valid, principal, worker_id, machine, providers, exp, revoked}
//	GET|PUT /bind    a session's account binding, for the cluster credential
//	                 proxy (claude-fleet#1973): the issuing node or the operator
//	DELETE /<id>     the issuing node (the session wrapper at exit, C5) or the operator
//	GET    ""        the operator's list (?all=1 includes revoked / expired;
//	                 ?signed_before=<RFC3339> counts the renewable passes last
//	                 signed before then — a key rotation's wait, #4138)
//
// A trusted machine may ask for one too (one interface for every machine);
// by default it leases credentials as before and never does. No key = the
// routes answer 503 session_cred_off and nothing else changes.

const (
	sessionCredPrefix = credgate.PassPrefix
	// sessionCred2Prefix is the pass a verifier checks itself (#3698).
	sessionCred2Prefix = credgate.Pass2Prefix
	// SessionCredKindH2 is what a node asks for to get one.
	SessionCredKindH2 = credgate.PassKindH2
	// SessionCredTTL is a pass's default (and longest) life: four hours
	// (claude-fleet#3561, 发起人拍板 20 — a session can read its pass, so a
	// copy taken out of it is good for hours, not a day). A pass minted
	// longer before is renewed to this.
	SessionCredTTL = credgate.PassTTL
	// sessionCredMinTTL is the shortest life a caller may ask for.
	sessionCredMinTTL = credgate.PassMinTTL
	// sessionCredRenewLeft is when the machine's proxy renews: once less than
	// this share of the pass's life is left (the answer's renew_after) —
	// renewed when it is used, never on a clock of its own.
	sessionCredRenewLeft = 5 // 1/5 = 20 %
	// SessionCredRenewGrace is how long after its newest expiry a pass that
	// was never revoked may still be renewed by its issuing node
	// (claude-fleet#2012): a laptop asleep through the renew window, or its
	// proxy down then, finds its session's pass lapsed — the session itself
	// is still alive (its wrapper revokes the pass at exit). Verify still
	// refuses a lapsed pass; only /renew takes it back. Mirrors
	// HUB_RENEW_GRACE in bin/fleet-cred-proxy.py.
	SessionCredRenewGrace = credgate.PassRenewGrace
	// sessionCredCacheTTL bounds how stale a verify may be: a revocation
	// made on another replica (or straight in the store) is seen within it.
	// One made through this hub's own routes is seen at once.
	sessionCredCacheTTL = credgate.PassCacheTTL

	// Refusal reasons (the "error" of a non-200 answer).
	SessionCredOff = credgate.PassOff
)

// sessionCredProviders are what a pass can cover: the subscriptions, and a
// DeepSeek API key (task J7BN — Claude Code pointed at DeepSeek's
// Anthropic-compatible API through the cluster proxy). GitHub stays each
// person's own login (EPIC #1967 «这批不做»).
var sessionCredProviders = credgate.PassProviders

// nodeAgentNames are the coding agents a node may start: DeepSeek is not
// one — its sessions are Claude Code — so the pickers never list it.
var nodeAgentNames = []string{credgate.Claude, credgate.Codex}

// sessionCredClaims is a pass's signed content: the core's PassClaims
// (P1 ③a, hub/credgate/pass.go).
type sessionCredClaims = credgate.PassClaims

// LoadSessionCredKey reads the pass signing key:
// CCQUOTA_FLEET_SESSION_CRED_KEY_FILE (a Secret mount) wins over
// CCQUOTA_FLEET_SESSION_CRED_KEY. Either holds 32 bytes, base64 encoded.
// ok is false when neither is set.
func LoadSessionCredKey(getenv func(string) string) (key []byte, ok bool, err error) {
	return loadSessionCredKey(getenv, "CCQUOTA_FLEET_SESSION_CRED_KEY")
}

// LoadSessionCredKeyPrev reads the key a rotation retires
// (CCQUOTA_FLEET_SESSION_CRED_KEY_PREV[_FILE], claude-fleet#4138): passes it
// signed still verify and renew — re-signed with the new key — until it is
// dropped. ok is false when neither is set (one key, as before).
func LoadSessionCredKeyPrev(getenv func(string) string) (key []byte, ok bool, err error) {
	return loadSessionCredKey(getenv, "CCQUOTA_FLEET_SESSION_CRED_KEY_PREV")
}

func loadSessionCredKey(getenv func(string) string, name string) (key []byte, ok bool, err error) {
	raw := strings.TrimSpace(getenv(name))
	if path := getenv(name + "_FILE"); path != "" {
		b, err := os.ReadFile(path)
		if err != nil {
			return nil, true, fmt.Errorf("read session pass key: %w", err)
		}
		raw = strings.TrimSpace(string(b))
	}
	if raw == "" {
		return nil, false, nil
	}
	for _, enc := range []*base64.Encoding{base64.StdEncoding, base64.RawStdEncoding, base64.URLEncoding, base64.RawURLEncoding} {
		if k, err := enc.DecodeString(raw); err == nil && len(k) == 32 {
			return k, true, nil
		}
	}
	return nil, true, errors.New("session pass key must be 32 bytes, base64 encoded (openssl rand -base64 32)")
}

// The pass codec, the verified-pass cache and verification moved into the
// credential gateway core in P1 ③a (hub/credgate/pass.go); these names keep
// the hub's callers and tests reading as before.
var (
	signSessionCred   = credgate.SignPassH1
	signSessionCred2  = credgate.SignPassH2
	parseSessionCred  = credgate.ParsePassH1
	parseSessionCred2 = credgate.ParsePassH2
)

// sigBadWhy is the refusal a pass signed with another key gets.
const sigBadWhy = credgate.PassSigBad

// signSessionPass signs c as its kind says (the core's SignPass).
// A remote core signs only the pass it holds the row of, and says so with an
// error rather than an empty token (④); in process it never fails.
func (s *Server) signSessionPass(c sessionCredClaims) (string, error) { return s.cred().SignPass(c) }

// SessionPub is the public half a verifier checks fcp-h2 with ("" = none
// minted here).
func (s *Server) SessionPub() string { return s.cred().PassPub() }

// SessionPubPrev is the retiring key's public half while a rotation
// overlaps (claude-fleet#4138; "" = none).
func (s *Server) SessionPubPrev() string { return s.cred().PassPubPrev() }

// parseSessionPass is either kind's codec under the current and retiring keys.
func (s *Server) parseSessionPass(tok string, now time.Time) (*sessionCredClaims, string) {
	return s.cred().ParsePass(tok, now)
}

// SessionCredView is verify's answer (credgate.PassView).
type SessionCredView = credgate.PassView

// verifySessionCred is the core's whole check of a pass (VerifyPass).
func (s *Server) verifySessionCred(tok, wantPrincipal, wantProvider string, fresh bool, now time.Time) (SessionCredView, *sessionCredClaims) {
	return s.cred().VerifyPass(tok, wantPrincipal, wantProvider, fresh, now)
}

// sessionCredNode is the node a request proves (its signature, else its
// bearer token — nodeAuth, claude-fleet#3699) and that node's token hash; nil
// when it proves none.
func (s *Server) sessionCredNode(r *http.Request) (*store.Endpoint, string) {
	ep, h, _, _ := s.nodeAuth(r)
	return ep, h
}

func sessionCredRefuse(w http.ResponseWriter, code int, reason, msg string) {
	writeJSON(w, code, map[string]string{"error": reason, "message": msg})
}

// handleSessionCred routes /v1/fleet/session-cred[/…].
func (s *Server) handleSessionCred(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	if !s.passesOn() {
		sessionCredRefuse(w, http.StatusServiceUnavailable, SessionCredOff,
			"session passes are off on this hub (no CCQUOTA_FLEET_SESSION_CRED_KEY)")
		return
	}
	sub := strings.Trim(strings.TrimPrefix(r.URL.Path, "/v1/fleet/session-cred"), "/")
	ep, tokHash := s.sessionCredNode(r)
	operator := func(h http.HandlerFunc) { s.viewerOnly(s.adminOnly(h)).ServeHTTP(w, r) }
	switch {
	case sub == "native" && r.Method == http.MethodPost && r.URL.Path == nativeSessionPath:
		// Separate, interactive owner review + enrolled device for a single
		// cold handoff. Never an alternative on the ordinary worker route.
		if ep == nil {
			sessionCredRefuse(w, http.StatusUnauthorized, "unauthenticated", "an enrolled node is required")
			return
		}
		s.startReviewedNative(w, r, ep)
	case sub == "" && r.Method == http.MethodPost:
		if ep == nil {
			sessionCredRefuse(w, http.StatusUnauthorized, "unauthenticated", "a node's enrollment token is required")
			return
		}
		s.issueSessionCred(w, r, ep, tokHash)
	case sub == "" && r.Method == http.MethodGet:
		operator(s.listSessionCreds)
	case sub == "verify" && r.Method == http.MethodPost:
		if s.SessionCredVerifyToken != "" && constantTimeEqual(bearer(r), s.SessionCredVerifyToken) {
			s.handleSessionCredVerify(w, r)
			return
		}
		operator(s.handleSessionCredVerify)
	case sub == "pod" && r.Method == http.MethodPost:
		// an agent started outside a session on a person's own pod (fleet_session_cred_pod.go)
		if ep == nil {
			sessionCredRefuse(w, http.StatusUnauthorized, "unauthenticated", "a node's enrollment token is required")
			return
		}
		s.issuePodBarePass(w, r, ep, tokHash)
	case sub == "inspect" && r.Method == http.MethodPost:
		if ep == nil {
			sessionCredRefuse(w, http.StatusUnauthorized, "unauthenticated", "the issuing node is required")
			return
		}
		s.inspectSessionCred(w, r, ep)
	case sub == "bind" && (r.Method == http.MethodGet || r.Method == http.MethodPut):
		// a session's account binding (claude-fleet#1973, fleet_credproxy.go)
		if ep != nil {
			s.handleSessionBind(w, r, ep)
			return
		}
		operator(func(w http.ResponseWriter, r *http.Request) { s.handleSessionBind(w, r, nil) })
	case sub == "target" && r.Method == http.MethodGet:
		// a switch's preflight on a central-route machine (fleet_session_cred_target.go)
		if ep == nil {
			sessionCredRefuse(w, http.StatusUnauthorized, "unauthenticated", "a node's enrollment token is required")
			return
		}
		s.sessionCredTarget(w, r, ep)
	case sub == "renew" && r.Method == http.MethodPost:
		if ep == nil {
			sessionCredRefuse(w, http.StatusUnauthorized, "unauthenticated", "the issuing node's enrollment token is required")
			return
		}
		s.renewSessionCred(w, r, ep)
	case sub != "" && !strings.Contains(sub, "/") && sub != "verify" && sub != "renew" && sub != "bind" && sub != "inspect" && sub != "target" && sub != "pod" && r.Method == http.MethodDelete:
		if ep != nil {
			s.revokeSessionCred(w, r, sub, ep)
			return
		}
		operator(func(w http.ResponseWriter, r *http.Request) { s.revokeSessionCred(w, r, sub, nil) })
	default:
		httpError(w, http.StatusMethodNotAllowed, "POST (issue) · GET (list) · POST /pod · POST /verify · POST /inspect · GET /target · POST /renew · GET|PUT /bind · DELETE /<id>")
	}
}

// inspectSessionCred attests an already held pass without issuing, renewing,
// choosing an account, or forwarding a provider request. The original pass may
// have expired, but only a valid held renewal of that SAME scope can prove it.
func (s *Server) inspectSessionCred(w http.ResponseWriter, r *http.Request, ep *store.Endpoint) {
	var req struct {
		Original  string `json:"original"`
		Effective string `json:"effective"`
		WorkerID  string `json:"worker_id"`
		Provider  string `json:"provider"`
	}
	refuse := func() {
		sessionCredRefuse(w, http.StatusForbidden, "unverified", "original credential scope cannot be verified")
	}
	if json.NewDecoder(http.MaxBytesReader(w, r.Body, 32768)).Decode(&req) != nil || req.WorkerID == "" || req.Provider != "codex" {
		refuse()
		return
	}
	now := time.Now()
	ir := credgate.InspectRequest{Original: req.Original, Effective: req.Effective, WorkerID: req.WorkerID, Provider: req.Provider}
	var out map[string]any
	var ok bool
	if s.CredRemote != nil {
		// the core answers «is this login still that person» from the
		// claims (pushed.go PrincipalForLease); a core that cannot be asked
		// is 503 credgate_unavailable, never «unverified» (#5881 review)
		host, user := s.nodeIdentity(ep)
		cl := s.nodePassClaims(ep, host, user, now)
		if err := s.CredRemote.Call(r.Context(), "InspectPass", &cl, []any{ir, ep.ID, now}, []any{&out, &ok}); err != nil {
			log.Printf("credgate: InspectPass: %v", err)
			if errors.Is(err, credgate.ErrUnavailable) {
				sessionCredRefuse(w, http.StatusServiceUnavailable, credgate.UnavailableReason, "the credential gateway core did not answer")
				return
			}
			ok = false
		}
	} else {
		out, ok = s.cred().InspectPass(credgate.Claims{}, ir, ep.ID, now)
	}
	if !ok {
		refuse()
		return
	}
	writeJSON(w, http.StatusOK, out)
}

// sessionCredIssueRequest is the (optional) body of an issue.
type sessionCredIssueRequest struct {
	Providers  []string `json:"providers"`
	TTLSeconds int      `json:"ttl_seconds"`
	// Kind "fcp-h2" asks for a pass verifiers check themselves (#3698);
	// anything else, or no relay key here, is fcp-h1.
	Kind string `json:"kind"`
}

// SessionCredResponse is the answer to an issue or a renewal.
type SessionCredResponse struct {
	Cred        string    `json:"cred"`
	ID          string    `json:"id"`
	PrincipalID string    `json:"principal_id"`
	WorkerID    string    `json:"worker_id"`
	Machine     string    `json:"machine"`
	Providers   []string  `json:"providers"`
	IssuedAt    time.Time `json:"issued_at"`
	ExpiresAt   time.Time `json:"expires_at"`
	RenewAfter  time.Time `json:"renew_after"`
}

func sessionCredAnswer(tok string, c sessionCredClaims) SessionCredResponse {
	iat, exp := time.Unix(c.Iat, 0).UTC(), time.Unix(c.Exp, 0).UTC()
	renew := exp.Add(-exp.Sub(iat) / sessionCredRenewLeft)
	return SessionCredResponse{Cred: tok, ID: c.ID, PrincipalID: c.Principal, WorkerID: c.WorkerID,
		Machine: c.Machine, Providers: c.Providers, IssuedAt: iat, ExpiresAt: exp, RenewAfter: renew}
}

func readOptionalJSON(r *http.Request, v any) error { return readOptionalJSONMax(r, v, 64<<10) }

// readOptionalJSONMax reads a JSON body of at most max bytes; a longer one is
// an error, never a truncated document.
func readOptionalJSONMax(r *http.Request, v any, max int) error {
	b, err := io.ReadAll(io.LimitReader(r.Body, int64(max)+1))
	if err != nil {
		return err
	}
	if len(b) > max {
		return fmt.Errorf("body over %d bytes", max)
	}
	if strings.TrimSpace(string(b)) == "" {
		return nil
	}
	return json.Unmarshal(b, v)
}

// issueSessionCred signs a pass for the session the node vouches for — and
// only when the statement holds: signed with this node's token, for a fleet
// this node runs, on a login that is some active person who is not revoked.
func (s *Server) issueSessionCred(w http.ResponseWriter, r *http.Request, ep *store.Endpoint, tokHash string) {
	now := time.Now()
	host, user := s.nodeIdentity(ep)
	actor := "node:" + user + "@" + host
	audit := func(c *workerClaims, fleetID, outcome string) {
		if err := s.Store.FleetAuditWorker(actor, c.id(), c.label(), "session_cred", fleetID, outcome, "", now); err != nil {
			log.Printf("fleet audit: %v", err)
		}
	}
	a := strings.TrimSpace(r.Header.Get(workerAssertHeader))
	if a == "" {
		audit(nil, "", "refused:no assertion")
		sessionCredRefuse(w, http.StatusUnauthorized, "unauthenticated",
			"a session pass is for a session: the "+workerAssertHeader+" assertion is required")
		return
	}
	c, err := verifyWorkerAssertion(a, tokHash, now)
	if err != nil {
		audit(nil, "", "refused:UNAUTHENTICATED")
		sessionCredRefuse(w, http.StatusUnauthorized, "unauthenticated", err.Error())
		return
	}
	fl, err := s.Store.Fleet(c.FleetUUID)
	if errors.Is(err, sql.ErrNoRows) && c.FleetUUID == fleetid.ClientFleetID(tokHash) {
		// A client-only computer's own session (claude-fleet#2136): it runs no
		// fleet, so no registry row — its fleet UUID is derived from this node's
		// token, and the machine / login are the node's own.
		fl, err = store.FleetRow{FleetID: c.FleetUUID, EndpointID: ep.ID}, nil
	}
	if errors.Is(err, sql.ErrNoRows) || (err == nil && fl.EndpointID != ep.ID) {
		audit(c, c.FleetUUID, "refused:NOT_FOUND")
		sessionCredRefuse(w, http.StatusNotFound, "not_found", "no such session on this node")
		return
	}
	if err != nil {
		credInternal(w, err)
		return
	}
	// The machine and login are the node's, held to its enrollment
	// (nodeIdentity, task MPCX) — never the fleet row's.
	var req sessionCredIssueRequest
	if err := readOptionalJSON(r, &req); err != nil {
		sessionCredRefuse(w, http.StatusBadRequest, "invalid_argument", "body: "+err.Error())
		return
	}
	providers := sessionCredProviders
	if len(req.Providers) > 0 {
		providers = nil
		for _, p := range req.Providers {
			if !hasString(sessionCredProviders, p) {
				sessionCredRefuse(w, http.StatusBadRequest, "invalid_argument", "providers: "+p+" is not one of "+strings.Join(sessionCredProviders, ", "))
				return
			}
			if !hasString(providers, p) {
				providers = append(providers, p)
			}
		}
	}
	ttl := SessionCredTTL
	if req.TTLSeconds != 0 {
		ttl = time.Duration(req.TTLSeconds) * time.Second
		if ttl < sessionCredMinTTL || ttl > SessionCredTTL {
			sessionCredRefuse(w, http.StatusBadRequest, "invalid_argument",
				fmt.Sprintf("ttl_seconds must be %d…%d", int(sessionCredMinTTL.Seconds()), int(SessionCredTTL.Seconds())))
			return
		}
	}
	principal, err := s.principalForLease(ep.ID, host, user, now)
	if errors.Is(err, store.ErrNoPrincipal) {
		audit(c, fl.FleetID, "refused:"+LeaseNoPrincipal)
		sessionCredRefuse(w, http.StatusForbidden, LeaseNoPrincipal, "no active fleet account is "+user+" on "+host)
		return
	}
	if err != nil {
		credInternal(w, err)
		return
	}
	// A cluster pod runs only the providers fleet.cred_pod_providers gives it
	// (an ACK pod: Codex only, never Claude). The pass is where a session there
	// starts, so a pass naming another provider is refused HERE — the launcher
	// then refuses to start (fleet_launch_mint) — not left for the proxy to
	// turn away at the first request. A default list keeps only the pod's
	// providers. Not a pod, or the setting "*": as before, byte for byte.
	providers, ok := s.sessionCredPodProviders(w, host, providers, len(req.Providers) > 0,
		func(outcome string) { audit(c, fl.FleetID, outcome) })
	if !ok {
		return
	}
	claims, tok, err := s.cred().MintPass(credgate.Claims{Sub: principal, WorkerID: c.WorkerID, WorkerKey: c.label(),
		FleetID: fl.FleetID, Machine: host, OSUser: user, Endpoint: ep.ID},
		credgate.MintRequest{Providers: providers, TTL: ttl, Kind: req.Kind}, now)
	var refusal *credgate.Refusal
	if errors.As(err, &refusal) {
		audit(c, fl.FleetID, "refused:"+refusal.Code)
	}
	if err != nil {
		credRefuse(w, err)
		return
	}
	trustSet, _ := s.trustSettings(now)
	audit(c, fl.FleetID, "issued "+claims.ID+" to "+principal+" ("+strings.Join(providers, ",")+") until "+
		time.Unix(claims.Exp, 0).UTC().Format(time.RFC3339)+" · "+trustWord(s.endpointTrust(ep.ID, host, trustSet)))
	writeJSON(w, http.StatusOK, sessionCredAnswer(tok, claims))
}

// sessionCredPodProvider is the refusal's code: a provider this cluster pod
// does not run (fleet.cred_pod_providers).
const sessionCredPodProvider = "pod_provider"

// sessionCredPodProviders is a pass's providers on machine under its pod gate
// (podProvidersFor, the rule placement and the lease read). explicit = the
// node named them: any one the pod does not run refuses the pass. ok false =
// refused (403 pod_provider, audited) or the settings unreadable (500).
func (s *Server) sessionCredPodProviders(w http.ResponseWriter, machine string, providers []string, explicit bool, audit func(string)) ([]string, bool) {
	if !isClusterPodMachine(machine) {
		return providers, true
	}
	settings, err := s.Store.FleetSettings()
	if err != nil {
		credInternal(w, err)
		return nil, false
	}
	pod := s.podProvidersFor(settings, machine)
	if pod == nil {
		return providers, true
	}
	var kept []string
	for _, p := range providers {
		if pod[p] {
			kept = append(kept, p)
			continue
		}
		if explicit {
			audit("refused:" + sessionCredPodProvider + " " + p)
			sessionCredRefuse(w, http.StatusForbidden, sessionCredPodProvider,
				credgate.SourcePolicy{Machine: machine, PodProviders: pod}.PodProviderWhy(p))
			return nil, false
		}
	}
	if len(kept) == 0 {
		audit("refused:" + sessionCredPodProvider)
		sessionCredRefuse(w, http.StatusForbidden, sessionCredPodProvider,
			"machine "+machine+" is a cluster pod that runs none of "+strings.Join(providers, ", "))
		return nil, false
	}
	return kept, true
}

// renewSessionCred hands the issuing node the same pass with a new expiry —
// as long as it still holds (fresh read, not the cache) and the login is
// still that person.
func (s *Server) renewSessionCred(w http.ResponseWriter, r *http.Request, ep *store.Endpoint) {
	now := time.Now()
	var req struct {
		Cred string `json:"cred"`
	}
	if err := readOptionalJSON(r, &req); err != nil || req.Cred == "" {
		sessionCredRefuse(w, http.StatusBadRequest, "invalid_argument", "body must be {\"cred\": \"fcp-h1.…\" | \"fcp-h2.…\"}")
		return
	}
	host, user := s.nodeIdentity(ep)
	actor := "node:" + user + "@" + host
	rn, err := s.cred().RenewPass(s.nodePassClaims(ep, host, user, now), req.Cred, now)
	if err != nil {
		credRefuse(w, err)
		return
	}
	row, nc := rn.Row, rn.Claims
	if err := s.Store.FleetAuditWorker(actor, row.WorkerID, row.WorkerKey, "session_cred", row.FleetID,
		"renewed "+nc.ID+optional(" (lapsed)", rn.Lapsed)+" until "+time.Unix(nc.Exp, 0).UTC().Format(time.RFC3339), "", now); err != nil {
		log.Printf("fleet audit: %v", err)
	}
	writeJSON(w, http.StatusOK, sessionCredAnswer(rn.Token, nc))
}

// nodePassClaims are the claims a node's call about its own session pass
// carries: its endpoint, and — with the core on its own — the person the hub
// judges its login to be now (the core holds the pass's row to that Sub and
// answers PrincipalForLease from nothing else; BREAK-IT credgate-remote-renew).
// Not that person any more: no Sub, so the core refuses as embedded does.
// It names the machine the node is now, as an issue's claims do: while a
// machine is being renamed one endpoint is in two m: documents until the old
// one is rewritten, and the core judges by the one naming the claims'
// machine (pushed.go machineOf) — without it, the first by key, the old name
// (L10 of #5896's second review). Embedded: the endpoint alone, exactly as
// before.
func (s *Server) nodePassClaims(ep *store.Endpoint, host, user string, now time.Time) credgate.Claims {
	cl := credgate.Claims{Endpoint: ep.ID}
	if s.CredRemote == nil {
		return cl
	}
	cl.Machine = host
	if p, err := s.principalForLease(ep.ID, host, user, now); err == nil {
		cl.Sub = p
	}
	return cl
}

// handleSessionCredVerify answers a verifier.
func (s *Server) handleSessionCredVerify(w http.ResponseWriter, r *http.Request) {
	var req struct {
		Cred      string `json:"cred"`
		Principal string `json:"principal"`
		Provider  string `json:"provider"`
	}
	if err := readOptionalJSON(r, &req); err != nil || req.Cred == "" {
		sessionCredRefuse(w, http.StatusBadRequest, "invalid_argument", "body must be {\"cred\": \"fcp-h1.…\" | \"fcp-h2.…\"}")
		return
	}
	v, _ := s.verifySessionCred(req.Cred, req.Principal, req.Provider, false, time.Now())
	writeJSON(w, http.StatusOK, v)
}

// revokeSessionCred revokes one pass: the issuing node's (ep) or the
// operator's (ep nil). Effective at once on this hub; within
// sessionCredCacheTTL on any other.
func (s *Server) revokeSessionCred(w http.ResponseWriter, r *http.Request, id string, ep *store.Endpoint) {
	now := time.Now()
	actor, endpointID := "operator", ""
	if ep != nil {
		host, user := s.nodeIdentity(ep)
		actor, endpointID = "node:"+user+"@"+host, ep.ID
	}
	reason := strings.TrimSpace(r.URL.Query().Get("reason"))
	row, ok, err := s.cred().RevokePass(id, endpointID, actor, reason, now)
	if err != nil {
		credRefuse(w, err)
		return
	}
	if ok {
		s.revRecord([]store.Revocation{{JTI: "fcp:" + id, Machine: revMachine(row.Machine), Principal: row.PrincipalID,
			Exp: row.ExpiresAt.Unix(), Src: "session:" + id, Reason: reason}}, now)
		if err := s.Store.FleetAuditWorker(actor, row.WorkerID, row.WorkerKey, "session_cred", row.FleetID,
			"revoked "+id+optional(" ("+reason+")", reason != ""), "", now); err != nil {
			log.Printf("fleet audit: %v", err)
		}
	}
	if ep != nil && reason == "native-exit" {
		if row.ID != id || row.EndpointID != ep.ID ||
			s.Store.NoteNativeRevocation(row.PrincipalID, ep.ID, row.WorkerID, id) != nil {
			httpError(w, http.StatusConflict, "native shutdown receipt not confirmed")
			return
		}
	}
	writeJSON(w, http.StatusOK, map[string]any{"id": id, "revoked": true, "already": !ok})
}

// listSessionCreds is the operator's view: metadata only, never a pass.
// ?signed_before=<RFC3339> answers instead how many passes a node may still
// renew were last signed before then (claude-fleet#4138): after a key
// rotation's rollout, 0 means the previous key can go.
func (s *Server) listSessionCreds(w http.ResponseWriter, r *http.Request) {
	if sb := r.URL.Query().Get("signed_before"); sb != "" {
		t, err := time.Parse(time.RFC3339, sb)
		if err != nil {
			httpError(w, http.StatusBadRequest, "signed_before must be RFC3339")
			return
		}
		n, err := s.cred().PassesSignedBefore(t, time.Now())
		if err != nil {
			credInternal(w, err)
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"signed_before": t.UTC(), "count": n})
		return
	}
	all := r.URL.Query().Get("all") == "1"
	rows, err := s.cred().Passes(!all, time.Now(), 500)
	if err != nil {
		credInternal(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"session_creds": rows})
}
