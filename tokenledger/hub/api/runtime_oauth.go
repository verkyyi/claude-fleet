package api

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/url"
	"slices"
	"strings"
	"sync"
	"time"
)

type runtimeOAuth struct {
	Issuer, Token, Client, Method, ClientSecret, Refresh, Resource string
}

type runtimeMetadata struct {
	Issuer     string   `json:"issuer"`
	Register   string   `json:"registration_endpoint"`
	Authorize  string   `json:"authorization_endpoint"`
	Token      string   `json:"token_endpoint"`
	Methods    []string `json:"token_endpoint_auth_methods_supported"`
	Challenges []string `json:"code_challenge_methods_supported"`
}

func runtimeJSON(ctx context.Context, h *http.Client, method, endpoint, typ string, body io.Reader, headers map[string]string, dst any) error {
	req, e := http.NewRequestWithContext(ctx, method, endpoint, body)
	if e != nil {
		return errors.New("invalid endpoint")
	}
	req.Header.Set("Accept", "application/json")
	if typ != "" {
		req.Header.Set("Content-Type", typ)
	}
	for k, v := range headers {
		req.Header.Set(k, v)
	}
	resp, e := h.Do(req)
	if e != nil {
		return errors.New("service unavailable")
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return errors.New("remote request refused")
	}
	raw, e := io.ReadAll(io.LimitReader(resp.Body, 256<<10+1))
	if e != nil || len(raw) > 256<<10 || json.Unmarshal(raw, dst) != nil {
		return errors.New("invalid remote reply")
	}
	return nil
}

func (s *Server) runtimeMetadata(ctx context.Context, c runtimeConnection) (runtimeMetadata, string, error) {
	var md runtimeMetadata
	u, e := runtimeURL(c.URL)
	if e != nil {
		return md, "", e
	}
	origin := "https://" + u.Host
	client := s.remoteHTTP("", "", "")
	get := func(endpoint string, dst any) bool {
		return runtimeJSON(ctx, client, http.MethodGet, endpoint, "", nil, nil, dst) == nil
	}
	var resource struct {
		Resource string   `json:"resource"`
		Servers  []string `json:"authorization_servers"`
	}
	pr := origin + "/.well-known/oauth-protected-resource"
	if !get(pr+u.EscapedPath(), &resource) && !get(pr, &resource) {
		if c.Preset != "tavily" {
			return md, "", errors.New("no public OAuth resource metadata. Use a supported access token")
		}
		resource.Resource = c.URL
		resource.Servers = []string{origin + "/"}
	}
	want := strings.TrimRight(origin+u.EscapedPath(), "/")
	if strings.TrimRight(resource.Resource, "/") != want || len(resource.Servers) == 0 {
		return md, "", errors.New("OAuth resource mismatch")
	}
	issuer, e := runtimeURL(resource.Servers[0])
	if e != nil || issuer.RawQuery != "" {
		return md, "", errors.New("invalid issuer")
	}
	// A custom service cannot nominate an unrelated credential issuer. Known
	// cross-host providers are pinned to the domains listed in their metadata.
	expected := map[string]string{"atlassian": "auth.atlassian.com", "vercel": "vercel.com", "massive": "auth.massive.com", "figma": "api.figma.com", "supabase": "api.supabase.com", "stripe": "access.stripe.com", "context7": "clerk.context7.com"}[c.Preset]
	if expected == "" {
		expected = u.Hostname()
	}
	if !strings.EqualFold(issuer.Hostname(), expected) {
		return md, "", errors.New("untrusted authorization server")
	}
	prefix := "https://" + issuer.Host
	suffix := strings.TrimSuffix(issuer.EscapedPath(), "/")
	for _, endpoint := range []string{prefix + "/.well-known/oauth-authorization-server" + suffix, prefix + "/.well-known/openid-configuration" + suffix, prefix + suffix + "/.well-known/openid-configuration"} {
		md = runtimeMetadata{}
		if get(endpoint, &md) && md.Issuer != "" {
			break
		}
	}
	if md.Issuer != resource.Servers[0] || !slices.Contains(md.Challenges, "S256") {
		return md, "", errors.New("issuer or S256 proof key is unsupported")
	}
	for _, ep := range []string{md.Register, md.Token, md.Authorize} {
		to, e := runtimeURL(ep)
		if e != nil {
			return md, "", errors.New("OAuth client registration is unavailable")
		}
		if !strings.EqualFold(to.Hostname(), expected) && !(c.Preset == "vercel" && to.Hostname() == "api.vercel.com") && !(c.Preset == "figma" && to.Hostname() == "www.figma.com") && !(c.Preset == "supabase" && to.Hostname() == "supabase.com") {
			return md, "", errors.New("untrusted OAuth endpoint")
		}
	}
	return md, resource.Resource, nil
}

