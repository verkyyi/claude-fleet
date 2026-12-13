package api

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"testing"
	"testing/fstest"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// 连接即试用: someone the list does not name signs in on the way to an
// agent's OAuth consent; with fleet.agent_trial_code naming a code they come
// in through it as a scan of it would, else they are refused as before.

type agentTrialHarness struct {
	*wxHarness
	code  store.TrialCode
	query url.Values // the agent's OAuth request
}

func newAgentTrialHarness(t *testing.T) *agentTrialHarness {
	t.Helper()
	// newWaysHarness + the service account's road, with the fleet module on
	// before the routes are made: the agent door is the fleet module's.
	wx := newFakeWeChat(t)
	mails := make(chan sentMail, 16)
	// the store is a copy of the fleet template, which holds the fleet
	// registry (OAuth clients, grants) — EnsureNodes' work, done once per test
	// binary (claude-fleet#4794)
	gh := newGitHubHarnessOn(t, openFleetTestStore(t), func(s *Server) {
		s.Fleet = true
		s.ConsoleFS = fstest.MapFS{"app/index.html": {Data: []byte("APP-ENTRY")}}
		s.WeChat = &WeChatAuth{WebAppID: "web-app", WebSecret: "sec-web-app", MPAppID: "mp-app", MPSecret: "sec-mp-app",
			AuthorizeBase: "https://open.example", APIBase: wx.srv.URL}
		s.Email = &EmailAuth{Send: func(_ context.Context, to, subject, body string) error {
			mails <- sentMail{to, subject, body}
			return nil
		}}
	})
	wb := newFakeWorkbench(t)
	gh.srv.WxGW = &WxGateway{URL: wb.srv.URL + "/internal/wx", Token: "gate-secret", APIBase: wb.srv.URL}
	h := &wxHarness{waysHarness: &waysHarness{ghHarness: gh, wx: wx, mails: mails}, wb: wb}
	now := time.Now()
	c := store.TrialCode{ID: "tc-workbuddy", Scene: wxTrialSceneMin, Channel: "workbuddy",
		Terms: "days=7,tokens=1000000", Cap: 200, CreatedBy: "test", CreatedAt: now}
	if err := h.srv.Store.CreateTrialCode(c); err != nil {
		t.Fatal(err)
	}
	reg, _ := json.Marshal(map[string]any{"client_name": "WorkBuddy", "redirect_uris": []string{"http://127.0.0.1:4000/callback"}})
	resp, err := http.Post(h.http.URL+OAuthRegisterPath, "application/json", bytes.NewReader(reg))
	if err != nil {
		t.Fatal(err)
	}
	var cl map[string]any
	_ = json.NewDecoder(resp.Body).Decode(&cl)
	resp.Body.Close()
	id, _ := cl["client_id"].(string)
	if id == "" {
		t.Fatalf("register: HTTP %d %v", resp.StatusCode, cl)
	}
	q := url.Values{"response_type": {"code"}, "client_id": {id}, "redirect_uri": {"http://127.0.0.1:4000/callback"},
		"code_challenge": {pkceS256(strings.Repeat("v", 50))}, "code_challenge_method": {"S256"},
		"state": {"xyz"}, "scope": {"read talk"}, "resource": {h.http.URL + "/mcp"}}
	return &agentTrialHarness{wxHarness: h, code: c, query: q}
}

func (h *agentTrialHarness) on(t *testing.T) { setHubSetting(t, h.srv, AgentTrialCodeKey, h.code.ID) }

// consentURL is the consent page's address the sign-in comes back to.
func (h *agentTrialHarness) consentURL() string { return oauthConsentPagePath + "?" + h.query.Encode() }

