package api

import (
	"html/template"
	"log"
	"net/http"
	"strconv"
	"strings"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/i18n"
)

// 连接即试用: a person who has never used the hub clicks 连接 in an outside
// agent (a WorkBuddy MCP connector), lands on the OAuth consent page signed
// out, signs in — and the list refuses them, for nobody invited them. With
// fleet.agent_trial_code naming a 试用二维码 (trial_codes.go), that sign-in is
// admitted through the code exactly as a scan of it would be (trialDecide:
// one trial per WeChat / way ever, the code's state, date and cap, the day's
// cap fleet.qr.daily, the line when the machines are busy, the burst alarm),
// and the browser goes on to the consent card as a trial MEMBER — roleUser
// with the code's limits — never as the anonymous /app/try trial
// (agent_grants.go refuses roleTrial).
//
// Only a sign-in on its way to the consent page takes this road: the return
// cookie (rememberAppReturn) names oauthConsentPagePath. Any other refused
// sign-in goes to /apply as before, and with the setting off nothing here
// runs at all. A trial that cannot start now (in line, the day spent, tried
// already, the code full or stopped) is told so on a page of its own, never
// sent round the sign-in again.
//
// The one-trial key is the trial codes' own for a WeChat (wx:<unionid>, else
// mp:<openid>), and <kind>:<subject> for an address or a GitHub account.

// AgentTrialCodeKey names the code; "off" (the default) = no such road.
const AgentTrialCodeKey = "fleet.agent_trial_code"

// SiteTrialCodeKey is the same road for a sign-in on the site itself (not on
// its way to an agent's consent): someone who signs in at /app with no invite
// gets their trial through this code instead of an /apply request waiting on
// an admin. Its own code, so the site's trials count apart from an agent's.
// The ways are fleet.agent_trial_ways for both roads.
const SiteTrialCodeKey = "fleet.site_trial_code"

