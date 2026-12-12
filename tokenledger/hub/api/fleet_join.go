package api

import (
	"crypto/rand"
	"crypto/sha256"
	"encoding/base32"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/release"
)

// Adding a machine in one command (claude-fleet#1418).
//
//	operator  POST /v1/fleet/join-codes        → {code, expires_at, command}
//	machine   POST /v1/node/join {code, …}     → its own enrollment token
//	machine   GET  /v1/node/dist/<os>-<arch>   → the ccquota binary (token auth)
//	machine   GET  /v1/node/self               → is the hub seeing me yet (token auth)
//
// The code is the only credential that crosses by hand, and it is worth
// little: one redemption, within JoinCodeTTL, of an agent enrollment — the
// same thing `ccquota enroll` mints on the hub. What that agent may do once
// enrolled is unchanged: the admin role still needs its OS login in
// CCQUOTA_FLEET_ADMIN_USERS (claude-fleet#1411), whatever the joining side says.
//
// Format: "fj_" + 26 lowercase base32 characters (130 random bits). Long
// enough that guessing within ten minutes is not a strategy, short enough to
// paste into a terminal over a phone screen.

// JoinCodeTTL is how long a join code stays redeemable.
const JoinCodeTTL = 10 * time.Minute

// ManagedJoinCodeTTL is a 托管 code's life (claude-fleet#2214): long enough
// to walk to the new machine and install, short enough to be worth little.
const ManagedJoinCodeTTL = time.Hour

// JoinScriptPath is where the one command fetches the join script by default:
// this hub's own client package (fleetclient/manifest lists it), so the line a
// colleague pastes reaches nothing but the hub (claude-fleet#4847 — it used to
// start at raw.githubusercontent.com, and died there whenever GitHub did).
// CCQUOTA_FLEET_JOIN_SCRIPT_URL still overrides it.
const JoinScriptPath = "/install/bin/fleet-node-join.sh"

// NodeInstallScript is the 托管 installer's path in the client package, served
// at /install/<it> (fleetclient/manifest lists it).
const NodeInstallScript = "bin/fleet-node-install.sh"

