package api

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"strings"
	"testing"
	"time"
)

// Who calls the agent door, by kind of network (caller_net.go): a request to
// /mcp or the OAuth endpoints is classed off the geo database and counted;
// nothing of the address, the person or the session is kept.

func callerTestSegs() []struct {
	start, end netip.Addr
	region     string
} {
	a := netip.MustParseAddr
	return []struct {
		start, end netip.Addr
		region     string
	}{
		{a("8.212.0.0"), a("8.212.255.255"), "中国|0|0|阿里|CN"},
		{a("13.32.0.0"), a("13.32.255.255"), "United States|Texas|Dallas|Amazon.com, Inc.|US"},
		{a("43.139.0.0"), a("43.139.255.255"), "中国|香港特别行政区|0|腾讯|CN"},
		{a("81.69.0.0"), a("81.69.255.255"), "中国|上海市|上海市|腾讯|CN"},
		{a("112.65.0.0"), a("112.65.255.255"), "中国|上海市|上海市|联通|CN"},
		{a("150.109.0.0"), a("150.109.255.255"), "Singapore|Singapore|0|Tencent Building, Kejizhongyi Avenue|SG"},
		{a("198.51.100.0"), a("198.51.100.255"), "United States|California|0|Google LLC|US"},
		{a("203.0.113.0"), a("203.0.113.255"), "中国|0|广东省|深圳市|电信"}, // v2 layout
	}
}

func TestClassifyCaller(t *testing.T) {
	db, err := loadGeoDB(writeTestXDB(t, callerTestSegs()))
	if err != nil {
		t.Fatal(err)
	}
	for _, c := range []struct{ ip, class, region string }{
		{"81.69.1.2", netTencent, callerRegionCN},
		{"43.139.0.9", netTencent, callerRegionIntl}, // Hong Kong is not the mainland
		{"150.109.3.4", netTencent, callerRegionIntl},
		{"8.212.8.11", netAlibaba, callerRegionCN},
		{"13.32.0.1", netAWS, callerRegionIntl},
		{"198.51.100.7", netCloud, callerRegionIntl},
		{"112.65.60.54", netISP, callerRegionCN},
		{"203.0.113.5", netISP, callerRegionCN},
		{"9.9.9.9", netUnknown, callerRegionUnset},
	} {
		class, region := classifyCaller(db, netip.MustParseAddr(c.ip))
		if class != c.class || region != c.region {
			t.Errorf("%s → %s/%s; want %s/%s", c.ip, class, region, c.class, c.region)
		}
	}
	if class, region := classifyCaller(nil, netip.MustParseAddr("81.69.1.2")); class != netUnknown || region != callerRegionUnset {
		t.Errorf("no database → %s/%s; want unknown", class, region)
	}
}

func TestCallerIPSkipsFrontDoor(t *testing.T) {
	s := &Server{FrontDoorIPs: []netip.Prefix{netip.MustParsePrefix("47.251.150.0/24")}}
	for _, c := range []struct{ xff, remote, want string }{
		// the accelerator ends TLS and appends itself: the caller is left of it
		{"81.69.1.2, 47.251.150.9", "10.42.0.5:1234", "81.69.1.2"},
		// PROXY protocol: traefik appends the client itself
		{"81.69.1.2", "10.42.0.5:1234", "81.69.1.2"},
		// a replica handed it on: its private hop is skipped
		{"81.69.1.2, 10.42.0.7", "10.42.0.7:1", "81.69.1.2"},
		{"", "81.69.1.2:443", "81.69.1.2"},
		{"", "47.251.150.9:443", ""}, // only the front door: no caller
	} {
		r := httptest.NewRequest("POST", "/mcp", nil)
		r.RemoteAddr = c.remote
		if c.xff != "" {
			r.Header.Set("X-Forwarded-For", c.xff)
		}
		got := s.callerIP(r)
		if (c.want == "" && got.IsValid()) || (c.want != "" && got.String() != c.want) {
			t.Errorf("xff=%q remote=%q → %v; want %q", c.xff, c.remote, got, c.want)
		}
	}
}