func init() {
	hubSettings[AgentTrialCodeKey] = hubSetting{def: "off",
		help: "a 试用二维码's id (tc-…): someone not on the list who signs in on the way to an agent's OAuth consent gets their trial through it, as a scan of it would; off = they are refused as anyone else",
		check: func(s *Server, v string) (string, string) {
			v = strings.TrimSpace(v)
			if strings.EqualFold(v, "off") {
				return "off", ""
			}
			if s.Store != nil {
				if c, err := s.Store.TrialCode(v); err == nil && c != nil {
					return c.ID, ""
				}
			}
			return "", AgentTrialCodeKey + " is a trial code's id (tc-…, from 试用二维码) or off"
		}}
	hubSettings[SiteTrialCodeKey] = hubSetting{def: "off",
		help: "a 试用二维码's id (tc-…): someone not on the list who signs in on the site itself (not toward an agent's consent) gets their trial through it instead of an /apply request; off = they apply as before",
		check: func(s *Server, v string) (string, string) {
			v = strings.TrimSpace(v)
			if strings.EqualFold(v, "off") {
				return "off", ""
			}
			if s.Store != nil {
				if c, err := s.Store.TrialCode(v); err == nil && c != nil {
					return c.ID, ""
				}
			}
			return "", SiteTrialCodeKey + " is a trial code's id (tc-…, from 试用二维码) or off"
		}}
	hubSettings[AgentTrialWaysKey] = hubSetting{def: "wechat",
		help: "which sign-in ways take the agent / site trial (fleet.agent_trial_code, fleet.site_trial_code): wechat (default), or a comma list of wechat, email, github",
		check: func(_ *Server, v string) (string, string) {
			out := []string{}
			for _, w := range strings.Split(strings.ToLower(v), ",") {
				switch w = strings.TrimSpace(w); w {
				case "wechat", "email", "github":
					out = append(out, w)
				case "":
				default:
					return "", AgentTrialWaysKey + " is a comma list of wechat, email, github"
				}
			}
			if len(out) == 0 {
				return "", AgentTrialWaysKey + " names at least one way (wechat, email, github)"
			}
			return strings.Join(out, ","), ""
		}}
	for k, v := range map[string]i18n.Text{
		"at.title":        {i18n.EN: "Connect an agent · {brand}", i18n.ZhCN: "连接 Agent · {brand}"},
		"at.queued.h1":    {i18n.EN: "Your trial is in line", i18n.ZhCN: "试用排队中"},
		"at.queued.lead":  {i18n.EN: "Trials are all in use right now; {n} ahead of you.", i18n.ZhCN: "试用名额正被用满，前面还有 {n} 位。"},
		"at.queued.wx":    {i18n.EN: "The service account messages you when it is your turn; then go back to the app and press Connect again.", i18n.ZhCN: "轮到你时服务号会发消息给你，之后回到刚才的应用再点一次「连接」。"},
		"at.queued.other": {i18n.EN: "Go back to the app and press Connect again in a little while.", i18n.ZhCN: "过一会儿回到刚才的应用，再点一次「连接」。"},
		"at.daily.h1":     {i18n.EN: "Today's trials are all given out", i18n.ZhCN: "今天的试用名额发完了"},
		"at.daily.lead":   {i18n.EN: "Go back to the app and press Connect again tomorrow.", i18n.ZhCN: "明天回到刚才的应用，再点一次「连接」就好。"},
		"at.tried.h1":     {i18n.EN: "You have tried {brand}", i18n.ZhCN: "你已经试用过 {brand}"},
		"at.tried.lead":   {i18n.EN: "One trial each. Want to keep using it? Apply to become a member — the answer comes to you.", i18n.ZhCN: "每人试用一次。想继续用，可以申请成为成员，结果会发给你。"},
		"at.pending.h1":   {i18n.EN: "Your request is with us", i18n.ZhCN: "你的申请已提交"},
		"at.pending.lead": {i18n.EN: "When it is approved, go back to the app and press Connect again.", i18n.ZhCN: "通过后回到刚才的应用，再点一次「连接」。"},
		"at.halted.h1":    {i18n.EN: "Trials are paused", i18n.ZhCN: "试用暂停"},
		"at.halted.lead":  {i18n.EN: "Try connecting again later.", i18n.ZhCN: "稍后再回到刚才的应用点一次「连接」。"},
		"at.no.h1":        {i18n.EN: "{brand} cannot start a trial for you right now", i18n.ZhCN: "暂时不能为你开通 {brand} 试用"},
		"at.no.lead":      {i18n.EN: "No trial is open on this road just now. You can apply to use it — the answer comes to you.", i18n.ZhCN: "这条路的试用名额暂时没有了。可以申请使用，结果会发给你。"},
		"at.apply":        {i18n.EN: "Apply to use it", i18n.ZhCN: "申请使用"},
		"st.title":        {i18n.EN: "Your trial · {brand}", i18n.ZhCN: "开通试用 · {brand}"},
		"st.queued.wx":    {i18n.EN: "The service account messages you when it is your turn; then sign in again.", i18n.ZhCN: "轮到你时服务号会发消息给你，之后再登录一次就好。"},
		"st.queued.other": {i18n.EN: "Sign in again in a little while.", i18n.ZhCN: "过一会儿再登录一次。"},
		"st.daily.lead":   {i18n.EN: "Sign in again tomorrow.", i18n.ZhCN: "明天再登录一次就好。"},
		"st.pending.lead": {i18n.EN: "When it is approved, sign in again.", i18n.ZhCN: "通过后再登录一次。"},
		"st.halted.lead":  {i18n.EN: "Try signing in again later.", i18n.ZhCN: "稍后再登录一次。"},
	} {
		pageText[k] = v
	}
}

// AgentTrialWaysKey limits the agent trial to some sign-in ways: an email
// address costs nothing to make, so by default only WeChat (one per person,
// and the service account its results are delivered on) takes it.
const AgentTrialWaysKey = "fleet.agent_trial_ways"

// agentTrialWay says whether a sign-in of kind may take the agent trial.
func (s *Server) agentTrialWay(kind string) bool {
	v := strings.TrimSpace(s.setting(AgentTrialWaysKey))
	if v == "" {
		v = "wechat"
	}
	if kind == store.IdentityWeChatMP {
		kind = store.IdentityWeChat
	}
	for _, w := range strings.Split(strings.ToLower(v), ",") {
		if strings.TrimSpace(w) == kind {
			return true
		}
	}
	return false
}

// trialWayKey is the one-trial key of a way that is not a WeChat scan.
func trialWayKey(kind, subject string) string {
	switch kind {
	case store.IdentityWeChat:
		return "wx:" + subject
	case store.IdentityWeChatMP:
		return "mp:" + subject
	}
	return kind + ":" + subject
}

