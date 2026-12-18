package api

import (
	"bytes"
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
	"unicode/utf8"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// The hub as its own OAuth authorization server for /mcp (task T4DN), per the
// MCP authorization spec (revision 2026-07-28): a person's agent finds where to
// sign in from /mcp's 401 (resource_metadata), signs the person in with the
// hub's own sign-in (GitHub / WeChat / mail), shows them what it asks on a
// consent page, and gets tokens that resolve to ONE agent grant — the same row a
// personal key is, so the console lists, and revokes, both alike.
//
//	GET  /.well-known/oauth-protected-resource[/mcp]   RFC 9728
//	GET  /.well-known/oauth-authorization-server       RFC 8414
//	POST /oauth/register                               RFC 7591 (DCR, public clients)
//	GET  /oauth/authorize                              checks the client, then the console's consent page
//	GET  /v1/me/oauth/request?<authorize query>        what the consent page shows
//	POST /v1/me/oauth/approve                          the person's answer → the redirect
//	POST /oauth/token                                  authorization_code (PKCE S256) · refresh_token (rotated)
//
// Clients: a Client ID Metadata Document (an https URL as client_id — what
// claude.ai prefers) fetched with no redirect, no private address, ≤64 KB, kept
// a day; or a registered client (DCR, what Codex and Gemini CLI use). Every
// client is public (no secret): PKCE S256 is required, the redirect must match
// exactly — a loopback one with its port ignored (a CLI picks a free port) — and
// the authorization response carries iss (RFC 9207). A refresh token works once;
// presenting a spent one revokes the whole grant (a replay means it leaked).
const (
	protectedResourcePath = "/.well-known/oauth-protected-resource"
	authServerMetaPath    = "/.well-known/oauth-authorization-server"
	OAuthRegisterPath     = "/oauth/register"
	OAuthAuthorizePath    = "/oauth/authorize"
	OAuthTokenPath        = "/oauth/token"
	MeOAuthRequestPath    = "/v1/me/oauth/request"
	MeOAuthApprovePath    = "/v1/me/oauth/approve"
	// oauthConsentPage is the console page the authorize step hands the browser to.
	oauthConsentPage = "/oauth/authorize"
	oauthCodeTTL     = 10 * time.Minute
	cimdTTL          = 24 * time.Hour
	cimdMaxBytes     = 64 << 10
)

// oauthDefaultPermissions are what a client that asks for nothing beyond read
// gets offered: what Tokenman's connector needs to be of use — look, talk to a
// session, start one or a schedule (schedule_create is worker:start), stop it.
// Until 2026-12-03 this was read + talk, and an unverified client's page
// started at read alone, so WorkBuddy users who just pressed 允许 got a
// read-only grant and every schedule_create was refused. Since 2026-12-03 the
// operator's call: every box starts ticked, answer (it answers a session's
// permission questions for the person) included; the person may untick
// any of them, and an unlisted client's page still starts at read alone.
// Running a saved profile and managing its tools require distinct, explicit opt-ins.
var oauthDefaultPermissions = []string{"read", "talk", "start", "stop", "answer"}

// oauthIssuer is the issuer (and /mcp's resource) as the request's host knows
// it: the connector's listed address (MCPPublicURL, tokenman.io) when the
// request came in there, else the hub's one configured address.
func (s *Server) oauthIssuer(r *http.Request) string {
	if m := s.mcpPublicFor(r); m != "" {
		return m
	}
	return s.nodeHubURL(r)
}

// mcpPublicFor is MCPPublicURL when r arrived on its host, else "".
func (s *Server) mcpPublicFor(r *http.Request) string {
	if s.MCPPublicURL == "" || r == nil {
		return ""
	}
	if u, err := url.Parse(s.MCPPublicURL); err == nil && strings.EqualFold(u.Hostname(), reqHostname(r)) {
		return s.MCPPublicURL
	}
	return ""
}

// oauthIssuers are the issuers this hub answers for: the configured address
// and the connector's listed one.
func (s *Server) oauthIssuers(r *http.Request) []string {
	out := []string{s.nodeHubURL(r)}
	if s.MCPPublicURL != "" && s.MCPPublicURL != out[0] {
		out = append(out, s.MCPPublicURL)
	}
	return out
}

// issuerForResource is the issuer a sign-in for resource belongs to (the
// redirect's iss): the listed address when resource is its /mcp, else this
// request's own.
func (s *Server) issuerForResource(r *http.Request, resource string) string {
	res := strings.TrimRight(resource, "/")
	if s.MCPPublicURL != "" && (res == s.MCPPublicURL+"/mcp" || res == s.MCPPublicURL) {
		return s.MCPPublicURL
	}
	return s.oauthIssuer(r)
}

func oauthCORS(w http.ResponseWriter, r *http.Request) bool {
	h := w.Header()
	h.Set("Access-Control-Allow-Origin", "*")
	h.Set("Access-Control-Allow-Headers", "Content-Type, Authorization, Mcp-Protocol-Version")
	h.Set("Access-Control-Allow-Methods", "GET, POST, OPTIONS")
	if r.Method == http.MethodOptions {
		w.WriteHeader(http.StatusNoContent)
		return true
	}
	return false
}

func oauthScopesSupported() []string {
	out := append([]string{}, agentPermissionOrder...)
	seen := map[string]bool{}
	for _, w := range agentPermissionOrder {
		for _, x := range agentPermissions[w] {
			if !seen[x] {
				seen[x] = true
				out = append(out, x)
			}
		}
	}
	return out
}

// handleProtectedResource serves the RFC 9728 metadata for /mcp.
func (s *Server) handleProtectedResource(w http.ResponseWriter, r *http.Request) {
	if oauthCORS(w, r) {
		return
	}
	if !s.agentDoorOn() {
		http.NotFound(w, r)
		return
	}
	base := s.oauthIssuer(r)
	writeJSON(w, http.StatusOK, map[string]any{
		"resource":                 base + "/mcp",
		"authorization_servers":    []string{base},
		"scopes_supported":         oauthScopesSupported(),
		"bearer_methods_supported": []string{"header"},
		"resource_name":            "Tokenman",
	})
}

// handleAuthServerMeta serves the RFC 8414 metadata.
func (s *Server) handleAuthServerMeta(w http.ResponseWriter, r *http.Request) {
	if oauthCORS(w, r) {
		return
	}
	if !s.agentDoorOn() {
		http.NotFound(w, r)
		return
	}
	base := s.oauthIssuer(r)
	writeJSON(w, http.StatusOK, map[string]any{
		"issuer":                                           base,
		"authorization_endpoint":                           s.nodeHubURL(r) + OAuthAuthorizePath, // the browser's sign-in lives there
		"token_endpoint":                                   base + OAuthTokenPath,
		"registration_endpoint":                            base + OAuthRegisterPath,
		"response_types_supported":                         []string{"code"},
		"grant_types_supported":                            []string{"authorization_code", "refresh_token"},
		"code_challenge_methods_supported":                 []string{"S256"},
		"token_endpoint_auth_methods_supported":            []string{"none", privateKeyJWT},
		"token_endpoint_auth_signing_alg_values_supported": []string{"RS256"},
		"scopes_supported":                                 oauthScopesSupported(),
		"client_id_metadata_document_supported":            true,
		"authorization_response_iss_parameter_supported":   true,
	})
}

func oauthError(w http.ResponseWriter, status int, code, desc string) {
	w.Header().Set("Cache-Control", "no-store")
	writeJSON(w, status, map[string]string{"error": code, "error_description": desc})
}

// --- clients -----------------------------------------------------------------

func isLoopbackHost(h string) bool {
	return h == "localhost" || h == "127.0.0.1" || h == "::1" || h == "[::1]"
}

// privateUseSchemes are the native apps' own callback schemes a client may
// register (RFC 8252 §7.1): WorkBuddy (and its sibling CodeBuddy) hand the
// sign-in back to the app as workbuddy://workbuddy/mcp/<server>/oauth/callback.
// Only these names — never an arbitrary scheme another app could claim.
var privateUseSchemes = map[string]bool{"workbuddy": true, "codebuddy": true}

// redirectAllowed says whether a client may register uri: https anywhere,
// http to a loopback address (a CLI's local callback), or a listed native
// app's own scheme. Nothing else — no other scheme, no fragment, no userinfo.
func redirectAllowed(uri string) bool {
	u, err := url.Parse(uri)
	if err != nil || u.Fragment != "" || u.User != nil || u.Host == "" || len(uri) > 512 {
		return false
	}
	switch u.Scheme {
	case "https":
		return true
	case "http":
		return isLoopbackHost(u.Hostname())
	}
	return privateUseSchemes[u.Scheme]
}

// redirectMatches compares the redirect an authorize request names with one
// the client registered: exactly, except a loopback one's port (RFC 8252 §7.3).
func redirectMatches(registered, asked string) bool {
	if registered == asked {
		return true
	}
	a, err1 := url.Parse(registered)
	b, err2 := url.Parse(asked)
	if err1 != nil || err2 != nil || a.Scheme != "http" || b.Scheme != "http" {
		return false
	}
	if !isLoopbackHost(a.Hostname()) || a.Hostname() != b.Hostname() {
		return false
	}
	return a.Path == b.Path && a.RawQuery == b.RawQuery && b.Fragment == "" && b.User == nil
}

// handleOAuthRegister serves dynamic client registration for public clients.
func (s *Server) handleOAuthRegister(w http.ResponseWriter, r *http.Request) {
	if oauthCORS(w, r) {
		return
	}
	if !s.agentDoorOn() {
		http.NotFound(w, r)
		return
	}
	if r.Method != http.MethodPost {
		w.Header().Set("Allow", "POST")
		oauthError(w, http.StatusMethodNotAllowed, "invalid_request", "POST")
		return
	}
	if !s.budget("oauth-client", newOAuthClientBudget).allow(r, time.Now()) {
		w.Header().Set("Retry-After", "60")
		oauthError(w, http.StatusTooManyRequests, "temporarily_unavailable", "too many registrations from this address; retry later")
		return
	}
	var in struct {
		RedirectURIs []string `json:"redirect_uris"`
		ClientName   string   `json:"client_name"`
		AuthMethod   string   `json:"token_endpoint_auth_method"`
	}
	raw, err := io.ReadAll(http.MaxBytesReader(w, r.Body, 16<<10))
	if err != nil || json.Unmarshal(raw, &in) != nil {
		oauthError(w, http.StatusBadRequest, "invalid_client_metadata", "a JSON client metadata object")
		return
	}
	if len(in.RedirectURIs) == 0 || len(in.RedirectURIs) > 10 {
		oauthError(w, http.StatusBadRequest, "invalid_redirect_uri", "1 to 10 redirect_uris")
		return
	}
	for _, u := range in.RedirectURIs {
		if !redirectAllowed(u) {
			oauthError(w, http.StatusBadRequest, "invalid_redirect_uri", "https, http to a loopback address, or workbuddy:// / codebuddy://: "+u)
			return
		}
	}
	name := oneLine(in.ClientName)
	if utf8.RuneCountInString(name) > 100 {
		name = string([]rune(name)[:100])
	}
	c := store.OAuthClient{ClientID: "tmc_" + agentID(), Kind: "dcr", Name: name,
		RedirectURIs: in.RedirectURIs, CreatedAt: time.Now().UTC()}
	if err := s.putOAuthClient(c); errors.Is(err, store.ErrOAuthClientsFull) {
		w.Header().Set("Retry-After", "3600")
		oauthError(w, http.StatusServiceUnavailable, "temporarily_unavailable", err.Error())
		return
	} else if err != nil {
		oauthError(w, http.StatusInternalServerError, "server_error", err.Error())
		return
	}
	writeJSON(w, http.StatusCreated, map[string]any{
		"client_id": c.ClientID, "client_id_issued_at": c.CreatedAt.Unix(),
		"client_name": c.Name, "redirect_uris": c.RedirectURIs,
		"token_endpoint_auth_method": "none",
		"grant_types":                []string{"authorization_code", "refresh_token"},
		"response_types":             []string{"code"},
	})
}

// isCIMD says whether a client_id is a metadata document's URL.
func isCIMD(id string) bool {
	u, err := url.Parse(id)
	return err == nil && u.Scheme == "https" && u.Host != "" && u.Path != "" && u.Path != "/" &&
		u.Fragment == "" && u.User == nil && len(id) <= 512
}

// cimdFetch is how a metadata document is fetched; a test swaps it.
var cimdFetch = fetchCIMD

// publicDialer refuses every address that is not on the public internet, so a
// client_id can never make the hub reach into its own network.
var publicDialer = &net.Dialer{Timeout: 5 * time.Second, Control: func(_, address string, _ syscall.RawConn) error {
	host, _, err := net.SplitHostPort(address)
	if err != nil {
		return err
	}
	ip := net.ParseIP(host)
	if ip == nil || ip.IsLoopback() || ip.IsPrivate() || ip.IsLinkLocalUnicast() || ip.IsLinkLocalMulticast() ||
		ip.IsUnspecified() || ip.IsMulticast() || ip.IsInterfaceLocalMulticast() ||
		(ip.To4() != nil && ip.To4()[0] == 100 && ip.To4()[1]&0xc0 == 64) { // 100.64/10 (CGNAT, tailnets)
		return fmt.Errorf("not a public address: %s", host)
	}
	return nil
}}

var cimdClient = &http.Client{
	Timeout:       8 * time.Second,
	Transport:     &http.Transport{DialContext: publicDialer.DialContext, TLSHandshakeTimeout: 5 * time.Second},
	CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
}

func fetchCIMD(ctx context.Context, id string) ([]byte, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, id, nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("Accept", "application/json")
	resp, err := cimdClient.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("metadata document answered %d", resp.StatusCode)
	}
	b, err := io.ReadAll(io.LimitReader(resp.Body, cimdMaxBytes+1))
	if err != nil {
		return nil, err
	}
	if len(b) > cimdMaxBytes {
		return nil, errors.New("metadata document over 64 KB")
	}
	return b, nil
}