var (
	joinCodeRE  = regexp.MustCompile(`^fj_[a-z2-7]{26}$`)
	joinLabelRE = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9._-]{0,62}$`)
	distNameRE  = regexp.MustCompile(`^(darwin|linux)-(amd64|arm64)$`)
)

// MintJoinCode generates a fresh code.
func MintJoinCode() (string, error) {
	b := make([]byte, 17) // 136 bits → 28 chars; keep 26 (130 bits)
	if _, err := rand.Read(b); err != nil {
		return "", fmt.Errorf("generate join code: %w", err)
	}
	s := strings.ToLower(base32.StdEncoding.WithPadding(base32.NoPadding).EncodeToString(b))
	return "fj_" + s[:26], nil
}

// JoinCodeView is the body of POST /v1/fleet/join-codes: the code, shown once.
type JoinCodeView struct {
	Code      string    `json:"code"`
	Label     string    `json:"label,omitempty"`
	Kind      string    `json:"kind"`
	ExpiresAt time.Time `json:"expires_at"`
	Command   string    `json:"command"`
	// Trust / Role: what the enrolled endpoint will hold (claude-fleet#2214).
	Trust string `json:"trust,omitempty"`
	Role  string `json:"role,omitempty"`
}

// handleFleetJoinCodes: GET lists recent codes (never the codes themselves),
// POST mints one. The operator's (adminOnly wraps it).
func (s *Server) handleFleetJoinCodes(w http.ResponseWriter, r *http.Request) {
	s.fleetJoinCodes(w, r, false)
}

// fleetJoinCodes serves both join-code routes. managed is the 托管 route,
// /v1/fleet/nodes/join-codes (claude-fleet#2214): a code there enrolls a
// trusted, managed machine unless the body says otherwise, and lives an hour.
func (s *Server) fleetJoinCodes(w http.ResponseWriter, r *http.Request, managed bool) {
	w.Header().Set("Cache-Control", "no-store")
	switch r.Method {
	case http.MethodGet:
		codes, err := s.Store.JoinCodes(20)
		if err != nil {
			httpError(w, http.StatusInternalServerError, err.Error())
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"codes": codes})
	case http.MethodPost:
		if !sameOrigin(r) {
			httpError(w, http.StatusForbidden, "cross-site request refused")
			return
		}
		var req struct {
			Label string `json:"label"`
			// Kind is fixed, the default and the only one since the SPOT
			// nodes went (claude-fleet#4797).
			Kind string `json:"kind"`
			// Trusted / Role are handed to the endpoint the code enrolls
			// (claude-fleet#2214) — trust on its identity, never its name.
			// Absent: the route's default (the 托管 route: trusted, managed).
			Trusted *bool  `json:"trusted"`
			Role    string `json:"role"`
		}
		if r.ContentLength != 0 {
			if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 4<<10)).Decode(&req); err != nil && !errors.Is(err, io.EOF) {
				httpError(w, http.StatusBadRequest, "the body must be one JSON object")
				return
			}
		}
		if req.Label != "" && !joinLabelRE.MatchString(req.Label) {
			httpError(w, http.StatusBadRequest, "label: letters, digits, . _ - only, at most 63")
			return
		}
		switch req.Kind {
		case "":
			req.Kind = store.NodeKindFixed
		case store.NodeKindFixed:
		default:
			httpError(w, http.StatusBadRequest, "kind: fixed (SPOT nodes are gone, claude-fleet#4797)")
			return
		}
		trust, role, ttl := "", req.Role, JoinCodeTTL
		if managed {
			trust, ttl = TrustTrusted, ManagedJoinCodeTTL
			if role == "" {
				role = store.NodeRoleManaged
			}
		}
		// A plain code types nothing unless asked (role: client|managed,
		// claude-fleet#4886): the operator's machine it joins is typed by
		// the operator, never guessed.
		if req.Trusted != nil {
			trust = ""
			if *req.Trusted {
				trust = TrustTrusted
			}
		}
		if !store.ValidNodeRole(role) {
			httpError(w, http.StatusBadRequest, "role: managed, client or absent")
			return
		}
		code, err := MintJoinCode()
		if err != nil {
			httpError(w, http.StatusInternalServerError, err.Error())
			return
		}
		now := s.joinNow()
		if err := s.Store.CreateJoinCodeFor(HashToken(code), req.Label, req.Kind, trust, role, "", now, ttl); err != nil {
			httpError(w, http.StatusInternalServerError, err.Error())
			return
		}
		// 加机器 is in the audit (claude-fleet#1990): who minted a code, and
		// below, which machine redeemed one. Never the code itself.
		what := "MINTED " + req.Kind
		if trust != "" || role != "" {
			what += strings.TrimRight(" "+trust+" "+role, " ")
		}
		if err := s.Store.FleetAudit(actorOf(r), "node_join_code", "join:"+req.Label, what, "", now); err != nil {
			log.Printf("join code audit: %v", err)
		}
		writeJSON(w, http.StatusOK, JoinCodeView{
			Code: code, Label: req.Label, Kind: req.Kind, ExpiresAt: now.Add(ttl).UTC(),
			Command: s.joinCommand(r, code, role), Trust: trust, Role: role,
		})
	default:
		w.Header().Set("Allow", "GET, POST")
		httpError(w, http.StatusMethodNotAllowed, "GET or POST")
	}
}

// joinCommand is the one line the operator pastes on the new machine. A 托管
// code's line is `fleet node install` (claude-fleet#2330, EPIC #2329 C1): the
// installer this hub serves from its client package, run as root — the
// machine joins as itself, nothing fetched from GitHub.
func (s *Server) joinCommand(r *http.Request, code, role string) string {
	if role == store.NodeRoleManaged {
		hub := s.nodeHubURL(r)
		return fmt.Sprintf("curl -fsSL %s/install/%s | sudo bash -s -- --hub %s --join %s", hub, NodeInstallScript, hub, code)
	}
	script := s.FleetJoinScriptURL
	if script == "" {
		script = s.nodeHubURL(r) + JoinScriptPath
	}
	return fmt.Sprintf("curl -fsSL %s | bash -s -- --hub %s --token %s", script, s.nodeHubURL(r), code)
}

func (s *Server) joinNow() time.Time {
	if s.joinClock != nil {
		return s.joinClock()
	}
	return time.Now()
}

// NodeJoinResponse is the body of a successful POST /v1/node/join.
type NodeJoinResponse struct {
	EndpointID string `json:"endpoint_id"`
	Label      string `json:"label"`
	// Token is the machine's own enrollment token, shown this once.
	Token string `json:"token"`
	Hub   string `json:"hub"`
	// Admin says whether the hub will treat this login's agent as the
	// machine's admin agent (CCQUOTA_FLEET_ADMIN_USERS) — account ops and
	// the SSH user CA (claude-fleet#1411/#1412).
	Admin bool `json:"admin"`
	// SSHCA is the user CA public key the admin agent will install, empty
	// when the hub signs no certificates.
	SSHCA string `json:"ssh_ca,omitempty"`
	// Dist lists the agent binaries this hub serves at /v1/node/dist/<name>.
	Dist []string `json:"dist"`
	// Kind is what the code was minted for (claude-fleet#1428): fixed, the
	// only kind since the SPOT nodes went (claude-fleet#4797).
	Kind string `json:"kind"`
	// AccountRefused is the login node pass's word on 登录即认人
	// (claude-fleet#2249): why this system login is NOT recorded as the
	// person's, empty when it is. The client keeps no node-login.ok then and
	// says the reason, rather than believe it is bound.
	AccountRefused string `json:"account_refused,omitempty"`
	// EntryNote: the device road's login is one SSH entry, the door and peer
	// certificates do not serve — the node runs sessions only (task MPCX).
	EntryNote string `json:"entry_note,omitempty"`
}

// handleNodeJoin trades a join code for an enrollment token. No credential
// but the code: this is what a machine runs before it has one.
func (s *Server) handleNodeJoin(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		w.Header().Set("Allow", "POST")
		httpError(w, http.StatusMethodNotAllowed, "POST")
		return
	}
	var req struct {
		Code     string `json:"code"`
		Hostname string `json:"hostname"`
		OSUser   string `json:"os_user"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 4<<10)).Decode(&req); err != nil {
		httpError(w, http.StatusBadRequest, "the body must be one JSON object")
		return
	}
	if !joinCodeRE.MatchString(req.Code) {
		httpError(w, http.StatusUnauthorized, store.ErrJoinCode.Error())
		return
	}
	out, err := s.redeemJoin(r, req.Code, req.Hostname, req.OSUser)
	if err != nil {
		if errors.Is(err, store.ErrJoinCode) {
			httpError(w, http.StatusUnauthorized, err.Error())
			return
		}
		if errors.Is(err, store.ErrJoinLogin) {
			httpError(w, http.StatusForbidden, err.Error())
			return
		}
		httpError(w, http.StatusInternalServerError, err.Error())
		return
	}
	w.Header().Set("Cache-Control", "no-store")
	writeJSON(w, http.StatusOK, out)
}

