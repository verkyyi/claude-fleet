package api

import (
	"context"
	"crypto/subtle"
	"errors"
	"log"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"slices"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
)

// One hub, two audiences (task PNWW). The hub answers on its own hosts
// (tokenman.io · www · core) and, through a trusted edge — the Shenzhen
// ingress that proxies hub.example.com, ccquota.example.com and
// *.preview.example.net to it with Host core.tokenman.io — on the hosts
// mainland users have always used. Three settings, each off when unset (byte
// for byte as before):
//
//	CCQUOTA_FORWARDED_HOSTS  the hosts the edge forwards (a "*.<suffix>" entry
//	                         is any name under it). A request whose
//	                         X-Forwarded-Host is one of them is taken at that
//	                         host, over https, from the LEFTMOST
//	                         X-Forwarded-For entry (the client the edge saw).
//	                         The front proxy (traefik's forwardedHeaders
//	                         .trustedIPs) is what keeps a stranger from
//	                         sending these: it passes X-Forwarded-* on only
//	                         from the edge and overwrites them for anyone else.
//	CCQUOTA_PUBLIC_HOSTS     host=origin pairs: the browser-facing address
//	                         (hubURL) of a request to that host; any other host
//	                         keeps CCQUOTA_FLEET_PUBLIC_URL.
//	CCQUOTA_SITE_HOSTS       host=edition pairs (on | sandbox): the site's
//	                         edition for that host; any other host keeps
//	                         CCQUOTA_SITE's.
//
// Who may send X-Forwarded-* at all (task MPCX) is a fourth setting, off when
// unset (every peer, as before):
//
//	CCQUOTA_TRUSTED_PROXIES       the addresses (CIDRs or single addresses) of
//	                              the proxies right in front of the hub — the
//	                              socket peer a proxied request arrives from,
//	                              not the client or an edge further out. A
//	                              request from any other peer has its
//	                              X-Forwarded-For / -Host / -Proto removed
//	                              before anything reads them; a request another
//	                              replica handed over (its replica token) is
//	                              taken as that replica took it.
//	CCQUOTA_TRUSTED_PROXIES_MODE  enforce (the default once a list is set) or
//	                              log: every peer's headers are honoured as
//	                              before, and a line a minute counts the
//	                              requests that carried them from peers outside
//	                              the list, by peer — to learn the list before
//	                              enforcing it.
//
// A CDN in front (deploy/aws/cloudfront) is a fifth, off when unset:
//
//	CCQUOTA_CDN_EDGE_SECRET  the value CloudFront adds as X-Tokenman-Edge on
//	                         every origin request. A request carrying it is
//	                         taken from CloudFront-Viewer-Address (the viewer
//	                         CloudFront saw); traefik's own X-Forwarded-For
//	                         would name CloudFront's edge, and every client of
//	                         an edge would share one rate-limit bucket. Without
//	                         the secret, a CloudFront-Viewer-Address header is
//	                         dropped unread — anyone can send one straight to
//	                         the origin.
//
// The mainland L7 accelerator is a sixth, off when unset:
//
//	CCQUOTA_GA_EDGE_IDS      the Aliyun GA instances (ga-…) that terminate TLS in
//	                         front of the hub for mainland viewers
//	                         (deploy/aws/cloudfront/README.md «Mainland TLS»). GA
//	                         cannot add a secret header there, but it OVERWRITES
//	                         GA-ID with its own id and X-Real-IP with the viewer it
//	                         saw (both checked 2026-12-03), and traefik keeps them
//	                         only from the GA's own egress (EDGE_TRUSTED_IPS). A
//	                         request whose GA-ID is listed — and that the CDN did not
//	                         claim — is taken from X-Real-IP, over https, and loses
//	                         its X-Forwarded-Host: GA passes a viewer's own straight
//	                         through, and no mainland edge host (CCQUOTA_FORWARDED_
//	                         HOSTS) is ever reached this way. A GA-ID sent another
//	                         way at worst names the sender's own socket address
//	                         (traefik's X-Real-IP for an untrusted peer).
//
// The edge is taken once, at the top of the chain (forwardedTrust): it
// rewrites r.Host, X-Forwarded-For / RemoteAddr and X-Forwarded-Proto, so every
// reader below — the preview host match, the client IP (chatClientIP,
// entryReportSource), isHTTPS, sameOrigin, the terminal's Origin check,
// hubURL — needs no change and a WebSocket upgrade passes as any request.