func (s *Server) runtimeBeginOAuth(ctx context.Context, pid string, d *runtimeDocument, ticket, origin string) (any, error) {
	p, ok := d.Pending[ticket]
	if !ok || p.Connection.Auth != "oauth" || p.Connection.OAuth != nil {
		return nil, errors.New("start a new connection")
	}
	if _, e := runtimeURL(origin); e != nil {
		return nil, errors.New("configure a public HTTPS address for Tokenman")
	}
	p.Redirect = origin + runtimeCallback
	if provider, registered := runtimeProviderFor(p.Connection.Preset); registered {
		if !s.runtimeClientReady(p.Connection) {
			return nil, errors.New("registered OAuth application unavailable")
		}
		p.Connection.OAuth = &runtimeOAuth{Issuer: provider.Issuer, Client: s.RuntimeApps[provider.App].ID, Method: "client_secret_post", Token: provider.Token}
		return s.runtimeAuthorizationURL(pid, d, ticket, p, provider.Authorize)
	}
	md, resource, e := s.runtimeMetadata(ctx, p.Connection)
	if e != nil {
		return nil, e
	}
	client := s.remoteHTTP("", "", "")
	method := "none"
	if len(md.Methods) > 0 && !slices.Contains(md.Methods, "none") {
		method = "client_secret_basic"
		if !slices.Contains(md.Methods, method) {
			method = "client_secret_post"
			if !slices.Contains(md.Methods, method) {
				return nil, errors.New("unsupported client authentication")
			}
		}
	}
	data, _ := json.Marshal(map[string]any{"client_name": "Tokenman", "redirect_uris": []string{p.Redirect}, "grant_types": []string{"authorization_code", "refresh_token"}, "response_types": []string{"code"}, "token_endpoint_auth_method": method})
	var registered struct {
		Client string `json:"client_id"`
		Secret string `json:"client_secret"`
		Method string `json:"token_endpoint_auth_method"`
	}
	if e = runtimeJSON(ctx, client, "POST", md.Register, "application/json", bytes.NewReader(data), nil, &registered); e != nil || registered.Client == "" || len(registered.Client) > 512 || (method != "none" && registered.Secret == "") || (registered.Method != "" && registered.Method != method) {
		return nil, errors.New("OAuth registration unavailable. Use another supported authentication method")
	}
	p.Connection.OAuth = &runtimeOAuth{Issuer: md.Issuer, Client: registered.Client, ClientSecret: registered.Secret, Method: method, Token: md.Token, Resource: resource}
	return s.runtimeAuthorizationURL(pid, d, ticket, p, md.Authorize)
}

func (s *Server) runtimeAuthorizationURL(pid string, d *runtimeDocument, ticket string, p runtimePending, authURL string) (any, error) {
	p.State, p.Verifier = runtimeRand(), runtimeRand()
	o := p.Connection.OAuth
	challenge := sha256.Sum256([]byte(p.Verifier))
	dest, _ := url.Parse(authURL)
	q := dest.Query()
	q.Set("state", p.State)
	q.Set("response_type", "code")
	q.Set("client_id", o.Client)
	q.Set("redirect_uri", p.Redirect)
	q.Set("code_challenge_method", "S256")
	q.Set("code_challenge", base64.RawURLEncoding.EncodeToString(challenge[:]))
	if o.Resource != "" {
		q.Set("resource", o.Resource)
	}
	if provider, registered := runtimeProviderFor(p.Connection.Preset); registered {
		q.Set("scope", provider.Scope)
		if provider.App == "google" {
			q.Set("access_type", "offline")
			q.Set("prompt", "select_account consent")
		}
	}
	if scope := map[string]string{"livepage": "workspace", "linear": "read", "notion": "default", "figma": "mcp:connect", "stripe": "mcp", "supabase": "organizations:read projects:read database:read", "sentry": "org:read", "tavily": "offline_access"}[p.Connection.Preset]; scope != "" {
		q.Set("scope", scope)
	}
	dest.RawQuery = q.Encode()
	d.Pending[ticket] = p
	if e := s.runtimeSave(pid, d); e != nil {
		return nil, e
	}
	return map[string]string{"authorize": dest.String()}, nil
}

