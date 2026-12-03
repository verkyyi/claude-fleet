package api

import (
	"log"
	"net/http"
	"net/netip"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// Who calls the agent door, by kind of network (admin health «调用方网络»).
//
// An agent product reaches /mcp from wherever IT runs — WorkBuddy from its own
// cloud, Claude from Anthropic's, a person's CLI from their desk — and how fast
// the door feels depends on that road, not on ours alone. So each request to
// /mcp and the OAuth endpoints is classed by its caller's network (Tencent
// Cloud, Alibaba Cloud, AWS, another cloud, a mainland ISP, abroad) off the
// offline ip2region database the chat entry already loads
// (CCQUOTA_FLEET_CHAT_GEO_DB), then the address is dropped. What is kept, per
// hour × route × entry × class × region: counts, failures (5xx), new MCP
// sessions (a POST with no Mcp-Session-Id — an initialize) and the hub's own
// handling time in buckets. No address, no person, no session id.
//
// The caller is the right-most public X-Forwarded-For entry that is not a
// front door's own address (CCQUOTA_FRONT_DOOR_IPS: an accelerator that ends
// TLS and forwards over HTTP appends itself), else the socket's peer — the
// same address chatClientIP reads once forwardedTrust has taken the edge or
// the CDN.

// Caller routes counted. mcp_stream is the SSE GET (its time is how long the
// stream stayed open, not a reply), so it carries counts only.
const (
	callerMCP       = "mcp"
	callerMCPStream = "mcp_stream"
	callerToken     = "oauth_token"
	callerAuthorize = "oauth_authorize"
	callerRegister  = "oauth_register"
)

func callerRoute(r *http.Request) string {
	switch r.URL.Path {
	case "/mcp":
		switch r.Method {
		case http.MethodPost:
			return callerMCP
		case http.MethodGet:
			return callerMCPStream
		}
	case OAuthTokenPath:
		if r.Method == http.MethodPost {
			return callerToken
		}
	case OAuthAuthorizePath:
		return callerAuthorize
	case OAuthRegisterPath:
		if r.Method == http.MethodPost {
			return callerRegister
		}
	}
	return ""
}

// Network classes.
const (
	netTencent        = "tencent_cloud"
	netAlibaba        = "alibaba_cloud"
	netAWS            = "aws"
	netCloud          = "other_cloud"
	netISP            = "isp"
	netUnknown        = "unknown"
	callerRegionCN    = "cn"   // mainland China
	callerRegionIntl  = "intl" // anywhere else, Hong Kong · Macau · Taiwan included
	callerRegionUnset = "unknown"
)

// callerCloudISP: an ip2region ISP field → a cloud. Checked in order, first
// match wins; matched case-insensitively as a substring (the database writes
// 腾讯 for mainland Tencent ranges, "Tencent Building, Kejizhongyi Avenue" for
// its overseas ones, 阿里 / "Alibaba (US) Technology Co., Ltd.", Amazon /
// "Amazon.com, Inc.").
var callerCloudISP = []struct{ match, class string }{
	{"腾讯", netTencent}, {"tencent", netTencent},
	{"阿里", netAlibaba}, {"alibaba", netAlibaba}, {"aliyun", netAlibaba},
	{"amazon", netAWS}, {"aws", netAWS},
	{"华为", netCloud}, {"huawei", netCloud}, {"百度", netCloud}, {"baidu", netCloud},
	{"金山", netCloud}, {"kingsoft", netCloud}, {"ucloud", netCloud}, {"京东", netCloud},
	{"字节", netCloud}, {"bytedance", netCloud}, {"火山", netCloud}, {"google", netCloud},
	{"microsoft", netCloud}, {"oracle", netCloud}, {"digitalocean", netCloud},
	{"linode", netCloud}, {"akamai", netCloud}, {"cloudflare", netCloud}, {"vultr", netCloud},
	{"hetzner", netCloud}, {"ovh", netCloud}, {"choopa", netCloud},
}

// classifyCaller → (class, region) for an address; unknown when the database
// is missing or has nothing for it.
func classifyCaller(g *geoDB, ip netip.Addr) (string, string) {
	if g == nil || !ip.IsValid() {
		return netUnknown, callerRegionUnset
	}
	country, province, isp := g.fields(ip)
	if country == "" {
		return netUnknown, callerRegionUnset
	}
	region := callerRegionIntl
	if country == "中国" && !strings.Contains(province, "香港") && !strings.Contains(province, "澳门") && !strings.Contains(province, "台湾") {
		region = callerRegionCN
	}
	low := strings.ToLower(isp)
	for _, c := range callerCloudISP {
		if strings.Contains(low, c.match) {
			return c.class, region
		}
	}
	if isp == "" {
		return netUnknown, region
	}
	return netISP, region
}

// callerIP: the right-most public X-Forwarded-For entry that is not a front
// door's, else the socket's peer.
func (s *Server) callerIP(r *http.Request) netip.Addr {
	front := func(a netip.Addr) bool {
		for _, p := range s.FrontDoorIPs {
			if p.Contains(a) {
				return true
			}
		}
		return false
	}
	if xff := r.Header.Get("X-Forwarded-For"); xff != "" {
		parts := strings.Split(xff, ",")
		for i := len(parts) - 1; i >= 0; i-- {
			a, err := netip.ParseAddr(strings.TrimSpace(parts[i]))
			if err != nil {
				continue
			}
			a = a.Unmap()
			if a.IsPrivate() || a.IsLoopback() || a.IsLinkLocalUnicast() || front(a) {
				continue
			}
			return a
		}
	}
	ap, err := netip.ParseAddrPort(r.RemoteAddr)
	if err != nil {
		return netip.Addr{}
	}
	a := ap.Addr().Unmap()
	if front(a) {
		return netip.Addr{}
	}
	return a
}

type callerKey struct{ route, entry, class, region string }

type callerCounts struct {
	n, fails, sessions, sum, max int64
	b                            [5]int64
}

// callerNetCounts: this replica's counts since the last flush, by hour.
type callerNetCounts struct {
	mu    sync.Mutex
	hours map[int64]map[callerKey]*callerCounts
	once  sync.Once
}

// noteCaller counts one finished request (logRequests calls it).
func (s *Server) noteCaller(r *http.Request, status int, took time.Duration, now time.Time) {
	route := callerRoute(r)
	if route == "" {
		return
	}
	class, region := classifyCaller(s.chatGeo(), s.callerIP(r))
	k := callerKey{route: route, entry: entryOf(r), class: class, region: region}
	c := &s.callerNet
	c.once.Do(func() { go s.runCallerNetFlush() })
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.hours == nil {
		c.hours = map[int64]map[callerKey]*callerCounts{}
	}
	h := now.Unix() / 3600
	m := c.hours[h]
	if m == nil {
		m = map[callerKey]*callerCounts{}
		c.hours[h] = m
	}
	x := m[k]
	if x == nil {
		x = &callerCounts{}
		m[k] = x
	}
	x.n++
	if status >= 500 {
		x.fails++
	}
	if route == callerMCP && r.Header.Get("Mcp-Session-Id") == "" {
		x.sessions++
	}
	if route == callerMCPStream {
		return
	}
	ms := took.Milliseconds()
	x.sum += ms
	if ms > x.max {
		x.max = ms
	}
	i := len(store.CallerNetBuckets)
	for j, ub := range store.CallerNetBuckets {
		if ms <= ub {
			i = j
			break
		}
	}
	x.b[i]++
}

func (s *Server) runCallerNetFlush() {
	t := time.NewTicker(time.Minute)
	defer t.Stop()
	for range t.C {
		s.flushCallerNet()
	}
}

// flushCallerNet hands the counts to the store; on a write error they are
// kept for the next minute.
func (s *Server) flushCallerNet() {
	c := &s.callerNet
	c.mu.Lock()
	hours := c.hours
	c.hours = nil
	c.mu.Unlock()
	if len(hours) == 0 || s.Store == nil {
		return
	}
	rows := []store.CallerNetRow{}
	for h, m := range hours {
		for k, x := range m {
			rows = append(rows, store.CallerNetRow{Hour: h, Route: k.route, Entry: k.entry, Class: k.class, Region: k.region,
				N: x.n, Fails: x.fails, Sessions: x.sessions, SumMS: x.sum, MaxMS: x.max, Buckets: x.b})
		}
	}
	if err := s.Store.AddCallerNet(rows); err != nil {
		log.Printf("caller networks: not recorded (%v) — kept for the next minute", err)
		c.mu.Lock()
		if c.hours == nil {
			c.hours = map[int64]map[callerKey]*callerCounts{}
		}
		for h, m := range hours {
			if c.hours[h] == nil {
				c.hours[h] = map[callerKey]*callerCounts{}
			}
			for k, x := range m {
				y := c.hours[h][k]
				if y == nil {
					c.hours[h][k] = x
					continue
				}
				y.n += x.n
				y.fails += x.fails
				y.sessions += x.sessions
				y.sum += x.sum
				if x.max > y.max {
					y.max = x.max
				}
				for i := range y.b {
					y.b[i] += x.b[i]
				}
			}
		}
		c.mu.Unlock()
	}
}

// CallerNetSummary is one route × entry × class × region over a window.
type CallerNetSummary struct {
	Route    string  `json:"route"`
	Entry    string  `json:"entry"`
	Class    string  `json:"class"`
	Region   string  `json:"region"`
	N        int64   `json:"n"`
	Fails    int64   `json:"fails"`
	Sessions int64   `json:"sessions"`
	MeanMS   float64 `json:"mean_ms"`
	MaxMS    int64   `json:"max_ms"`
	// P50MS / P95MS are bucket upper bounds (-1: past the last bound).
	P50MS int64 `json:"p50_ms"`
	P95MS int64 `json:"p95_ms"`
}

// callerNetSummary folds hourly rows into one line per key, busiest first.
func callerNetSummary(rows []store.CallerNetRow) []CallerNetSummary {
	type acc struct {
		CallerNetSummary
		sum int64
		b   [5]int64
	}
	m := map[callerKey]*acc{}
	for _, x := range rows {
		k := callerKey{x.Route, x.Entry, x.Class, x.Region}
		a := m[k]
		if a == nil {
			a = &acc{CallerNetSummary: CallerNetSummary{Route: x.Route, Entry: x.Entry, Class: x.Class, Region: x.Region}}
			m[k] = a
		}
		a.N += x.N
		a.Fails += x.Fails
		a.Sessions += x.Sessions
		a.sum += x.SumMS
		if x.MaxMS > a.MaxMS {
			a.MaxMS = x.MaxMS
		}
		for i := range a.b {
			a.b[i] += x.Buckets[i]
		}
	}
	out := []CallerNetSummary{}
	for _, a := range m {
		timed := int64(0)
		for _, v := range a.b {
			timed += v
		}
		if timed > 0 {
			a.MeanMS = float64(a.sum) / float64(timed)
		}
		a.P50MS = callerQuantile(a.b, timed, 0.50)
		a.P95MS = callerQuantile(a.b, timed, 0.95)
		out = append(out, a.CallerNetSummary)
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].N != out[j].N {
			return out[i].N > out[j].N
		}
		return out[i].Route+out[i].Entry+out[i].Class+out[i].Region < out[j].Route+out[j].Entry+out[j].Class+out[j].Region
	})
	return out
}

// callerQuantile: the upper bound of the bucket holding the q-th request; 0
// with none timed, -1 past the last bound.
func callerQuantile(b [5]int64, total int64, q float64) int64 {
	if total == 0 {
		return 0
	}
	need := int64(q*float64(total) + 0.999999)
	if need < 1 {
		need = 1
	}
	seen := int64(0)
	for i, v := range b {
		seen += v
		if seen >= need {
			if i < len(store.CallerNetBuckets) {
				return store.CallerNetBuckets[i]
			}
			return -1
		}
	}
	return -1
}
