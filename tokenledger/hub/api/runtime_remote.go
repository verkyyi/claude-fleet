package api

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"regexp"
	"slices"
	"strings"
	"time"

	sdk "github.com/modelcontextprotocol/go-sdk/mcp"
)

// All user-selected HTTP destinations (including OAuth metadata and token
// endpoints) use the same non-proxy transport. Resolve at dial time and dial
// the verified address, retaining the hostname for TLS verification.
var runtimeReserved = func() []netip.Prefix {
	var out []netip.Prefix
	for _, s := range []string{"0.0.0.0/8", "100.64.0.0/10", "169.254.0.0/16", "192.0.0.0/24", "192.0.2.0/24", "192.88.99.0/24", "198.18.0.0/15", "198.51.100.0/24", "203.0.113.0/24", "240.0.0.0/4", "2001::/23", "2001:db8::/32", "2002::/16", "3fff::/20"} {
		out = append(out, netip.MustParsePrefix(s))
	}
	return out
}()

func runtimePublic(ip netip.Addr) bool {
	ip = ip.Unmap()
	if !ip.IsGlobalUnicast() || ip.IsPrivate() || ip.Zone() != "" || (ip.Is6() && !netip.MustParsePrefix("2000::/3").Contains(ip)) {
		return false
	}
	for _, p := range runtimeReserved {
		if p.Contains(ip) {
			return false
		}
	}
	return true
}

var runtimeHostRE = regexp.MustCompile(`^[a-zA-Z0-9.-]+$`)

func runtimeURL(raw string) (*url.URL, error) {
	u, e := url.Parse(raw)
	if e != nil || len(raw) > 1024 || u.Scheme != "https" || u.User != nil || u.Fragment != "" || u.Opaque != "" || (u.Port() != "" && u.Port() != "443") {
		return nil, errors.New("use a public HTTPS URL without a password or fragment")
	}
	host := strings.TrimSuffix(strings.ToLower(u.Hostname()), ".")
	if ip, e := netip.ParseAddr(host); e == nil {
		if !runtimePublic(ip) {
			return nil, errors.New("private address")
		}
	} else if !strings.Contains(host, ".") || !runtimeHostRE.MatchString(host) || strings.HasSuffix(host, ".local") || strings.HasSuffix(host, ".internal") || strings.HasSuffix(host, ".localhost") || strings.HasSuffix(host, ".svc") {
		return nil, errors.New("use a public hostname")
	}
	return u, nil
}

func runtimeDial(ctx context.Context, network, addr string) (net.Conn, error) {
	host, port, e := net.SplitHostPort(addr)
	if e != nil || port != "443" {
		return nil, errors.New("invalid remote address")
	}
	ips, e := net.DefaultResolver.LookupNetIP(ctx, "ip", host)
	if e != nil || len(ips) == 0 {
		return nil, errors.New("remote address unavailable")
	}
	for _, ip := range ips {
		if !runtimePublic(ip) {
			return nil, errors.New("private address refused")
		}
	}
	d := net.Dialer{Timeout: 5 * time.Second}
	for _, ip := range ips {
		if c, e := d.DialContext(ctx, network, net.JoinHostPort(ip.String(), port)); e == nil {
			return c, nil
		}
	}
	return nil, errors.New("remote connection failed")
}

type runtimeTransport struct {
	base                   http.RoundTripper
	endpoint, auth, secret string
}
type runtimeBody struct {
	io.Reader
	io.Closer
}

func (t runtimeTransport) RoundTrip(r *http.Request) (*http.Response, error) {
	if _, err := runtimeURL(r.URL.String()); err != nil {
		return nil, err
	}
	if t.endpoint != "" && r.URL.String() != t.endpoint {
		return nil, errors.New("changed MCP address")
	}
	r = r.Clone(r.Context())
	if t.secret != "" {
		switch t.auth {
		case "bearer", "oauth":
			r.Header.Set("Authorization", "Bearer "+t.secret)
		case "x-api-key":
			r.Header.Set("X-Api-Key", t.secret)
		default:
			return nil, errors.New("unknown authentication")
		}
	}
	resp, e := t.base.RoundTrip(r)
	if e != nil {
		return nil, e
	}
	resp.Body = runtimeBody{io.LimitReader(resp.Body, 2<<20), resp.Body}
	return resp, nil
}

var publicMCPTransport = http.Transport{
	DialContext: runtimeDial, TLSHandshakeTimeout: 7 * time.Second, ResponseHeaderTimeout: 20 * time.Second,
	MaxResponseHeaderBytes: 64 << 10, MaxConnsPerHost: 12, MaxIdleConns: 32, IdleConnTimeout: 30 * time.Second,
}

func noRuntimeRedirect(_ *http.Request, _ []*http.Request) error { return http.ErrUseLastResponse }

func (s *Server) remoteHTTP(endpoint, auth, secret string) *http.Client {
	var base http.RoundTripper = &publicMCPTransport
	if s.runtimeTransport != nil {
		base = s.runtimeTransport
	}
	return &http.Client{Transport: runtimeTransport{base, endpoint, auth, secret}, CheckRedirect: noRuntimeRedirect, Timeout: 28 * time.Second}
}

var runtimeToolName = regexp.MustCompile(`^[a-zA-Z0-9_.-]{1,96}$`)