// trialWayOf reads a grant's key back as a way; "" for a key no road writes.
func trialWayOf(who string) (kind, subject string) {
	k, sub, ok := strings.Cut(who, ":")
	if !ok || sub == "" {
		return "", ""
	}
	switch k {
	case "wx":
		return store.IdentityWeChat, sub
	case "mp":
		return store.IdentityWeChatMP, sub
	case store.IdentityEmail, store.IdentityGitHub:
		return k, sub
	}
	return "", ""
}

// wayTrialSeeker is a sign-in by (kind, subject) asking a code for a trial.
func wayTrialSeeker(kind, subject string) trialSeeker {
	subject = store.NormIdentitySubject(kind, subject)
	// one trial per mailbox, not per alias: an address's +tag and a Gmail
	// address's dots do not buy another (store.TrialQuotaKey)
	t := trialSeeker{Who: trialWayKey(kind, store.TrialQuotaKey(kind, subject)),
		Identity: func() (string, string, error) { return kind, subject, nil }}
	if kind == store.IdentityWeChatMP {
		t.OpenID = subject
	}
	return t
}

// wxTrialSeeker is a service-account sign-in (wxLand) by u, read as
// (kind, subject) already, asking a code for a trial.
func wxTrialSeeker(u wxUser, kind, subject string) trialSeeker {
	t := trialSeeker{Who: trialWho(u), OpenID: u.OpenID,
		Identity: func() (string, string, error) { return kind, subject, nil }}
	if u.UnionID != "" {
		t.Before = "mp:" + u.OpenID
	}
	return t
}

// toConsent says whether r's sign-in comes back to the OAuth consent page.
func toConsent(r *http.Request) bool {
	c, err := r.Cookie(entryReturnCookie)
	return err == nil && strings.HasPrefix(c.Value, oauthConsentPagePath+"?") && appReturnOK(c.Value)
}

// agentTrialWanted: the road is on and r's sign-in is on its way to an
// agent's consent.
func (s *Server) agentTrialWanted(r *http.Request) bool {
	if !s.agentDoorOn() || !toConsent(r) {
		return false
	}
	v := strings.TrimSpace(s.setting(AgentTrialCodeKey))
	return v != "" && !strings.EqualFold(v, "off")
}

// trialRoad picks the code a refused sign-in takes its trial through: the
// agent's on the way to a consent, the site's otherwise. "" = no road.
func (s *Server) trialRoad(r *http.Request) (codeID string, site bool) {
	if !s.agentDoorOn() {
		return "", false
	}
	key := AgentTrialCodeKey
	if site = !toConsent(r); site {
		key = SiteTrialCodeKey
	}
	v := strings.TrimSpace(s.setting(key))
	if v == "" || strings.EqualFold(v, "off") {
		return "", site
	}
	return v, site
}

// agentTrialSignIn takes a sign-in the list refused for no invite (kind +
// subject, t its trial key) when it is on its way to an agent's consent and
// fleet.agent_trial_code names a code: admitted, the person is signed in and
// sent on to the consent card; otherwise a page says why. false: not this
// road — the caller answers the refusal as before.
func (s *Server) agentTrialSignIn(w http.ResponseWriter, r *http.Request, t trialSeeker, kind, subject, name string, now time.Time) bool {
	if s.Store == nil || !s.agentTrialWay(kind) {
		return false
	}
	codeID, site := s.trialRoad(r)
	if codeID == "" {
		return false
	}
	road := "连接 Agent"
	if site {
		road = "网站登录"
	}
	subject = store.NormIdentitySubject(kind, subject)
	loc := s.pageLocale(w, r)
	lang := "zh"
	if loc == i18n.EN {
		lang = "en"
	}
	code, err := s.Store.TrialCode(codeID)
	if err != nil {
		log.Printf("agent trial: code %s: %v", codeID, err)
	}
	d := trialDecision{Outcome: qrStopped}
	channel := "?"
	if code != nil {
		channel = code.Channel
		d = s.trialDecide(code, t, lang, now)
		if d.Approval {
			// The road files no request: a code for it gives trials outright.
			log.Printf("agent trial: code %s needs approval — a trial road gives no trial through it", code.ID)
			d.Outcome = qrRefused
		}
		scanBy := t.OpenID
		if scanBy == "" {
			scanBy = t.Who
		}
		s.recordScan(code.ID, scanBy, ternary(site, "site", "connect"), d.Outcome, now)
	}
	target := orDefault(name, subject) + " (" + kind + ")"
	if pid := d.Person; pid != "" {
		if role, err := s.personRole(pid); err == nil && (role == roleUser || role == roleAdmin) {
			_ = s.Store.HubAudit(pid, "signin", target, "ok", "as "+role+" · "+road+" · 试用码 "+channel+" ("+d.Outcome+")", now)
			if t.OpenID != "" {
				_ = s.Store.SetHubReach(store.HubReach{Owner: pid, Channel: store.ReachWeChatMP, Addr: t.OpenID,
					Followed: true, UpdatedAt: now})
			}
			s.signInAs(w, r, kind, pid, name, role, now)
			return true
		}
	}
	_ = s.Store.HubAudit(kind+":?", "signin", target, "refused", road+" · 试用码 "+channel+": "+d.Outcome, now)
	_ = entryReturnTo(w, r) // spent: a later sign-in does not come back to this request
	s.issueApplicant(w, r, kind, subject, orDefault(name, subject))
	s.agentTrialPage(w, r, loc, d, t.OpenID != "", site)
	return true
}