// cimdLocks keeps two authorize requests from fetching one document at once.
var cimdLocks sync.Map

// oauthClient finds a client: a registered one, or a metadata document
// (fetched, checked and kept a day).
func (s *Server) oauthClient(r *http.Request, id string) (store.OAuthClient, error) {
	ctx := r.Context()
	if id == "" {
		return store.OAuthClient{}, errors.New("client_id is required")
	}
	c, err := s.Store.OAuthClient(id)
	if err == nil && (c.Kind != "cimd" || time.Since(c.CreatedAt) < cimdTTL) {
		return c, nil
	}
	if err != nil && !errors.Is(err, sql.ErrNoRows) {
		return c, err
	}
	if !isCIMD(id) {
		return c, errors.New("unknown client_id: register it first (" + OAuthRegisterPath + ")")
	}
	if !s.budget("oauth-client", newOAuthClientBudget).allow(r, time.Now()) {
		return c, errors.New("too many new clients from this address; retry later")
	}
	mu, _ := cimdLocks.LoadOrStore(id, &sync.Mutex{})
	mu.(*sync.Mutex).Lock()
	defer mu.(*sync.Mutex).Unlock()
	doc, err := cimdDocument(ctx, id, true)
	if err != nil {
		return c, err
	}
	if !cimdPublicOK(doc.AuthMethod, doc.AuthMethods) {
		return c, errors.New("the client metadata document must use token_endpoint_auth_method none or private_key_jwt")
	}
	if len(doc.RedirectURIs) == 0 || len(doc.RedirectURIs) > 10 {
		return c, errors.New("client metadata document needs 1 to 10 redirect_uris")
	}
	for _, u := range doc.RedirectURIs {
		if !redirectAllowed(u) {
			return c, errors.New("redirect_uri not allowed: " + u)
		}
	}
	c = store.OAuthClient{ClientID: id, Kind: "cimd", Name: oneLine(doc.ClientName),
		RedirectURIs: doc.RedirectURIs, CreatedAt: time.Now().UTC()}
	if utf8.RuneCountInString(c.Name) > 100 {
		c.Name = string([]rune(c.Name)[:100])
	}
	return c, s.putOAuthClient(c)
}