type runtimeTool struct {
	Name        string `json:"name"`
	Description string `json:"description"`
	Schema      any    `json:"inputSchema"`
	Digest      string `json:"digest"`
	ReadOnly    bool   `json:"read_only"`
}

func (s *Server) remoteSession(ctx context.Context, c runtimeConnection) (*sdk.ClientSession, error) {
	client := sdk.NewClient(&sdk.Implementation{Name: "tokenman", Version: "1"}, &sdk.ClientOptions{Logger: slog.New(slog.NewTextHandler(io.Discard, nil))})
	cs, e := client.Connect(ctx, &sdk.StreamableClientTransport{Endpoint: c.URL, HTTPClient: s.remoteHTTP(c.URL, c.Auth, c.Secret), MaxRetries: -1, DisableStandaloneSSE: true, MaxEventSize: 2 << 20}, nil)
	if e != nil {
		return nil, errors.New("MCP initialization failed. Check the endpoint and authorization")
	}
	return cs, nil
}

// json.Marshal HTML-escapes characters such as '&'. Match the serialized
// form too, including credentials echoed inside a nested schema or result.
func runtimeEcho(raw []byte, secret string) bool {
	if secret == "" {
		return false
	}
	quoted, _ := json.Marshal(secret)
	return bytes.Contains(raw, []byte(secret)) || bytes.Contains(raw, quoted[1:len(quoted)-1])
}

func listRuntimeTools(ctx context.Context, cs *sdk.ClientSession, secret string) ([]runtimeTool, error) {
	var out []runtimeTool
	seen := map[string]bool{}
	cursor := ""
	size := 0
	for page := 0; page < 10; page++ {
		result, err := cs.ListTools(ctx, &sdk.ListToolsParams{Cursor: cursor})
		if err != nil {
			return nil, errors.New("tools/list failed")
		}
		for _, v := range result.Tools {
			if v == nil || !runtimeToolName.MatchString(v.Name) || v.InputSchema == nil {
				continue
			}
			if seen[v.Name] {
				return nil, errors.New("duplicate tool name")
			}
			seen[v.Name] = true
			t := runtimeTool{Name: v.Name, Description: v.Description, Schema: v.InputSchema, ReadOnly: v.Annotations != nil && v.Annotations.ReadOnlyHint}
			raw, e := json.Marshal(t)
			if e != nil || len(raw) > 64<<10 || len(v.Description) > 12000 || runtimeEcho(raw, secret) {
				return nil, errors.New("invalid or oversized tool description")
			}
			size += len(raw)
			if size > 2<<20 || len(out) >= 512 {
				return nil, errors.New("tool catalog too large")
			}
			d := sha256.Sum256(raw)
			t.Digest = hex.EncodeToString(d[:])
			out = append(out, t)
		}
		if result.NextCursor == "" {
			if len(out) == 0 {
				return nil, errors.New("no usable tools")
			}
			return out, nil
		}
		cursor = result.NextCursor
	}
	return nil, errors.New("too many tool pages")
}

func (s *Server) runtimeDiscover(ctx context.Context, c runtimeConnection) ([]runtimeTool, error) {
	ctx, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()
	if c.ID == "livepage" {
		return livePageRuntimeTools(), nil
	}
	cs, e := s.remoteSession(ctx, c)
	if e != nil {
		return nil, e
	}
	defer cs.Close()
	return listRuntimeTools(ctx, cs, c.Secret)
}

func approvedRuntimeTools(c runtimeConnection, all []runtimeTool, names []string) ([]runtimeTool, error) {
	var chosen []runtimeTool
	for _, name := range names {
		if c.Tools[name] == "" {
			return nil, errors.New("tool not enabled")
		}
		i := slices.IndexFunc(all, func(t runtimeTool) bool { return t.Name == name && t.Digest == c.Tools[name] })
		if i < 0 {
			return nil, errors.New("tool changed or missing. Review and reconnect")
		}
		chosen = append(chosen, all[i])
	}
	return chosen, nil
}

func (s *Server) callRuntimeRemote(ctx context.Context, c runtimeConnection, name string, args map[string]any, stillAllowed func() bool) (any, error) {
	cs, e := s.remoteSession(ctx, c)
	if e != nil {
		return nil, e
	}
	defer cs.Close()
	all, e := listRuntimeTools(ctx, cs, c.Secret)
	if e != nil {
		return nil, e
	}
	if _, e = approvedRuntimeTools(c, all, []string{name}); e != nil {
		return nil, e
	}
	if !stillAllowed() {
		return nil, errors.New("task or permission expired")
	}
	r, e := cs.CallTool(ctx, &sdk.CallToolParams{Name: name, Arguments: args})
	if e != nil || r == nil || r.IsError {
		return nil, errors.New("MCP tool failed or response unconfirmed. Check before retrying")
	}
	var value any = r.StructuredContent
	if value == nil {
		var parts []string
		for _, v := range r.Content {
			if t, ok := v.(*sdk.TextContent); ok {
				parts = append(parts, t.Text)
			}
		}
		value = strings.Join(parts, "\n")
	}
	b, e := json.Marshal(value)
	if e != nil || len(b) > 256<<10 || runtimeEcho(b, c.Secret) {
		return nil, errors.New("tool response withheld")
	}
	return value, nil
}