// redeemJoin spends a join code for a machine and enrolls its agent endpoint:
// the one place a node token is minted, for the code a person pasted
// (handleNodeJoin) and for the code the hub mints itself when a scan adds a
// node (enrollDeviceNode: `fleet node join`, claude-fleet#1627, and the
// login's node pass, claude-fleet#2212).
func (s *Server) redeemJoin(r *http.Request, code, hostname, osUser string) (*NodeJoinResponse, error) {
	host := sanitizeJoinField(hostname)
	osUser = sanitizeJoinLogin(osUser) // a login is never cut at a dot (task MPCX)
	label := host
	if osUser != "" && host != "" {
		label = host + "-" + osUser
	}
	if label == "" {
		label = "joined"
	}
	tok, err := MintToken()
	if err != nil {
		return nil, err
	}
	now := s.joinNow()
	id := fmt.Sprintf("ep_%d", now.UnixNano())
	if err := s.Store.RedeemJoinCode(HashToken(code), now, id, label, HashToken(tok), host, osUser); err != nil {
		return nil, err
	}
	if ep, err := s.Store.EndpointByTokenHash(HashToken(tok)); err == nil {
		label = ep.Label
	}
	what := "JOINED " + label
	if et, err := s.Store.EndpointTrustOf(id); err == nil && et.Trust != "" {
		what += strings.TrimRight(" · "+et.Trust+" (join code) "+et.Role, " ")
		// A trusted code's word goes on the machine it enrolled as
		// (claude-fleet#3300): every login there holds it.
		if et.Trust == TrustTrusted {
			if m, err := s.trustMachine(id, TrustTrusted, "join:"+label, false, now); err != nil {
				log.Printf("join %s: trust machine: %v", id, err)
			} else if m != "" {
				what += " → machine " + strings.ToLower(firstLabel(m))
			}
		}
	}
	if err := s.Store.FleetAudit("node:"+host+"/"+osUser, "node_join", "endpoint:"+id, what, "", now); err != nil {
		log.Printf("join audit: %v", err)
	}
	return s.joinResponse(r, id, label, tok, osUser), nil
}