// forwardedTrust is the outermost handler: off (no CCQUOTA_FORWARDED_HOSTS and
// no CCQUOTA_TRUSTED_PROXIES) it is not in the chain at all. On, a request
// from a peer CCQUOTA_TRUSTED_PROXIES does not list loses its X-Forwarded-*
// (log mode: keeps them, counted); then a request whose X-Forwarded-Host is a
// listed host is rewritten to it, any other passes untouched.
func (s *Server) forwardedTrust(next http.Handler) http.Handler {
	if len(s.ForwardedHosts) == 0 && len(s.TrustedProxies) == 0 && s.CDNEdgeSecret == "" && len(s.GAEdgeIDs) == 0 {
		return next
	}
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if len(s.TrustedProxies) > 0 && hasForwarded(r) && !s.proxyPeer(r) {
			s.untrusted.note(r.RemoteAddr, s.TrustedProxiesLogOnly, time.Now())
			if !s.TrustedProxiesLogOnly {
				for _, k := range forwardedHeaders {
					r.Header.Del(k)
				}
			}
		}
		// the mainland L7 accelerator keeps entry "direct": in mainland DNS the
		// direct road IS the accelerator (the TCP one before it, this one now)
		entry := entryDirect
		if s.cdnViewer(r) {
			entry = entryCDN
		} else {
			s.gaViewer(r)
		}
		if len(s.ForwardedHosts) == 0 {
			next.ServeHTTP(w, withEntry(r, entry))
			return
		}
		fh := r.Header.Get("X-Forwarded-Host")
		if i := strings.IndexByte(fh, ','); i >= 0 {
			fh = fh[:i]
		}
		if h, ok := edgeHost(fh); ok && s.forwardedHost(h) {
			r.Host = h
			r.Header.Set("X-Forwarded-Host", h)
			r.Header.Set("X-Forwarded-Proto", "https")
			xff := r.Header.Get("X-Forwarded-For")
			if i := strings.IndexByte(xff, ','); i >= 0 {
				xff = xff[:i]
			}
			if a, err := netip.ParseAddr(strings.TrimSpace(xff)); err == nil {
				a = a.Unmap()
				r.Header.Set("X-Forwarded-For", a.String())
				r.RemoteAddr = net.JoinHostPort(a.String(), "0")
			}
			entry = entryEdge
		}
		next.ServeHTTP(w, withEntry(r, entry))
	})
}

// The entry a request came through, as forwardedTrust took it: the CDN (its
// secret), the Shenzhen edge (a forwarded host), else straight to the cluster's
// front proxy — on tokenman.io in mainland DNS that is the accelerator.
const (
	entryDirect = "direct"
	entryCDN    = "cdn"
	entryEdge   = "edge"
)

type entryKey struct{}

func withEntry(r *http.Request, entry string) *http.Request {
	return r.WithContext(context.WithValue(r.Context(), entryKey{}, entry))
}

// entryOf is the entry forwardedTrust named; direct when it is not in the chain.
func entryOf(r *http.Request) string {
	if v, ok := r.Context().Value(entryKey{}).(string); ok && v != "" {
		return v
	}
	return entryDirect
}

// CDNEdgeHeader carries CCQUOTA_CDN_EDGE_SECRET on a request CloudFront
// forwarded (the distribution's origin custom header, deploy/aws/cloudfront).
const CDNEdgeHeader = "X-Tokenman-Edge"