// toConsent opens the agent's /oauth/authorize in a signed-out browser: the
// consent page remembers itself and sends it to sign in.
func (h *agentTrialHarness) toConsent(t *testing.T) *browser {
	t.Helper()
	b := newBrowser(t, "")
	b.c.Jar.SetCookies(mustURL(h.http.URL+"/"), []*http.Cookie{{Name: langCookie, Value: "zh-CN", Path: "/"}}) // the pages in Chinese
	resp, _ := b.do(http.MethodGet, h.http.URL+OAuthAuthorizePath+"?"+h.query.Encode(), nil)
	if resp.StatusCode != http.StatusFound {
		t.Fatalf("authorize = %d", resp.StatusCode)
	}
	resp, _ = b.do(http.MethodGet, h.http.URL+resp.Header.Get("Location"), nil)
	if resp.StatusCode != http.StatusFound || !strings.HasPrefix(resp.Header.Get("Location"), AppPrefix+"/signin") {
		t.Fatalf("consent page signed out = %d → %q; want the sign-in", resp.StatusCode, resp.Header.Get("Location"))
	}
	var ret string
	for _, c := range b.c.Jar.Cookies(mustURL(h.http.URL + "/")) {
		if c.Name == entryReturnCookie {
			ret = c.Value
		}
	}
	if ret != h.consentURL() {
		t.Fatalf("return cookie %q; want the consent page", ret)
	}
	return b
}

// wxSignIn: openid (unionid union) scans b's sign-in code and b finishes.
func (h *agentTrialHarness) wxSignIn(t *testing.T, b *browser, openid, union string) (*http.Response, string) {
	t.Helper()
	scene, _ := h.signinScene(t, b)
	h.wb.scan(scene, openid, union)
	return b.do(http.MethodGet, h.http.URL+wxPollPath+"?s="+strconv.FormatInt(scene, 10), nil)
}

func (h *agentTrialHarness) grants(t *testing.T) []store.TrialGrant {
	t.Helper()
	gs, err := h.srv.Store.TrialGrantsOfCode(h.code.ID)
	if err != nil {
		t.Fatal(err)
	}
	return gs
}

// oauthRequest is the consent page's first call, as b.
func (h *agentTrialHarness) oauthRequest(t *testing.T, b *browser) int {
	t.Helper()
	req, _ := http.NewRequest(http.MethodGet, h.http.URL+MeOAuthRequestPath+"?"+h.query.Encode(), nil)
	req.Header.Set("Accept", "application/json")
	resp, err := b.c.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	return resp.StatusCode
}

// Off — unset, or "off" — a new WeChat on its way to consent is refused as
// it always was: the applicant note, /apply, no person, no grant.
func TestAgentTrialOffRefusedAsToday(t *testing.T) {
	for _, v := range []string{"", "off"} {
		h := newAgentTrialHarness(t)
		if v != "" {
			setHubSetting(t, h.srv, AgentTrialCodeKey, v)
		}
		b := h.toConsent(t)
		fin, _ := h.wxSignIn(t, b, "open-off", "union-off")
		if fin.StatusCode != http.StatusFound || fin.Header.Get("Location") != applicantPath {
			t.Fatalf("[%q] → %d %q; want /apply as before", v, fin.StatusCode, fin.Header.Get("Location"))
		}
		if pid, _ := b.session(h.waysHarness); pid != "" {
			t.Fatalf("[%q] signed in as %s", v, pid)
		}
		if pid, _ := h.srv.Store.IdentityPrincipal(store.IdentityWeChat, "union-off"); pid != "" || len(h.grants(t)) != 0 {
			t.Fatalf("[%q] a person %q or a grant was made", v, pid)
		}
	}
}