// cimdDoc is the part of a Client ID Metadata Document the hub reads.
type cimdDoc struct {
	ClientID     string          `json:"client_id"`
	ClientName   string          `json:"client_name"`
	RedirectURIs []string        `json:"redirect_uris"`
	AuthMethod   string          `json:"token_endpoint_auth_method"`
	AuthMethods  []string        `json:"token_endpoint_auth_methods_supported"`
	JWKSURI      string          `json:"jwks_uri"`
	JWKS         json.RawMessage `json:"jwks"`
}

// cimdDocTTL is how long a fetched document answers the token endpoint from
// memory: a sign-in reads it at the authorize step and again at the token one.
const cimdDocTTL = 10 * time.Minute

type cimdDocEntry struct {
	doc cimdDoc
	at  time.Time
}

var cimdDocs sync.Map // client_id → cimdDocEntry

// cimdDocument fetches (or, unless fresh, recalls) and checks a client's
// metadata document: JSON naming its own URL as client_id.
func cimdDocument(ctx context.Context, id string, fresh bool) (cimdDoc, error) {
	if e, ok := cimdDocs.Load(id); ok && !fresh && time.Since(e.(cimdDocEntry).at) < cimdDocTTL {
		return e.(cimdDocEntry).doc, nil
	}
	raw, err := cimdFetch(ctx, id)
	if err != nil {
		return cimdDoc{}, fmt.Errorf("client metadata document: %v", err)
	}
	var doc cimdDoc
	if err := json.Unmarshal(raw, &doc); err != nil {
		return doc, errors.New("client metadata document is not JSON")
	}
	if doc.ClientID != id {
		return doc, errors.New("client metadata document names another client_id")
	}
	cimdDocs.Store(id, cimdDocEntry{doc, time.Now()})
	return doc, nil
}