func TestCallerNetCounts(t *testing.T) {
	st := tmStore(t)
	s := &Server{Store: st, ChatGeoDB: writeTestXDB(t, callerTestSegs())}
	h := s.forwardedTrust(s.logRequests(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == OAuthTokenPath {
			w.WriteHeader(500)
			return
		}
		w.WriteHeader(200)
	})))
	send := func(method, path, xff, sid string) {
		r := httptest.NewRequest(method, path, strings.NewReader("{}"))
		r.RemoteAddr = "10.42.0.5:1234"
		r.Header.Set("X-Forwarded-For", xff)
		if sid != "" {
			r.Header.Set("Mcp-Session-Id", sid)
		}
		h.ServeHTTP(httptest.NewRecorder(), r)
	}
	send("POST", "/mcp", "81.69.1.2", "")    // initialize: a new session
	send("POST", "/mcp", "81.69.1.2", "s-1") // tools/list in it
	send("POST", "/mcp", "81.69.1.3", "s-1") // another Tencent host
	send("GET", "/mcp", "81.69.1.2", "s-1")  // the SSE stream: counted, not timed
	send("POST", OAuthTokenPath, "112.65.60.54", "")
	send("GET", "/v1/me/plan", "112.65.60.54", "") // not the agent door
	s.flushCallerNet()

	rows, err := st.CallerNetSince(time.Now().Add(-time.Hour))
	if err != nil {
		t.Fatal(err)
	}
	sum := callerNetSummary(rows)
	find := func(route, class string) *CallerNetSummary {
		for i := range sum {
			if sum[i].Route == route && sum[i].Class == class {
				return &sum[i]
			}
		}
		return nil
	}
	if x := find(callerMCP, netTencent); x == nil || x.N != 3 || x.Sessions != 1 || x.Region != callerRegionCN || x.Entry != entryDirect || x.P50MS != 100 {
		t.Fatalf("mcp from Tencent Cloud: %+v", x)
	}
	if x := find(callerMCPStream, netTencent); x == nil || x.N != 1 || x.MeanMS != 0 {
		t.Fatalf("mcp stream: %+v", x)
	}
	if x := find(callerToken, netISP); x == nil || x.N != 1 || x.Fails != 1 {
		t.Fatalf("token from a mainland ISP: %+v", x)
	}
	if len(sum) != 3 {
		t.Fatalf("only the agent door is counted: %+v", sum)
	}
	// nothing that names a caller is stored
	b, _ := json.Marshal(rows)
	for _, bad := range []string{"81.69", "112.65", "s-1"} {
		if strings.Contains(string(b), bad) {
			t.Fatalf("stored rows carry %q: %s", bad, b)
		}
	}
	// a second flush adds, never replaces
	send("POST", "/mcp", "81.69.1.2", "s-1")
	s.flushCallerNet()
	rows, _ = st.CallerNetSince(time.Now().Add(-time.Hour))
	if x := callerNetSummary(rows); x[0].Route != callerMCP || x[0].N != 4 {
		t.Fatalf("after a second flush: %+v", x)
	}
}

func TestCallerQuantile(t *testing.T) {
	b := [5]int64{90, 5, 3, 1, 1}
	if got := callerQuantile(b, 100, 0.5); got != 100 {
		t.Errorf("p50 = %d", got)
	}
	if got := callerQuantile(b, 100, 0.95); got != 300 {
		t.Errorf("p95 = %d", got)
	}
	if got := callerQuantile([5]int64{0, 0, 0, 0, 2}, 2, 0.5); got != -1 {
		t.Errorf("past the last bound = %d", got)
	}
	if got := callerQuantile([5]int64{}, 0, 0.5); got != 0 {
		t.Errorf("none timed = %d", got)
	}
}