// On: a new WeChat signing in toward consent is a trial member with the
// code's terms, back on the consent page, which it may now read; the trial
// is the code's (request approved by qr:<code>, audit 试用码 workbuddy). The
// same WeChat again is the member it is — one grant, one counted.
func TestAgentTrialWeChatToConsent(t *testing.T) {
	h := newAgentTrialHarness(t)
	h.on(t)
	b := h.toConsent(t)
	fin, _ := h.wxSignIn(t, b, "open-wb", "union-wb")
	if fin.StatusCode != http.StatusFound || fin.Header.Get("Location") != h.consentURL() {
		t.Fatalf("sign-in → %d %q; want the consent page", fin.StatusCode, fin.Header.Get("Location"))
	}
	pid, via := b.session(h.waysHarness)
	if pid == "" || via != store.IdentityWeChat {
		t.Fatalf("session %q via %q", pid, via)
	}
	if role, _ := h.srv.personRole(pid); role != roleUser {
		t.Fatalf("role %q; want a member (user), never the anonymous trial", role)
	}
	set, _ := h.srv.Store.FleetSettings()
	if l, ok := memberLimitsOf(set, pid); !ok || l.Tokens != 1_000_000 || l.Until.Sub(time.Now()) < 6*24*time.Hour {
		t.Fatalf("limits = %+v %v; want the code's", l, ok)
	}
	gs := h.grants(t)
	if len(gs) != 1 || gs[0].State != store.GrantGranted || gs[0].Principal != pid || gs[0].Who != "wx:union-wb" || gs[0].OpenID != "open-wb" {
		t.Fatalf("grants = %+v", gs)
	}
	reqs, _ := h.srv.Store.Requests().ByIdentity(store.IdentityWeChat, "union-wb")
	if len(reqs) != 1 || reqs[0].State != store.RequestApproved || reqs[0].DecidedBy != "qr:"+h.code.ID {
		t.Fatalf("requests = %+v", reqs)
	}
	var n int
	_ = h.srv.Store.DB().QueryRow(`SELECT COUNT(*) FROM hub_audit WHERE detail LIKE '%试用码 workbuddy%'`).Scan(&n)
	if n == 0 {
		t.Fatal("no audit line names 试用码 workbuddy")
	}
	if c := h.oauthRequest(t, b); c != http.StatusOK {
		t.Fatalf("/v1/me/oauth/request = %d; want the consent card", c)
	}
	// again: the member, no second grant, the day counted once
	b2 := h.toConsent(t)
	fin, _ = h.wxSignIn(t, b2, "open-wb", "union-wb")
	if got, _ := b2.session(h.waysHarness); got != pid || fin.Header.Get("Location") != h.consentURL() {
		t.Fatalf("second sign-in %q → %q", got, fin.Header.Get("Location"))
	}
	if n, _ := h.srv.Store.TrialGrantedSince("", trialDayStart(time.Now())); n != 1 || len(h.grants(t)) != 1 {
		t.Fatalf("granted today %d, grants %d; want 1, 1", n, len(h.grants(t)))
	}
}

// A sign-in NOT toward consent is refused as before, the setting on.
func TestAgentTrialOnlyTowardConsent(t *testing.T) {
	h := newAgentTrialHarness(t)
	h.on(t)
	b := newBrowser(t, "")
	fin, _ := h.wxSignIn(t, b, "open-else", "union-else")
	if fin.Header.Get("Location") != applicantPath {
		t.Fatalf("→ %q; want /apply", fin.Header.Get("Location"))
	}
	if pid, _ := b.session(h.waysHarness); pid != "" || len(h.grants(t)) != 0 {
		t.Fatalf("signed in %q, grants %d", pid, len(h.grants(t)))
	}
}

// fleet.qr.daily holds: past it a sign-in toward consent is told so on a
// page — no session, no sign-in loop (the return is spent).
func TestAgentTrialDailyCap(t *testing.T) {
	h := newAgentTrialHarness(t)
	h.on(t)
	setHubSetting(t, h.srv, QRDailyKey, "1")
	if fin, _ := h.wxSignIn(t, h.toConsent(t), "open-d1", "union-d1"); fin.Header.Get("Location") != h.consentURL() {
		t.Fatalf("first → %q", fin.Header.Get("Location"))
	}
	b := h.toConsent(t)
	fin, body := h.wxSignIn(t, b, "open-d2", "union-d2")
	if fin.StatusCode != http.StatusOK || !strings.Contains(body, "今天的试用名额发完了") {
		t.Fatalf("second = %d\n%s", fin.StatusCode, body)
	}
	if pid, _ := b.session(h.waysHarness); pid != "" || len(h.grants(t)) != 1 {
		t.Fatalf("signed in %q, grants %d", pid, len(h.grants(t)))
	}
	for _, c := range b.c.Jar.Cookies(mustURL(h.http.URL + "/")) {
		if c.Name == entryReturnCookie {
			t.Fatal("the return to consent was left: the next sign-in would loop back")
		}
	}
}