// cimdPublicOK says whether a metadata document's client may sign in here at
// all: it uses no client authentication, or private_key_jwt (verified against
// its own published keys — clientAuth), or lists none among what it supports.
// ChatGPT's document prefers private_key_jwt and lists ["none",
// "private_key_jwt"] (task T4DN). A client_secret method is refused: a
// metadata document has no secret.
func cimdPublicOK(method string, supported []string) bool {
	if method == "" || method == "none" || method == privateKeyJWT {
		return true
	}
	for _, m := range supported {
		if m == "none" {
			return true
		}
	}
	return false
}

// clientHost is what the consent page names a client by besides its own name.
func clientHost(c store.OAuthClient) string {
	if u, err := url.Parse(c.ClientID); err == nil && c.Kind == "cimd" {
		return u.Host
	}
	for _, r := range c.RedirectURIs {
		if u, err := url.Parse(r); err == nil {
			return u.Host
		}
	}
	return ""
}

// clientKind is the console's agent label for a client, read from its host
// alone — a client's name is whatever it says about itself, so it never earns
// a known label. A metadata-document client's host is where its document
// lives; a registered client's is its redirect's (where its codes go). A
// loopback redirect (a CLI on the person's computer) says nothing: "other".
func clientKind(c store.OAuthClient) string {
	h := strings.ToLower(clientHost(c))
	if hn, _, err := net.SplitHostPort(h); err == nil {
		h = hn
	}
	for _, d := range []string{"claude.ai", "claude.com"} {
		if h == d || strings.HasSuffix(h, "."+d) {
			return "claude-ai"
		}
	}
	return "other"
}

// dcrGrantMaxTTL caps a connection the hub knows nothing about: a registered
// (DCR) client — anyone can register one and name it anything — and a
// metadata-document client whose host is not one the operator listed
// (OAuthClientHosts). Only a listed host's client keeps agentGrantMaxTTL.
const dcrGrantMaxTTL = 30 * 24 * time.Hour

// oauthDefaultClientHosts are the hosts known without configuration: the
// first-party ones clientKind already names.
// workbuddy.cn: Tencent WorkBuddy's connector service registers itself (DCR)
// with its callbacks there (knownClient).
var oauthDefaultClientHosts = []string{"claude.ai", "claude.com", "workbuddy.cn"}

// ParseOAuthClientHosts reads CCQUOTA_OAUTH_CLIENT_HOSTS: space- or
// comma-separated hostnames, each also covering the names under it. Unset is
// nil (the default list); "none" is an empty list.
func ParseOAuthClientHosts(v string) ([]string, error) {
	v = strings.TrimSpace(v)
	if v == "" {
		return nil, nil
	}
	if strings.EqualFold(v, "none") {
		return []string{}, nil
	}
	out := []string{}
	for _, h := range strings.FieldsFunc(v, func(r rune) bool { return r == ' ' || r == ',' || r == '\t' }) {
		h = strings.TrimPrefix(strings.ToLower(h), "*.")
		if h == "" || strings.ContainsAny(h, "/:@") || !strings.Contains(h, ".") {
			return nil, fmt.Errorf("not a hostname: %q", h)
		}
		out = append(out, h)
	}
	return out, nil
}