// cdnViewerHeader is where CloudFront puts the viewer's address and port
// ("198.51.100.1:443", "2001:db8::1:443" — an IPv6 address unbracketed).
const cdnViewerHeader = "CloudFront-Viewer-Address"

// cdnViewer: a request with the CDN's secret is the viewer's — its address
// becomes X-Forwarded-For and RemoteAddr, as forwardedTrust does for the
// Shenzhen edge, so every reader below (chatClientIP, the client budgets, the
// entry report) needs no change. Both headers are removed either way: the
// secret goes no further than here, and a viewer address without it is a
// stranger's claim.
func (s *Server) cdnViewer(r *http.Request) bool {
	got := r.Header.Get(CDNEdgeHeader)
	va := r.Header.Get(cdnViewerHeader)
	r.Header.Del(CDNEdgeHeader)
	r.Header.Del(cdnViewerHeader)
	if s.CDNEdgeSecret == "" || got == "" ||
		subtle.ConstantTimeCompare([]byte(got), []byte(s.CDNEdgeSecret)) != 1 {
		return false
	}
	a, ok := cdnViewerAddr(va)
	if !ok {
		return true
	}
	r.Header.Set("X-Forwarded-For", a.String())
	r.RemoteAddr = net.JoinHostPort(a.String(), "0")
	return true
}

// gaIDHeader / gaRealIPHeader: what the mainland L7 accelerator writes over
// whatever the viewer sent (CCQUOTA_GA_EDGE_IDS above).
const (
	gaIDHeader     = "GA-ID"
	gaRealIPHeader = "X-Real-IP"
)

// gaViewer: a request a listed GA forwarded is the viewer's — X-Real-IP
// becomes X-Forwarded-For and RemoteAddr, the scheme is https, and the
// viewer's own X-Forwarded-Host goes.
func (s *Server) gaViewer(r *http.Request) {
	if len(s.GAEdgeIDs) == 0 {
		return
	}
	id := strings.TrimSpace(r.Header.Get(gaIDHeader))
	if id == "" || !slices.Contains(s.GAEdgeIDs, id) {
		return
	}
	a, err := netip.ParseAddr(strings.TrimSpace(r.Header.Get(gaRealIPHeader)))
	if err != nil {
		return
	}
	a = a.Unmap()
	r.Header.Del("X-Forwarded-Host")
	r.Header.Set("X-Forwarded-Proto", "https")
	r.Header.Set("X-Forwarded-For", a.String())
	r.RemoteAddr = net.JoinHostPort(a.String(), "0")
}

// cdnViewerAddr reads CloudFront-Viewer-Address: the address before the last
// colon (the port after it).
func cdnViewerAddr(v string) (netip.Addr, bool) {
	v = strings.TrimSpace(v)
	i := strings.LastIndexByte(v, ':')
	if i <= 0 {
		return netip.Addr{}, false
	}
	if _, err := strconv.Atoi(v[i+1:]); err != nil {
		return netip.Addr{}, false
	}
	a, err := netip.ParseAddr(strings.Trim(v[:i], "[]"))
	if err != nil {
		return netip.Addr{}, false
	}
	return a.Unmap(), true
}

// forwardedHeaders are the headers a proxy in front speaks in: the client's
// address, the host and the scheme it asked for.
var forwardedHeaders = []string{"X-Forwarded-For", "X-Forwarded-Host", "X-Forwarded-Proto"}

func hasForwarded(r *http.Request) bool {
	for _, k := range forwardedHeaders {
		if len(r.Header.Values(k)) > 0 {
			return true
		}
	}
	return false
}

// proxyPeer: r's socket peer is one CCQUOTA_TRUSTED_PROXIES lists, or r was
// handed over by another replica of this hub (which applied the same rule).
func (s *Server) proxyPeer(r *http.Request) bool {
	if s.Replica != nil && s.relayHopped(r) {
		return true
	}
	ap, err := netip.ParseAddrPort(r.RemoteAddr)
	if err != nil {
		return false
	}
	a := ap.Addr().Unmap()
	for _, p := range s.TrustedProxies {
		if p.Contains(a) {
			return true
		}
	}
	return false
}