// Machines busy: the seeker waits in line, told on a page; asking again is
// the same place, one grant; the line served, the next sign-in is a member.
func TestAgentTrialQueuedOnce(t *testing.T) {
	h := newAgentTrialHarness(t)
	h.on(t)
	setHubSetting(t, h.srv, ClientDefaultsPrefix+"FLEET_AGENT", "no-such-agent") // qrHold: busy
	for i := 0; i < 2; i++ {
		fin, body := h.wxSignIn(t, h.toConsent(t), "open-q", "union-q")
		if fin.StatusCode != http.StatusOK || !strings.Contains(body, "试用排队中") {
			t.Fatalf("try %d = %d\n%s", i, fin.StatusCode, body)
		}
	}
	if gs := h.grants(t); len(gs) != 1 || gs[0].State != store.GrantQueued {
		t.Fatalf("grants = %+v; want one in line", gs)
	}
	setHubSetting(t, h.srv, ClientDefaultsPrefix+"FLEET_AGENT", "")
	h.srv.trialQueuePass(t.Context(), time.Now())
	gs := h.grants(t)
	if len(gs) != 1 || gs[0].State != store.GrantGranted {
		t.Fatalf("after the line = %+v", gs)
	}
	b := h.toConsent(t)
	if fin, _ := h.wxSignIn(t, b, "open-q", "union-q"); fin.Header.Get("Location") != h.consentURL() {
		t.Fatalf("after its turn → %q", fin.Header.Get("Location"))
	}
	if got, _ := b.session(h.waysHarness); got != gs[0].Principal {
		t.Fatalf("signed in %q; want %s", got, gs[0].Principal)
	}
}

// An address takes the same road, keyed email:<address>; one trial each.
func TestAgentTrialEmail(t *testing.T) {
	h := newAgentTrialHarness(t)
	h.on(t)
	// By default only WeChat takes the agent trial: an address is refused as today.
	b0 := h.toConsent(t)
	h.startMail(t, b0, "Cheap@Example.com")
	m0 := h.mail(t)
	resp0, _ := b0.do(http.MethodGet, mailLinkRE.FindString(m0.body), nil)
	if resp0.Header.Get("Location") == h.consentURL() {
		t.Fatal("an email sign-in took the agent trial with fleet.agent_trial_ways at its default (wechat)")
	}
	setHubSetting(t, h.srv, AgentTrialWaysKey, "wechat,email")
	b := h.toConsent(t)
	h.startMail(t, b, "New@Example.com")
	m := h.mail(t)
	link := mailLinkRE.FindString(m.body)
	resp, _ := b.do(http.MethodGet, link, nil)
	if resp.Header.Get("Location") != h.consentURL() {
		t.Fatalf("mail sign-in → %d %q", resp.StatusCode, resp.Header.Get("Location"))
	}
	pid, _ := b.session(h.waysHarness)
	if role, _ := h.srv.personRole(pid); pid == "" || role != roleUser {
		t.Fatalf("session %q role %q", pid, role)
	}
	if gs := h.grants(t); len(gs) != 1 || gs[0].Who != "email:new@example.com" || gs[0].OpenID != "" {
		t.Fatalf("grants = %+v", gs)
	}
	if c := h.oauthRequest(t, b); c != http.StatusOK {
		t.Fatalf("/v1/me/oauth/request = %d", c)
	}
}

// The setting takes a code's id or off, nothing else.
func TestAgentTrialSettingCheck(t *testing.T) {
	h := newAgentTrialHarness(t)
	check := hubSettings[AgentTrialCodeKey].check
	if v, why := check(h.srv, " "+h.code.ID+" "); why != "" || v != h.code.ID {
		t.Fatalf("code id = %q %q", v, why)
	}
	if v, why := check(h.srv, "OFF"); why != "" || v != "off" {
		t.Fatalf("off = %q %q", v, why)
	}
	if _, why := check(h.srv, "tc-nope"); why == "" {
		t.Fatal("an unknown code was taken")
	}
}

// siteCode adds a second code for the site's own sign-ins and names it in
// fleet.site_trial_code.
func (h *agentTrialHarness) siteCode(t *testing.T) store.TrialCode {
	t.Helper()
	c := store.TrialCode{ID: "tc-site", Scene: wxTrialSceneMin + 1, Channel: "site",
		Terms: "days=7,tokens=1000000", Cap: 200, CreatedBy: "test", CreatedAt: time.Now()}
	if err := h.srv.Store.CreateTrialCode(c); err != nil {
		t.Fatal(err)
	}
	setHubSetting(t, h.srv, SiteTrialCodeKey, c.ID)
	return c
}