// joinResponse is the node pass for an enrolled endpoint and its token.
func (s *Server) joinResponse(r *http.Request, id, label, tok, osUser string) *NodeJoinResponse {
	out := &NodeJoinResponse{
		EndpointID: id, Label: label, Token: tok, Hub: s.nodeHubURL(r),
		// The hub's word on admin, as the hello will read it (nodeAdminOK):
		// a member's device never is one (task MPCX).
		Admin: s.isFleetAdmin(osUser) && !s.memberDevice(id), Dist: s.distNames(), Kind: store.NodeKindFixed,
	}
	if s.SSHCA != nil {
		out.SSHCA = s.SSHCA.PublicKey()
	}
	return out
}

// sanitizeJoinField keeps a reported hostname / login to a label-safe form.
// Informational only — it names the endpoint; the agent reports its real
// identity on the control channel.
func sanitizeJoinField(v string) string {
	v = strings.TrimSpace(v)
	if i := strings.IndexByte(v, '.'); i > 0 {
		v = v[:i] // mac-a.local → mac-a
	}
	var b strings.Builder
	for _, c := range v {
		if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '-' || c == '_' {
			b.WriteRune(c)
		}
		if b.Len() >= 32 {
			break
		}
	}
	return b.String()
}

// distNames lists the binaries this hub serves, by their <os>-<arch> name.
func (s *Server) distNames() []string {
	out := []string{}
	for _, os_ := range []string{"darwin", "linux"} {
		for _, arch := range []string{"amd64", "arm64"} {
			if s.distPath(os_+"-"+arch) != "" {
				out = append(out, os_+"-"+arch)
			}
		}
	}
	return out
}

// distPath is the ccquota for one <os>-<arch> a node downloads: the stable
// release's own (the one every follower is handed — held back while a canary
// tries a new one), else the image's FleetDistDir. A release's ccquota is
// built from its commit by the train (fleet_publish.go's dist), and the hub is
// no longer redeployed for a node-only change — so the image's copy can be
// older than stable, and install-sync holds a login's agent to
// prod-<stable short>. "" = none.
func (s *Server) distPath(name string) string {
	regular := func(p string) bool {
		st, err := os.Stat(p)
		return err == nil && st.Mode().IsRegular()
	}
	if rs := s.Releases; rs != nil {
		sha := rs.stable().SHA
		if held, ok := s.followerStable(""); ok {
			sha = held
		}
		if base := rs.dir(sha); base != "" && release.ValidSHA(sha) {
			if p := filepath.Join(base, release.ArtifactDir, "ccquota-"+name); regular(p) {
				return p
			}
		}
	}
	if s.FleetDistDir == "" {
		return ""
	}
	if p := filepath.Join(s.FleetDistDir, "ccquota-"+name); regular(p) {
		return p
	}
	return ""
}