// ParseTrustedProxies reads CCQUOTA_TRUSTED_PROXIES: space- (or comma-)
// separated CIDRs or single addresses.
func ParseTrustedProxies(v string) ([]netip.Prefix, error) {
	var out []netip.Prefix
	for _, f := range strings.FieldsFunc(v, func(r rune) bool { return r == ' ' || r == ',' || r == '\t' || r == '\n' }) {
		if p, err := netip.ParsePrefix(f); err == nil {
			out = append(out, p.Masked())
			continue
		}
		a, err := netip.ParseAddr(f)
		if err != nil {
			return nil, errors.New("want a CIDR or an address, got " + f)
		}
		a = a.Unmap()
		out = append(out, netip.PrefixFrom(a, a.BitLen()))
	}
	return out, nil
}

// ParseTrustedProxiesMode reads CCQUOTA_TRUSTED_PROXIES_MODE: log is true for
// "log", false for "" or "enforce".
func ParseTrustedProxiesMode(v string) (logOnly bool, err error) {
	switch strings.ToLower(strings.TrimSpace(v)) {
	case "", "enforce":
		return false, nil
	case "log":
		return true, nil
	}
	return false, errors.New("want enforce or log, got " + v)
}

// untrustedForwarded counts the requests that carried X-Forwarded-* from a
// peer outside CCQUOTA_TRUSTED_PROXIES, and says so in one line a minute.
type untrustedForwarded struct {
	mu    sync.Mutex
	total int64
	since time.Time
	peers map[string]int
}

const untrustedForwardedEvery = time.Minute

func (u *untrustedForwarded) note(remote string, logOnly bool, now time.Time) {
	peer := remote
	if h, _, err := net.SplitHostPort(remote); err == nil {
		peer = h
	}
	u.mu.Lock()
	defer u.mu.Unlock()
	u.total++
	if u.peers == nil {
		u.peers = map[string]int{}
		u.since = now
	}
	if len(u.peers) < 64 {
		u.peers[peer]++
	} else {
		u.peers["other"]++
	}
	if now.Sub(u.since) < untrustedForwardedEvery && u.total > 1 {
		return
	}
	keys := make([]string, 0, len(u.peers))
	n := 0
	for k, c := range u.peers {
		keys = append(keys, k+"×"+strconv.Itoa(c))
		n += c
	}
	sort.Strings(keys)
	what := "removed"
	if logOnly {
		what = "honoured (CCQUOTA_TRUSTED_PROXIES_MODE=log)"
	}
	log.Printf("edge: %d request(s) carried X-Forwarded-* from peers outside CCQUOTA_TRUSTED_PROXIES since %s (%d in all), %s: %s",
		n, u.since.UTC().Format(time.RFC3339), u.total, what, strings.Join(keys, " "))
	u.peers, u.since = map[string]int{}, now
}

// UntrustedForwardedCount is how many requests carried X-Forwarded-* from a
// peer outside CCQUOTA_TRUSTED_PROXIES since the hub started.
func (s *Server) UntrustedForwardedCount() int64 {
	s.untrusted.mu.Lock()
	defer s.untrusted.mu.Unlock()
	return s.untrusted.total
}

// forwardedHost: h (a host, maybe with a port) is one CCQUOTA_FORWARDED_HOSTS
// names — exactly, or under a "*.<suffix>" entry.
func (s *Server) forwardedHost(h string) bool {
	if hh, _, err := net.SplitHostPort(h); err == nil {
		h = hh
	}
	for _, f := range s.ForwardedHosts {
		if suf, ok := strings.CutPrefix(f, "*."); ok {
			if strings.HasSuffix(h, "."+suf) && len(h) > len(suf)+1 {
				return true
			}
		} else if h == f {
			return true
		}
	}
	return false
}