func (s *Server) runtimeExchange(ctx context.Context, c *runtimeConnection, form url.Values) error {
	o := c.OAuth
	form.Set("client_id", o.Client)
	if o.Resource != "" {
		form.Set("resource", o.Resource)
	}
	clientSecret, err := s.runtimeClientSecret(c)
	if err != nil {
		return err
	}
	headers := map[string]string{}
	if o.Method == "client_secret_basic" {
		headers["Authorization"] = "Basic " + base64.StdEncoding.EncodeToString([]byte(url.QueryEscape(o.Client)+":"+url.QueryEscape(clientSecret)))
	} else if o.Method == "client_secret_post" {
		form.Set("client_secret", clientSecret)
	}
	var reply struct {
		Access  string `json:"access_token"`
		Type    string `json:"token_type"`
		Scope   string `json:"scope"`
		Expires int64  `json:"expires_in"`
		Refresh string `json:"refresh_token"`
	}
	e := runtimeJSON(ctx, s.remoteHTTP("", "", ""), "POST", o.Token, "application/x-www-form-urlencoded", strings.NewReader(form.Encode()), headers, &reply)
	if e != nil || !runtimeScopeOK(c.Preset, reply.Scope) || !strings.EqualFold(reply.Type, "bearer") || runtimeValidateSecret("bearer", reply.Access) != nil || reply.Expires < 0 || reply.Expires > 315360000 {
		return errors.New("authorization failed. Reconnect in the console")
	}
	c.Secret = reply.Access
	if reply.Refresh != "" {
		o.Refresh = reply.Refresh
	}
	c.Expires = time.Time{}
	if reply.Expires != 0 {
		c.Expires = time.Now().Add(time.Duration(reply.Expires) * time.Second)
	}
	if c.Preset == "livepage" {
		var me struct {
			User      struct{ ID, Nickname string }
			Workspace struct{ ID, Name string }
		}
		const urlMe = "https://getlivepage.com/api/me"
		if runtimeJSON(ctx, s.remoteHTTP(urlMe, "oauth", c.Secret), "GET", urlMe, "", nil, nil, &me) != nil || me.User.ID == "" || me.Workspace.ID == "" ||
			(c.User != "" && (c.User != me.User.ID || c.Workspace != me.Workspace.ID)) {
			return errors.New("LivePage workspace could not be confirmed")
		}
		c.User, c.Workspace, c.SpaceName, c.AccountName = me.User.ID, me.Workspace.ID, me.Workspace.Name, me.User.Nickname
	}
	return nil
}

func (s *Server) runtimeFinishOAuth(ctx context.Context, pid, origin string, q url.Values) (string, error) {
	d, e := s.runtimeLoad(pid)
	if e != nil {
		return "", e
	}
	for id, p := range d.Pending {
		if p.State == "" || q.Get("state") != p.State || p.Redirect != origin+runtimeCallback || p.Connection.OAuth == nil {
			continue
		}
		if !s.runtimeRemoteOK(p.Connection) {
			return "", errors.New("remote MCP is paused")
		}
		delete(d.Pending, id)
		if e = s.runtimeSave(pid, d); e != nil {
			return "", e
		}
		if q.Get("error") != "" || q.Get("code") == "" || len(q.Get("code")) > 4096 || (q.Get("iss") != "" && q.Get("iss") != p.Connection.OAuth.Issuer) {
			return "", errors.New("authorization was not completed")
		}
		if e = s.runtimeExchange(ctx, &p.Connection, url.Values{"grant_type": {"authorization_code"}, "redirect_uri": {p.Redirect}, "code": {q.Get("code")}, "code_verifier": {p.Verifier}}); e != nil {
			return "", e
		}
		p.Verifier, p.State, p.Redirect = "", "", ""
		d.Pending[id] = p
		if e = s.runtimeSave(pid, d); e != nil {
			return "", e
		}
		return id, nil
	}
	return "", errors.New("authorization expired or belongs to a different user")
}

// A provider can rotate its refresh token on use. Serialize exchanges on
// one hub and re-read the sealed grant after waiting. CAS still fences
// other processes, concurrent edits, rebinds and revocation.
var runtimeRefreshLocks [256]sync.Mutex

func (s *Server) runtimeRefresh(ctx context.Context, pid string, c runtimeConnection) (runtimeConnection, error) {
	if !s.runtimeRemoteOK(c) {
		return c, errors.New("remote MCP is paused")
	}
	if c.Expires.IsZero() || time.Now().Add(45*time.Second).Before(c.Expires) {
		return c, nil
	}
	if c.OAuth == nil || c.OAuth.Refresh == "" {
		return c, errors.New("connection expired. Reconnect in the console")
	}
	hash := sha256.Sum256([]byte(pid + "/" + c.ID))
	lock := &runtimeRefreshLocks[hash[0]]
	lock.Lock()
	defer lock.Unlock()
	var renewed runtimeConnection
	for i := 0; i < 3; i++ {
		if ctx.Err() != nil || !s.runtimeRemoteOK(c) {
			return c, errors.New("connection unavailable")
		}
		d, err := s.runtimeLoad(pid)
		if err != nil {
			return c, err
		}
		current, ok := d.Connections[c.ID]
		if !ok || current.Generation != c.Generation || current.OAuth == nil {
			return c, errors.New("connection changed")
		}
		if current.Secret != c.Secret || current.OAuth.Refresh != c.OAuth.Refresh || current.Expires.IsZero() || time.Now().Add(45*time.Second).Before(current.Expires) {
			if !current.Expires.IsZero() && !time.Now().Before(current.Expires) {
				return c, runtimeConflict
			}
			return current, nil
		}
		if i == 0 {
			renewed = current
			if e := s.runtimeExchange(ctx, &renewed, url.Values{"grant_type": {"refresh_token"}, "refresh_token": {current.OAuth.Refresh}}); e != nil {
				return c, e
			}
		}
		d.Connections[c.ID] = renewed
		if err = s.runtimeSave(pid, d); err != runtimeConflict {
			return renewed, err
		}
	}
	return c, runtimeConflict
}