// handleNodeDist serves the agent binary for one platform, with its SHA-256
// in X-Ccquota-Sha256 so the joining side can refuse a truncated download.
func (s *Server) handleNodeDist(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet && r.Method != http.MethodHead {
		w.Header().Set("Allow", "GET, HEAD")
		httpError(w, http.StatusMethodNotAllowed, "GET")
		return
	}
	if _, ok := s.nodeEndpoint(w, r); !ok {
		return
	}
	name := strings.TrimPrefix(r.URL.Path, "/v1/node/dist/")
	path := ""
	if distNameRE.MatchString(name) {
		path = s.distPath(name)
	}
	if path == "" {
		http.NotFound(w, r)
		return
	}
	f, err := os.Open(path)
	if err != nil {
		http.NotFound(w, r)
		return
	}
	defer f.Close()
	st, err := f.Stat()
	if err != nil || !st.Mode().IsRegular() {
		http.NotFound(w, r)
		return
	}
	h := sha256.New()
	if _, err := io.Copy(h, f); err != nil {
		httpError(w, http.StatusInternalServerError, err.Error())
		return
	}
	if _, err := f.Seek(0, io.SeekStart); err != nil {
		httpError(w, http.StatusInternalServerError, err.Error())
		return
	}
	w.Header().Set("Content-Type", "application/octet-stream")
	w.Header().Set("X-Ccquota-Sha256", hex.EncodeToString(h.Sum(nil)))
	http.ServeContent(w, r, "ccquota", st.ModTime(), f)
}

// handleNodeSelf answers "does the hub see me": this endpoint's roster row,
// or status "never" before its agent has connected once.
func (s *Server) handleNodeSelf(w http.ResponseWriter, r *http.Request) {
	ep, ok := s.nodeEndpoint(w, r)
	if !ok {
		return
	}
	w.Header().Set("Cache-Control", "no-store")
	snap, err := s.Nodes(time.Now())
	if err != nil {
		httpError(w, http.StatusInternalServerError, err.Error())
		return
	}
	for _, n := range snap.Nodes {
		if n.EndpointID == ep.ID {
			// The lease's credsep gate (claude-fleet#2295), said where the
			// node's proxy reads its road: a gated login routes central.
			if _, err := s.Store.PrincipalForLogin(n.Hostname, n.OSUser); err == nil && credsepGated(n.Credsep) {
				n.CredsepGate = LeaseNotSeparated
			}
			// cred_route judged on the name the lease judges it on
			// (nodeIdentity), so the proxy's word and the lease never part
			if settings, err := s.trustSettings(time.Now()); err == nil {
				host, _ := s.nodeIdentity(ep)
				n.CredRoute = s.endpointCredRoute(ep.ID, host, settings)
			}
			n.SignIn = s.signInCount()
			writeJSON(w, http.StatusOK, n)
			return
		}
	}
	// Never connected: the enrollment's machine name is all there is, and
	// trust (claude-fleet#1968) is read off it like the roster does.
	settings, _ := s.trustSettings(time.Now())
	trust, src := s.endpointTrust(ep.ID, ep.Hostname, settings)
	out := map[string]any{"endpoint_id": ep.ID, "status": "never", "trust": trust}
	if src != "" {
		out["trust_source"] = src
	}
	host, _ := s.nodeIdentity(ep) // the lease's name for it (fleet_creds.go)
	if route := s.endpointCredRoute(ep.ID, host, settings); route != "" {
		out["cred_route"] = route // fleet_cred_route.go
	}
	if role := s.endpointRole(ep.ID); role != "" {
		out["role"] = role // client or managed (claude-fleet#4886)
	}
	if c := s.signInCount(); c != nil {
		out["signin"] = c
	}
	writeJSON(w, http.StatusOK, out)
}