// agentTrialView is what agentTrialTmpl draws.
type agentTrialView struct {
	pageView
	H1, Lead, Next, Title string
	Apply                 bool
}

// agentTrialPage says why a sign-in toward an agent's consent got no trial
// now: in line, the day spent, tried, or none to give.
func (s *Server) agentTrialPage(w http.ResponseWriter, r *http.Request, loc string, d trialDecision, wx, site bool) {
	v := agentTrialView{pageView: newPageView(r, loc), Apply: true, Title: pageT(loc, "at.title")}
	// on the site the next step is signing in again, not 「连接」 in an app
	k := func(key string) string {
		if site {
			if _, ok := pageText["st."+strings.TrimPrefix(key, "at.")]; ok {
				return "st." + strings.TrimPrefix(key, "at.")
			}
		}
		return key
	}
	if site {
		v.Title = pageT(loc, "st.title")
	}
	switch d.Outcome {
	case qrQueued:
		ahead := 0
		if q, err := s.Store.QueuedTrialGrants(); err == nil && d.Grant != nil {
			for _, o := range q {
				if o.Who == d.Grant.Who {
					break
				}
				ahead++
			}
		}
		v.H1 = pageT(loc, "at.queued.h1")
		v.Lead = i18n.Interpolate(pageT(loc, "at.queued.lead"), map[string]string{"n": strconv.Itoa(ahead)})
		v.Next = pageT(loc, k(ternary(wx, "at.queued.wx", "at.queued.other")))
		v.Apply = false
	case qrDaily:
		v.H1, v.Lead, v.Apply = pageT(loc, "at.daily.h1"), pageT(loc, k("at.daily.lead")), false
	case qrTried, qrOn, qrMember:
		v.H1, v.Lead = pageT(loc, "at.tried.h1"), pageT(loc, "at.tried.lead")
	case qrPending:
		v.H1, v.Lead, v.Apply = pageT(loc, "at.pending.h1"), pageT(loc, k("at.pending.lead")), false
	case qrHalted:
		v.H1, v.Lead, v.Apply = pageT(loc, "at.halted.h1"), pageT(loc, k("at.halted.lead")), false
	default: // full, stopped, expired, refused
		v.H1, v.Lead = pageT(loc, "at.no.h1"), pageT(loc, "at.no.lead")
	}
	entryHeaders(w, loc)
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(http.StatusOK)
	if r.Method == http.MethodHead {
		return
	}
	c, err := agentTrialTmpl.Clone()
	if err != nil {
		return
	}
	if err := c.Funcs(pageFuncs(loc)).Execute(w, v); err != nil {
		log.Printf("agent trial page: %v", err)
	}
}

var agentTrialTmpl = template.Must(template.New("agent-trial").Funcs(pageFuncs(i18n.EN)).Parse(entryHead + `
<title>{{.Title}}</title></head><body><div class="page">` + entryTop + `
<main class="col"><div class="tile wait">` + clockIcon + `</div><h1>{{.H1}}<span class="dot">.</span></h1>
<p class="lead" data-at="lead">{{.Lead}}</p>{{if .Next}}<p class="lead">{{.Next}}</p>{{end}}
{{if .Apply}}<div class="stack"><a class="btn primary" href="/apply?new=1">{{t "at.apply"}}</a></div>{{end}}
</main></div></body></html>`))