// fleet.site_trial_code on: a WeChat that signs in on the site itself (no
// agent's consent) is a trial member through the site's code — no /apply
// request waiting on an admin — and lands in the console.
func TestSiteTrialWeChatSignIn(t *testing.T) {
	h := newAgentTrialHarness(t)
	site := h.siteCode(t)
	b := newBrowser(t, "")
	fin, _ := h.wxSignIn(t, b, "open-site", "union-site")
	if fin.StatusCode != http.StatusFound || fin.Header.Get("Location") != AppPrefix {
		t.Fatalf("sign-in → %d %q; want the console", fin.StatusCode, fin.Header.Get("Location"))
	}
	pid, _ := b.session(h.waysHarness)
	if role, _ := h.srv.personRole(pid); pid == "" || role != roleUser {
		t.Fatalf("session %q role %q; want a member", pid, role)
	}
	set, _ := h.srv.Store.FleetSettings()
	if l, ok := memberLimitsOf(set, pid); !ok || l.Tokens != 1_000_000 {
		t.Fatalf("limits = %+v %v; want the code's", l, ok)
	}
	gs, _ := h.srv.Store.TrialGrantsOfCode(site.ID)
	if len(gs) != 1 || gs[0].Principal != pid || len(h.grants(t)) != 0 {
		t.Fatalf("site grants %+v, agent grants %d; want one on the site's code only", gs, len(h.grants(t)))
	}
	reqs, _ := h.srv.Store.Requests().ByIdentity(store.IdentityWeChat, "union-site")
	if len(reqs) != 1 || reqs[0].State != store.RequestApproved {
		t.Fatalf("requests = %+v; want one approved by the code, none pending", reqs)
	}
	var n int
	_ = h.srv.Store.DB().QueryRow(`SELECT COUNT(*) FROM hub_audit WHERE detail LIKE '%网站登录 · 试用码 site%'`).Scan(&n)
	if n == 0 {
		t.Fatal("no audit line names 网站登录 · 试用码 site")
	}
}

// Both on: toward consent takes the agent's code, the site's stays apart.
func TestSiteTrialLeavesConsentToAgentCode(t *testing.T) {
	h := newAgentTrialHarness(t)
	h.on(t)
	site := h.siteCode(t)
	if fin, _ := h.wxSignIn(t, h.toConsent(t), "open-wb2", "union-wb2"); fin.Header.Get("Location") != h.consentURL() {
		t.Fatalf("→ %q; want the consent page", fin.Header.Get("Location"))
	}
	gs, _ := h.srv.Store.TrialGrantsOfCode(site.ID)
	if len(h.grants(t)) != 1 || len(gs) != 0 {
		t.Fatalf("agent grants %d, site grants %d; want 1, 0", len(h.grants(t)), len(gs))
	}
}

// The site's day spent: told on the site's own words (sign in again), not
// 「回到刚才的应用」.
func TestSiteTrialDailyCapWording(t *testing.T) {
	h := newAgentTrialHarness(t)
	h.siteCode(t)
	setHubSetting(t, h.srv, QRDailyKey, "1")
	zh := func() *browser {
		b := newBrowser(t, "")
		b.c.Jar.SetCookies(mustURL(h.http.URL+"/"), []*http.Cookie{{Name: langCookie, Value: "zh-CN", Path: "/"}})
		return b
	}
	if fin, _ := h.wxSignIn(t, zh(), "open-s1", "union-s1"); fin.Header.Get("Location") != AppPrefix {
		t.Fatalf("first → %q", fin.Header.Get("Location"))
	}
	fin, body := h.wxSignIn(t, zh(), "open-s2", "union-s2")
	if fin.StatusCode != http.StatusOK || !strings.Contains(body, "明天再登录一次") || strings.Contains(body, "回到刚才的应用") {
		t.Fatalf("second = %d\n%s", fin.StatusCode, body)
	}
}

// An address's aliases share one trial: name+tag@ is name@'s mailbox.
func TestWayTrialSeekerMailboxKey(t *testing.T) {
	a := wayTrialSeeker(store.IdentityEmail, "Name+one@Example.com")
	b := wayTrialSeeker(store.IdentityEmail, "name+two@example.com")
	if a.Who != b.Who || a.Who != "email:name@example.com" {
		t.Fatalf("keys %q, %q; want one mailbox key", a.Who, b.Who)
	}
	if g := wayTrialSeeker(store.IdentityGitHub, "12345"); g.Who != "github:12345" {
		t.Fatalf("github key %q", g.Who)
	}
}