// knownClientHost says host is one of OAuthClientHosts, or a name under one.
func (s *Server) knownClientHost(host string) bool {
	list := s.OAuthClientHosts
	if list == nil {
		list = oauthDefaultClientHosts
	}
	h := strings.ToLower(host)
	if hn, _, err := net.SplitHostPort(h); err == nil {
		h = hn
	}
	for _, d := range list {
		if h == d || strings.HasSuffix(h, "."+d) {
			return true
		}
	}
	return false
}

// knownClient says c is a metadata-document client at a listed host: the one
// kind of client the hub has checked something about (its document is served
// from that host) AND the operator vouches for.
//
// A registered (DCR) client is known too when every address it registered to
// be sent back to is https on a listed host: whatever it calls itself, a code
// it is given can only land on that host, so the operator's word for the host
// is the word for the client (WorkBuddy registers this way, with callbacks on
// workbuddy.cn).
func (s *Server) knownClient(c store.OAuthClient) bool {
	if c.Kind == "cimd" {
		return s.knownClientHost(clientHost(c))
	}
	if c.Kind != "dcr" || len(c.RedirectURIs) == 0 {
		return false
	}
	for _, ru := range c.RedirectURIs {
		u, err := url.Parse(ru)
		if err != nil || u.Scheme != "https" || u.User != nil || !s.knownClientHost(u.Hostname()) {
			return false
		}
	}
	return true
}

// clientGrantMaxTTL is the longest connection c may be given.
func (s *Server) clientGrantMaxTTL(c store.OAuthClient) time.Duration {
	// a registered client keeps the 30-day cap even when its callbacks are on
	// a listed host (knownClient): the year is a metadata document's
	if c.Kind == "cimd" && s.knownClient(c) {
		return agentGrantMaxTTL
	}
	return dcrGrantMaxTTL
}

// oauthClientsMax is the default bound on stored clients (OAuthClientsMax).
const oauthClientsMax = 5000

func (s *Server) oauthClientsMax() int {
	if s.OAuthClientsMax > 0 {
		return s.OAuthClientsMax
	}
	return oauthClientsMax
}

// oauthClientBudget is each source's allowance of new clients — a
// registration, or a metadata document fetched for a client not held fresh —
// in front of the global bound: a burst, then one a minute.
func newOAuthClientBudget() *clientBudget {
	return &clientBudget{burst: 20, perSec: 1.0 / 60, max: 4096}
}

// putOAuthClient stores c within the bound: the oldest clients no grant and
// no pending code names make room; none to drop ⇒ store.ErrOAuthClientsFull.
func (s *Server) putOAuthClient(c store.OAuthClient) error {
	return s.Store.PutOAuthClientBounded(c, s.oauthClientsMax(), time.Now().UTC())
}

// --- authorize -----------------------------------------------------------------

// authzRequest is one checked authorization request.
type authzRequest struct {
	client      store.OAuthClient
	redirectURI string
	state       string
	challenge   string
	resource    string
	permissions []string
}

// checkAuthorize checks an authorize query. redirectOK says the redirect is
// the client's own, so an error may be sent back to it; otherwise the error
// is shown to the person and the browser goes nowhere.
func (s *Server) checkAuthorize(r *http.Request, q url.Values) (a authzRequest, redirectOK bool, code, desc string) {
	c, err := s.oauthClient(r, q.Get("client_id"))
	if err != nil {
		return a, false, "invalid_client", err.Error()
	}
	a.client = c
	ru := q.Get("redirect_uri")
	if ru == "" && len(c.RedirectURIs) == 1 {
		ru = c.RedirectURIs[0]
	}
	ok := false
	for _, reg := range c.RedirectURIs {
		if redirectMatches(reg, ru) {
			ok = true
			break
		}
	}
	if !ok {
		return a, false, "invalid_request", "redirect_uri is not one this client registered"
	}
	a.redirectURI, a.state = ru, q.Get("state")
	if q.Get("response_type") != "code" {
		return a, true, "unsupported_response_type", "response_type must be code"
	}
	a.challenge = q.Get("code_challenge")
	if q.Get("code_challenge_method") != "S256" || len(a.challenge) < 43 || len(a.challenge) > 128 {
		return a, true, "invalid_request", "PKCE is required: code_challenge with code_challenge_method S256"
	}
	if res := q.Get("resource"); res != "" {
		ok := false
		for _, base := range s.oauthIssuers(r) {
			if strings.TrimRight(res, "/") == base+"/mcp" || strings.TrimRight(res, "/") == base {
				ok = true
			}
		}
		if !ok {
			return a, true, "invalid_target", "this server only issues tokens for " + s.oauthIssuer(r) + "/mcp"
		}
		a.resource = res
	}
	for _, w := range strings.Fields(q.Get("scope")) {
		if _, ok := agentPermissions[w]; ok && !hasString(a.permissions, w) {
			a.permissions = append(a.permissions, w)
			continue
		}
		for _, pw := range agentPermissionOrder {
			if hasString(agentPermissions[pw], w) && !hasString(a.permissions, pw) {
				a.permissions = append(a.permissions, pw)
			}
		}
	}
	if len(a.permissions) == 0 || (len(a.permissions) == 1 && a.permissions[0] == "read") {
		a.permissions = append([]string{}, oauthDefaultPermissions...)
	}
	if !hasString(a.permissions, "read") {
		a.permissions = append([]string{"read"}, a.permissions...)
	}
	return a, true, "", ""
}