// ParseForwardedHosts reads CCQUOTA_FORWARDED_HOSTS: space- (or comma-)
// separated DNS hosts, each optionally "*.<suffix>".
func ParseForwardedHosts(v string) ([]string, error) {
	var out []string
	for _, f := range strings.FieldsFunc(v, func(r rune) bool { return r == ' ' || r == ',' || r == '\t' || r == '\n' }) {
		f = strings.ToLower(f)
		if !previewDomainRE.MatchString(strings.TrimPrefix(f, "*.")) {
			return nil, errors.New("bad host " + f)
		}
		out = append(out, f)
	}
	return out, nil
}

// edgeHost is a forwarded host header, lower-cased, if it is a plain DNS host
// (an optional :port allowed) — never a path, a user or a space.
func edgeHost(v string) (string, bool) {
	v = strings.ToLower(strings.TrimSpace(v))
	if v == "" || len(v) > 260 {
		return "", false
	}
	for _, c := range v {
		if !(c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || c == '.' || c == '-' || c == ':') {
			return "", false
		}
	}
	return v, true
}

// reqHostname is r's host without its port, lower-cased: the key both host
// maps are read by.
func reqHostname(r *http.Request) string {
	h := r.Host
	if hh, _, err := net.SplitHostPort(h); err == nil {
		h = hh
	}
	return strings.ToLower(h)
}

// ParseHostMap reads a space- (or comma-) separated list of host=value pairs.
// Each host is a lower-cased DNS name; check vets (and may rewrite) the value.
func ParseHostMap(v string, check func(string) (string, error)) (map[string]string, error) {
	fields := strings.FieldsFunc(v, func(r rune) bool { return r == ' ' || r == ',' || r == '\t' || r == '\n' })
	if len(fields) == 0 {
		return nil, nil
	}
	out := make(map[string]string, len(fields))
	for _, f := range fields {
		h, val, ok := strings.Cut(f, "=")
		h = strings.ToLower(h)
		if !ok || !previewDomainRE.MatchString(h) {
			return nil, errors.New("bad host=value pair " + f)
		}
		got, err := check(val)
		if err != nil {
			return nil, errors.New(h + ": " + err.Error())
		}
		out[h] = got
	}
	return out, nil
}

// PublicHostOrigin vets a CCQUOTA_PUBLIC_HOSTS value: an http(s) origin, no
// path, query or user.
func PublicHostOrigin(v string) (string, error) {
	u, err := url.Parse(v)
	if err != nil || (u.Scheme != "https" && u.Scheme != "http") || u.Host == "" || u.User != nil ||
		(u.Path != "" && u.Path != "/") || u.RawQuery != "" || u.Fragment != "" {
		return "", errors.New("want an origin like https://example.com, got " + v)
	}
	return u.Scheme + "://" + u.Host, nil
}

// SiteHostEdition vets a CCQUOTA_SITE_HOSTS value: on (the default edition,
// "") or sandbox.
func SiteHostEdition(v string) (string, error) {
	switch strings.ToLower(v) {
	case "on":
		return "", nil
	case SiteEditionSandbox:
		return SiteEditionSandbox, nil
	}
	return "", errors.New("edition is on or sandbox, got " + v)
}

// publicHostURL is the origin CCQUOTA_PUBLIC_HOSTS names for r's host, or "".
func (s *Server) publicHostURL(r *http.Request) string {
	if len(s.PublicHosts) == 0 {
		return ""
	}
	return s.PublicHosts[reqHostname(r)]
}

// siteEditionFor is r's site edition: CCQUOTA_SITE_HOSTS's for its host, else
// CCQUOTA_SITE's.
func (s *Server) siteEditionFor(r *http.Request) string {
	if s.portalHost(r) {
		return SiteEditionSandbox
	}
	if r != nil && len(s.SiteHosts) > 0 {
		if e, ok := s.SiteHosts[reqHostname(r)]; ok {
			return e
		}
	}
	return s.SiteEdition
}