// authzRedirect is the client's redirect with the given parameters, iss always.
func (s *Server) authzRedirect(r *http.Request, a authzRequest, params url.Values) string {
	u, _ := url.Parse(a.redirectURI)
	q := u.Query()
	for k, v := range params {
		q[k] = v
	}
	if a.state != "" {
		q.Set("state", a.state)
	}
	q.Set("iss", s.issuerForResource(r, a.resource))
	u.RawQuery = q.Encode()
	return u.String()
}

// handleOAuthAuthorize checks the client and hands the browser to the
// console's consent page (which signs the person in first when needed).
func (s *Server) handleOAuthAuthorize(w http.ResponseWriter, r *http.Request) {
	if !s.agentDoorOn() {
		http.NotFound(w, r)
		return
	}
	if r.Method != http.MethodGet {
		w.Header().Set("Allow", "GET")
		httpError(w, http.StatusMethodNotAllowed, "GET")
		return
	}
	a, redirectOK, code, desc := s.checkAuthorize(r, r.URL.Query())
	if code != "" {
		b, _ := json.Marshal(map[string]string{"error": code, "error_description": desc})
		s.recordOAuthFailure(r, "authorize", http.StatusBadRequest, b)
		if redirectOK {
			http.Redirect(w, r, s.authzRedirect(r, a, url.Values{"error": {code}, "error_description": {desc}}), http.StatusFound)
			return
		}
		w.Header().Set("Cache-Control", "no-store")
		w.Header().Set("Content-Type", "text/plain; charset=utf-8")
		w.WriteHeader(http.StatusBadRequest)
		fmt.Fprintf(w, "Tokenman could not start this sign-in: %s (%s)\n", desc, code)
		return
	}
	// re-encoded: a client may send its URLs raw, and the sign-in only carries
	// a clean address back (appReturnOK)
	http.Redirect(w, r, appURL(oauthConsentPage)+"?"+r.URL.Query().Encode(), http.StatusFound)
}

// handleMeOAuthRequest is what the consent page shows.
func (s *Server) handleMeOAuthRequest(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	if _, ok := s.agentPerson(w, r); !ok {
		return
	}
	a, _, code, desc := s.checkAuthorize(r, r.URL.Query())
	if code != "" {
		oauthError(w, http.StatusBadRequest, code, desc)
		return
	}
	name := a.client.Name
	if name == "" {
		name = clientHost(a.client)
	}
	days, maxDays := int(agentGrantDefaultTTL/(24*time.Hour)), int(s.clientGrantMaxTTL(a.client)/(24*time.Hour))
	if days > maxDays {
		days = maxDays
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"client":          map[string]string{"id": a.client.ClientID, "name": name, "kind": a.client.Kind, "host": clientHost(a.client)},
		"redirect_uri":    a.redirectURI,
		"permissions":     a.permissions,
		"all_permissions": agentPermissionOrder,
		"days":            days,
		"max_days":        maxDays,
		// verified: the hub checked something AND vouches for it — a
		// metadata document served from a host the operator lists. Anything
		// else starts with read alone ticked. A registered client's name is
		// self-reported (the page leads with where it sends the person back
		// to); a metadata-document client is led by its document's host, its
		// name shown as that site's own word.
		"verified": s.knownClient(a.client),
	})
}

// handleMeOAuthApprove takes the person's answer and mints the code.
func (s *Server) handleMeOAuthApprove(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	if r.Method != http.MethodPost {
		w.Header().Set("Allow", "POST")
		httpError(w, http.StatusMethodNotAllowed, "POST")
		return
	}
	person, ok := s.agentPerson(w, r)
	if !ok {
		return
	}
	var in struct {
		Query       string   `json:"query"`
		Permissions []string `json:"permissions"`
		Days        int      `json:"days"`
		Approve     bool     `json:"approve"`
	}
	if !readJSONBody(w, r, &in) {
		return
	}
	q, err := url.ParseQuery(strings.TrimPrefix(in.Query, "?"))
	if err != nil {
		oauthError(w, http.StatusBadRequest, "invalid_request", "query")
		return
	}
	a, redirectOK, code, desc := s.checkAuthorize(r, q)
	if code != "" {
		if !redirectOK {
			oauthError(w, http.StatusBadRequest, code, desc)
			return
		}
		writeJSON(w, http.StatusOK, map[string]string{"redirect": s.authzRedirect(r, a, url.Values{"error": {code}, "error_description": {desc}})})
		return
	}
	now := time.Now().UTC()
	if !in.Approve {
		_ = s.Store.HubAudit(person, "agent_oauth_deny", a.client.ClientID, "ok", "", now)
		writeJSON(w, http.StatusOK, map[string]string{"redirect": s.authzRedirect(r, a, url.Values{"error": {"access_denied"}})})
		return
	}
	words := in.Permissions
	if len(words) == 0 && s.knownClient(a.client) {
		// a page that posted no ticks at all (a script that lost its state)
		// gets what the page offered a known client, never silently read
		// alone; the page itself always posts read at least
		for _, word := range a.permissions {
			if word != "runtime" && word != "plugins" {
				words = append(words, word)
			}
		}
	}
	scopes, err := agentScopes(words)
	if err != nil {
		httpError(w, http.StatusBadRequest, err.Error())
		return
	}
	ttl, err := agentGrantTTL(in.Days)
	if err != nil {
		httpError(w, http.StatusBadRequest, err.Error())
		return
	}
	if max := s.clientGrantMaxTTL(a.client); ttl > max {
		ttl = max
	}
	codeTok, err := randomToken(32)
	if err != nil {
		httpError(w, http.StatusInternalServerError, err.Error())
		return
	}
	if err := s.Store.PutOAuthCode(HashToken(codeTok), store.OAuthCode{ClientID: a.client.ClientID, Person: person,
		Scopes: scopes, RedirectURI: a.redirectURI, Challenge: a.challenge, Resource: a.resource,
		TTLHours: int(ttl / time.Hour), ExpiresAt: now.Add(oauthCodeTTL)}); err != nil {
		httpError(w, http.StatusInternalServerError, err.Error())
		return
	}
	_ = s.Store.PruneOAuth(now)
	writeJSON(w, http.StatusOK, map[string]string{"redirect": s.authzRedirect(r, a, url.Values{"code": {codeTok}})})
}

// --- token -------------------------------------------------------------------

func pkceS256(verifier string) string {
	sum := sha256.Sum256([]byte(verifier))
	return base64.RawURLEncoding.EncodeToString(sum[:])
}

// issueAgentTokens mints an access + refresh pair for a grant.
func (s *Server) issueAgentTokens(w http.ResponseWriter, g store.AgentGrant, now time.Time) {
	access, err1 := agentSecret(agentAccessPrefix)
	refresh, err2 := agentSecret(agentRefreshPrefix)
	if err1 != nil || err2 != nil {
		oauthError(w, http.StatusInternalServerError, "server_error", "could not mint a token")
		return
	}
	accessExp := now.Add(agentAccessTTL)
	if g.ExpiresAt.Before(accessExp) {
		accessExp = g.ExpiresAt
	}
	if err := s.Store.PutOAuthToken(HashToken(access), g.ID, "access", accessExp); err != nil {
		oauthError(w, http.StatusInternalServerError, "server_error", err.Error())
		return
	}
	if err := s.Store.PutOAuthToken(HashToken(refresh), g.ID, "refresh", g.ExpiresAt); err != nil {
		oauthError(w, http.StatusInternalServerError, "server_error", err.Error())
		return
	}
	w.Header().Set("Cache-Control", "no-store")
	writeJSON(w, http.StatusOK, map[string]any{
		"access_token": access, "token_type": "Bearer",
		"expires_in":    int(accessExp.Sub(now).Seconds()),
		"refresh_token": refresh, "scope": strings.Join(g.Scopes, " "),
	})
}

// oauthRecorder keeps what a refused OAuth answer said.
type oauthRecorder struct {
	http.ResponseWriter
	status int
	body   bytes.Buffer
}

func (o *oauthRecorder) WriteHeader(c int) { o.status = c; o.ResponseWriter.WriteHeader(c) }
func (o *oauthRecorder) Write(b []byte) (int, error) {
	if o.status == 0 {
		o.status = http.StatusOK
	}
	if o.status >= 400 && o.body.Len() < 4096 {
		o.body.Write(b)
	}
	return o.ResponseWriter.Write(b)
}

// recordOAuthFailure files a refused step under its person (when the code or
// refresh token names one) and logs it: the hub's word for why an agent did not
// connect, readable by that person on 我的 → Agent (GET /v1/me/agents failures).
func (s *Server) recordOAuthFailure(r *http.Request, stage string, status int, body []byte) {
	var e struct {
		Error string `json:"error"`
		Desc  string `json:"error_description"`
	}
	_ = json.Unmarshal(body, &e)
	if e.Error == "" {
		e.Error, e.Desc = strconv.Itoa(status), strings.TrimSpace(string(body))
	}
	f := r.PostForm
	client := f.Get("client_id")
	if client == "" {
		client = assertionIssuer(f.Get("client_assertion"))
	}
	if client == "" {
		client = r.URL.Query().Get("client_id")
	}
	person := ""
	if c := f.Get("code"); c != "" {
		person, _ = s.Store.PeekOAuthCode(HashToken(c))
	} else if t := f.Get("refresh_token"); t != "" {
		if gid, _, _, _, err := s.Store.OAuthToken(HashToken(t)); err == nil {
			if g, err := s.Store.AgentGrant(gid); err == nil {
				person = g.Person
			}
		}
	}
	if person == "" {
		person = principalOf(r.Context())
	}
	log.Printf("oauth %s refused (%s · %s): %s %s", stage, client, f.Get("grant_type"), e.Error, e.Desc)
	if err := s.Store.RecordOAuthFailure(store.OAuthFailure{At: time.Now().UTC(), Person: person, ClientID: client,
		Stage: stage, Code: e.Error, Reason: e.Desc}); err != nil {
		log.Printf("oauth: record a refusal: %v", err)
	}
}

// handleOAuthToken serves the token endpoint; a refusal is recorded.
func (s *Server) handleOAuthToken(w http.ResponseWriter, r *http.Request) {
	rec := &oauthRecorder{ResponseWriter: w}
	s.oauthToken(rec, r)
	if rec.status >= 400 && s.agentDoorOn() && r.Method == http.MethodPost {
		s.recordOAuthFailure(r, "token", rec.status, rec.body.Bytes())
	}
}

func (s *Server) oauthToken(w http.ResponseWriter, r *http.Request) {
	if oauthCORS(w, r) {
		return
	}
	if !s.agentDoorOn() {
		http.NotFound(w, r)
		return
	}
	if r.Method != http.MethodPost {
		w.Header().Set("Allow", "POST")
		oauthError(w, http.StatusMethodNotAllowed, "invalid_request", "POST")
		return
	}
	r.Body = http.MaxBytesReader(w, r.Body, 16<<10)
	if err := r.ParseForm(); err != nil {
		oauthError(w, http.StatusBadRequest, "invalid_request", "a form-encoded body")
		return
	}
	now := time.Now().UTC()
	clientID, err := s.clientAuth(r, now)
	if err != nil {
		oauthError(w, http.StatusUnauthorized, "invalid_client", err.Error())
		return
	}
	switch r.PostForm.Get("grant_type") {
	case "authorization_code":
		c, err := s.Store.TakeOAuthCode(HashToken(r.PostForm.Get("code")), now)
		if err != nil {
			oauthError(w, http.StatusBadRequest, "invalid_grant", "authorization code unknown, expired or already used")
			return
		}
		if c.ClientID != clientID {
			oauthError(w, http.StatusBadRequest, "invalid_grant", "the code was issued to another client")
			return
		}
		if ru := r.PostForm.Get("redirect_uri"); ru != "" && ru != c.RedirectURI {
			oauthError(w, http.StatusBadRequest, "invalid_grant", "redirect_uri differs from the authorization request")
			return
		}
		v := r.PostForm.Get("code_verifier")
		if len(v) < 43 || len(v) > 128 || !constantTimeEqual(pkceS256(v), c.Challenge) {
			oauthError(w, http.StatusBadRequest, "invalid_grant", "code_verifier does not match")
			return
		}
		role, err := s.personRole(c.Person)
		if err != nil || role == "" || role == roleTrial {
			oauthError(w, http.StatusBadRequest, "invalid_grant", "the person who approved is no longer on the list")
			return
		}
		cl, _ := s.Store.OAuthClient(c.ClientID)
		name := cl.Name
		if name == "" {
			name = clientHost(cl)
		}
		if name == "" {
			name = "OAuth client"
		}
		ttl := time.Duration(c.TTLHours) * time.Hour
		if ttl <= 0 || ttl > agentGrantMaxTTL {
			ttl = agentGrantDefaultTTL
		}
		if max := s.clientGrantMaxTTL(cl); ttl > max {
			ttl = max
		}
		g := store.AgentGrant{ID: agentID(), Person: c.Person, Name: name, Client: clientKind(cl),
			Kind: store.AgentGrantOAuth, ClientID: c.ClientID, Scopes: c.Scopes, CreatedAt: now, ExpiresAt: now.Add(ttl)}
		if err := s.Store.AddAgentGrant(g, ""); err != nil {
			oauthError(w, http.StatusInternalServerError, "server_error", err.Error())
			return
		}
		_ = s.Store.HubAudit(c.Person, "agent_connect", g.ID, "ok",
			"oauth "+c.ClientID+" · "+strings.Join(g.Scopes, " ")+" · until "+g.ExpiresAt.Format(time.RFC3339), now)
		s.issueAgentTokens(w, g, now)
	case "refresh_token":
		tok := r.PostForm.Get("refresh_token")
		h := HashToken(tok)
		gid, kind, exp, used, err := s.Store.OAuthToken(h)
		if err != nil || kind != "refresh" || !strings.HasPrefix(tok, agentRefreshPrefix) {
			oauthError(w, http.StatusBadRequest, "invalid_grant", "unknown refresh token")
			return
		}
		g, err := s.Store.AgentGrant(gid)
		if err != nil || g.ClientID != clientID {
			oauthError(w, http.StatusBadRequest, "invalid_grant", "the refresh token belongs to another client")
			return
		}
		if !used.IsZero() {
			// A spent refresh token presented again: someone else holds a copy.
			// The whole connection goes; its person reconnects.
			_, _ = s.Store.RevokeAgentGrant(g.Person, g.ID, now)
			_ = s.Store.HubAudit(g.Person, "agent_revoke", g.ID, "refused", "refresh token replayed", now)
			oauthError(w, http.StatusBadRequest, "invalid_grant", "refresh token already used; the connection was revoked")
			return
		}
		if !g.Live(now) || !now.Before(exp) {
			oauthError(w, http.StatusBadRequest, "invalid_grant", "the connection expired or was revoked")
			return
		}
		if ok, err := s.Store.SpendOAuthRefresh(h, now); err != nil || !ok {
			oauthError(w, http.StatusBadRequest, "invalid_grant", "refresh token already used")
			return
		}
		s.issueAgentTokens(w, g, now)
	default:
		oauthError(w, http.StatusBadRequest, "unsupported_grant_type", "authorization_code or refresh_token")
	}
}
