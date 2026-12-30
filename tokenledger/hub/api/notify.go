package api

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net/url"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/i18n"
)

// The hub's ONE way to tell someone something about their account
// (claude-fleet#4053, EPIC #4048 C5 · 共同约定 9): a request's result to the
// person who asked, new requests to every admin. Tell writes a notice into
// hub_notify_outbox where the event happens; the notice desk (RunNotify, on
// every replica — a notice is claimed with a lease, so it goes out once) sends
// it down the first road that works:
//
//  0. a request's applicant accepted its one-time subscription notification ⇒
//     try that grant once (CCQUOTA_WX_SUB_REVIEW), even without following;
//  1. they follow the service account (an openid in hub_reach, followed) and
//     the kind has a template (CCQUOTA_WX_TPL_REVIEW / _NEWREQ) ⇒ a template
//     message;
//  2. no template — or WeChat refused the template — and they talked to the
//     account in the last 48 hours ⇒ a customer-service message;
//  3. else a mail (CCQUOTA_SMTP_URL): the address the request named, else
//     their email sign-in;
//  4. nothing works ⇒ only the page says it: notify.undelivered.
//
// WeChat's 43004 (they no longer follow) marks the openid unfollowed and goes
// on to the mail. A road that could not be reached (workbench or WeChat down,
// the mail server refusing) is retried three times, 15 s · 30 s · 60 s apart,
// every try audited. Someone who asked for the page only is told nothing.
//
// An admin hears of a new request at once; the ones that come in during the
// next ten minutes reach them as one notice when the window ends
// (store.GatherNotice).
//
// Nothing secret goes out of here (BREAK-IT notify-leaks-secret): the
// workbench gate is wxgw.go's alone, a failure is audited as its errcode at
// most, and every word sent is built from the request itself.
//
// Templates (claude-fleet#4214): two of 「二四网络科技」's category templates —
// a result is 「项目申请审核结果通知」 (申请项目 thing3 · 申请账号
// character_string14 · 审核结果 thing5 · 审核时间 time6), new requests
// 「软件注册申请待审核通知」 (61558, category 1273: 用户名称 thing1 · 申请人
// thing2 · 申请时间 time4). NewReqFields maps the existing internal values
// onto the registered fields, preserving old deployments during rollout.
// WeChat holds a thing to 20 runes and a
// character_string to 32 of letters, digits and symbols — no Chinese — and a
// time to a bare time: reviewMsg / newReqMsg fill them within that. A refusal
// for a reason has no field; tapping through to /apply shows it.
//
// An admin's service notice (claude-fleet#4063, admin_notices.go) is a third
// kind, notice: one desk row per member, the words read from hub_notices, the
// same roads in the same order; its template is CCQUOTA_WX_TPL_NOTICE, its
// fields named by CCQUOTA_WX_TPL_NOTICE_FIELDS (noticeTplFields).

const (
	// notifyGather is how long an admin's new-request notice gathers.
	notifyGather = 10 * time.Minute
	// notifyRetries is how many times a failed notice is tried again.
	notifyRetries = 3
	// notifyBackoff is the first retry's wait; each next one doubles it.
	notifyBackoff = 15 * time.Second
	// notifyLease is how long a claimed notice is the claimer's.
	notifyLease = time.Minute
	// notifyTick is how often the desk looks for due notices.
	notifyTick = 5 * time.Second
	// notifyChat is how long after the last interaction WeChat still takes a
	// customer-service message.
	notifyChat = 48 * time.Hour
	// notifyActor is the audit trail's actor for a notice.
	notifyActor = "notify"
)

// WeChat's errcodes the desk acts on.
const (
	wxUnfollowed = 43004 // they no longer follow the account
	wxOutOfChat  = 45015 // a customer-service message past the 48-hour window
)

// The roads a notice went by (store.Notice.Channel).
const (
	viaTemplate  = "wechat-tpl"
	viaSubscribe = "wechat-subscribe"
	viaChat      = "wechat-kf"
	viaMail      = "email"
)

// Recipient is who a notice is for.
type Recipient struct {
	// Owner is a principal, or store.ApplicantReachOwner(kind, subject) for
	// someone not on the list: whose hub_reach rows say where.
	Owner string
	// Email is the address to mail, when the request named one.
	Email string
	// Prefer is the road the request chose (store.NotifyWeChat | NotifyEmail |
	// NotifyPage); "" = WeChat first.
	Prefer string
	// Lang is the language to say it in ("" = Chinese).
	Lang string
}

// Fields is what a notice is about.
type Fields struct {
	// Request is the access request.
	Request string
	// Person is the trial member who asked to 转正 (NotifyKindUpgrade).
	Person string
	// Code is the 试用二维码 that paused itself (NotifyKindQRBurst), At when.
	Code string
	At   time.Time
}

// Tell is 共同约定 9's Notify (the name is the svc alert seam's, server.go):
// it writes a notice of kind (store.NotifyKindReview | NotifyKindNewReq)
// for to and wakes the desk. A request's result is written once whoever calls
// it how often; an admin's notice gathers (notifyGather).
func (s *Server) Tell(ctx context.Context, to Recipient, kind string, f Fields) error {
	ref := f.Request
	switch kind {
	case store.NotifyKindUpgrade:
		ref = f.Person
	case store.NotifyKindQRBurst:
		ref = f.Code
	case store.NotifyKindLivePageEnd:
		ref = f.Person
	}
	if s.Store == nil || to.Owner == "" || ref == "" {
		return nil
	}
	now := time.Now()
	n := store.Notice{Kind: kind, Owner: to.Owner, Email: to.Email, Prefer: to.Prefer, Lang: to.Lang,
		Refs: []string{ref}}
	switch kind {
	case store.NotifyKindUpgrade:
		// one per (member, admin), ever: asking again, or after an admin
		// cleared the ask, pushes nothing more
		n.ID = "nt-upgrade-" + ref + "-" + to.Owner
		if err := s.Store.EnqueueNotice(n, now); err != nil {
			if isDupNotice(s, n.ID) {
				return nil
			}
			return err
		}
	case store.NotifyKindQRBurst:
		// one per (pause, admin): a code resumed and paused again says so again
		n.ID = "nt-qrburst-" + ref + "-" + strconv.FormatInt(f.At.Unix(), 10) + "-" + to.Owner
		if err := s.Store.EnqueueNotice(n, now); err != nil {
			if isDupNotice(s, n.ID) {
				return nil
			}
			return err
		}
	case store.NotifyKindLivePageEnd:
		// one per key taken back: a trial that came back and ended again says it again
		n.ID = "nt-livepage-end-" + ref + "-" + strconv.FormatInt(f.At.Unix(), 10)
		if err := s.Store.EnqueueNotice(n, now); err != nil {
			if isDupNotice(s, n.ID) {
				return nil
			}
			return err
		}
	case store.NotifyKindReview:
		n.ID = "nt-review-" + f.Request
		if err := s.Store.EnqueueNotice(n, now); err != nil {
			if isDupNotice(s, n.ID) {
				return nil
			}
			return err
		}
	case store.NotifyKindNewReq:
		tok, err := randomToken(9)
		if err != nil {
			return err
		}
		n.ID = "nt-" + tok
		if _, err := s.Store.GatherNotice(n, notifyGather, now); err != nil {
			return err
		}
	default:
		return fmt.Errorf("no notice of kind %q", kind)
	}
	s.notifyKick()
	return nil
}

// isDupNotice: id is written already (the insert lost to a retry).
func isDupNotice(s *Server, id string) bool {
	n, err := s.Store.Notice(id)
	return err == nil && n != nil
}

// notifyResult tells req's person how it was decided.
func (s *Server) notifyResult(req *store.AccessRequest) {
	lang, _ := s.Store.Requests().Lang(req.ID)
	to := Recipient{Owner: store.ApplicantReachOwner(req.Kind, req.Subject), Prefer: req.NotifyChannel, Lang: lang}
	if req.NotifyChannel == store.NotifyEmail {
		to.Email = req.NotifyAddr
	}
	if err := s.Tell(context.Background(), to, store.NotifyKindReview, Fields{Request: req.ID}); err != nil {
		log.Printf("notify %s: %v", req.ID, err)
	}
}

// notifyAdmins tells every admin a request came in.
func (s *Server) notifyAdmins(req *store.AccessRequest) {
	users, err := s.Store.HubUsers()
	if err != nil {
		log.Printf("notify admins of %s: %v", req.ID, err)
		return
	}
	set, _ := s.Store.FleetSettings()
	for _, u := range users {
		if u.Role != roleAdmin {
			continue
		}
		to := Recipient{Owner: u.PrincipalID, Lang: parseLang(set[langSettingKey(u.PrincipalID)])}
		if err := s.Tell(context.Background(), to, store.NotifyKindNewReq, Fields{Request: req.ID}); err != nil {
			log.Printf("notify %s of %s: %v", u.PrincipalID, req.ID, err)
		}
	}
}

// notifyUpgrade tells every admin that pid asked to 转正 (claude-fleet T805):
// tapping it opens 成员 on that person's drawer, where one button makes them a
// member.
func (s *Server) notifyUpgrade(pid string) {
	users, err := s.Store.HubUsers()
	if err != nil {
		log.Printf("notify admins of %s's 转正: %v", pid, err)
		return
	}
	set, _ := s.Store.FleetSettings()
	for _, u := range users {
		if u.Role != roleAdmin {
			continue
		}
		to := Recipient{Owner: u.PrincipalID, Lang: parseLang(set[langSettingKey(u.PrincipalID)])}
		if err := s.Tell(context.Background(), to, store.NotifyKindUpgrade, Fields{Person: pid}); err != nil {
			log.Printf("notify %s of %s's 转正: %v", u.PrincipalID, pid, err)
		}
	}
}

// The desk's wake-up, so a notice goes out now rather than at the next tick.
var notifyWakes sync.Map // *Server → chan struct{}

func (s *Server) notifyWake() chan struct{} {
	ch, _ := notifyWakes.LoadOrStore(s, make(chan struct{}, 1))
	return ch.(chan struct{})
}

func (s *Server) notifyKick() {
	select {
	case s.notifyWake() <- struct{}{}:
	default:
	}
}

// RunNotify is the notice desk: every notifyTick, and whenever a notice is
// written here, it sends what is due. No store: returns at once.
func (s *Server) RunNotify(ctx context.Context) {
	if s.Store == nil {
		return
	}
	t := time.NewTicker(notifyTick)
	defer t.Stop()
	wake := s.notifyWake()
	for {
		s.notifyPass(ctx, time.Now())
		select {
		case <-ctx.Done():
			return
		case <-t.C:
		case <-wake:
		}
	}
}

// notifyPass sends every notice due by now that it can claim.
func (s *Server) notifyPass(ctx context.Context, now time.Time) {
	ns, err := s.Store.ClaimNotices(now, notifyLease, 20)
	if err != nil {
		log.Printf("notify: %v", err)
		return
	}
	for _, n := range ns {
		s.deliverNotice(ctx, n, now)
	}
}

// noticeMsg is one notice in words.
type noticeMsg struct {
	Subject, Body string            // a mail
	Text          string            // a customer-service message
	Tpl           map[string]string // a template's values
	Link          string            // where tapping it lands ("" = nowhere)
}

// reachOf is where a notice can go.
type reachOf struct {
	OpenID   string
	Followed bool
	ChatAt   time.Time // their last interaction with the account (the openid's record)
	Email    string
	owner    string // the hub_reach row the openid is on
}

// deliverNotice sends one claimed notice, or puts it back for a retry, or
// gives it up: every outcome audited.
func (s *Server) deliverNotice(ctx context.Context, n store.Notice, now time.Time) {
	if n.Kind == "schedule_page" {
		s.schedulePageDelivery(ctx, n, now)
		return
	}
	if n.Kind == scheduleArtifactKind {
		s.scheduleArtifactDelivery(ctx, n, now)
		return
	}
	if n.Kind == schedulePausedKind {
		s.schedulePausedDelivery(ctx, n, now)
		return
	}
	about := n.Kind + " " + strings.Join(n.Refs, ",")
	finish := func(state, via, detail string) {
		if err := s.Store.FinishNotice(n.ID, state, via, now); err != nil {
			log.Printf("notify %s: %v", n.ID, err)
		}
		action := "notify.sent"
		if state == store.NoticeUndelivered {
			action = "notify.undelivered"
		}
		_ = s.Store.HubAudit(notifyActor, action, n.Owner, "ok", strings.TrimSpace(about+" · "+detail), now)
	}
	if n.Prefer == store.NotifyPage {
		finish(store.NoticeUndelivered, "", "asked for the page only")
		return
	}
	msg, ok, err := s.noticeMsg(n)
	if err != nil {
		s.retryNotice(n, now, about, []string{"the requests could not be read"})
		return
	}
	if !ok {
		finish(store.NoticeUndelivered, "", "nothing left to say")
		return
	}
	reach, err := s.noticeReach(n)
	if err != nil {
		s.retryNotice(n, now, about, []string{"where to reach them could not be read"})
		return
	}

	var tried []string
	down := false // a road that could not be reached: worth another try
	ctx = withOAScene(ctx, "notice."+n.Kind)
	if n.Kind == store.NotifyKindReview && n.Prefer != store.NotifyEmail && s.WxGW.ready() && s.WxGW.SubReview != "" && len(n.Refs) == 1 {
		openid, err := s.Store.ClaimRequestSubscribe(n.Refs[0], s.WxGW.SubReview)
		if err != nil {
			s.retryNotice(n, now, about, []string{"subscription could not be read"})
			return
		}
		if openid != "" {
			// phrase values must fit five characters even for an English page.
			result := "未通过"
			if msg.Tpl["thing5"] == "已通过" || msg.Tpl["thing5"] == "Approved" {
				result = "已通过"
			}
			data := map[string]string{"thing1": clipRunes(Brand+" 使用申请", 20), "phrase5": result,
				"time24": msg.Tpl["time6"], "character_string19": clipRunes(n.Refs[0], 32)}
			if err := s.WxGW.subscribeSend(ctx, openid, s.WxGW.SubReview, s.wechatNotice(msg.Link), data); err == nil {
				finish(store.NoticeSent, viaSubscribe, viaSubscribe)
				return
			} else {
				tried = append(tried, viaSubscribe+" "+wxWhy(wxCode(err)))
			}
		}
	}
	if n.Prefer != store.NotifyEmail && s.WxGW.ready() && reach.OpenID != "" && reach.Followed {
		chat := true
		if tpl := s.wxTemplate(n.Kind); tpl != "" {
			data := msg.Tpl
			if tpl == s.WxGW.TplNewReq {
				data = s.newReqTemplateFields(data)
			}
			err := s.WxGW.templateSend(ctx, reach.OpenID, tpl, s.wechatNotice(msg.Link), data)
			if err == nil {
				finish(store.NoticeSent, viaTemplate, viaTemplate)
				return
			}
			c := wxCode(err)
			tried = append(tried, viaTemplate+" "+wxWhy(c))
			switch c {
			case 0:
				down = true
			case wxUnfollowed:
				s.markUnfollowed(reach, now)
				chat = false
			}
		}
		if chat && now.Sub(reach.ChatAt) < notifyChat {
			err := s.WxGW.customSend(ctx, reach.OpenID, s.wechatNotice(msg.Text))
			if err == nil {
				finish(store.NoticeSent, viaChat, strings.Join(append(tried, viaChat), " → "))
				return
			}
			c := wxCode(err)
			tried = append(tried, viaChat+" "+wxWhy(c))
			switch c {
			case 0:
				down = true
			case wxUnfollowed:
				s.markUnfollowed(reach, now)
			}
		}
	}
	if reach.Email != "" && s.Email.ready() {
		if err := s.Email.send(ctx, reach.Email, msg.Subject, msg.Body); err == nil {
			finish(store.NoticeSent, viaMail, strings.Join(append(tried, viaMail), " → "))
			return
		}
		tried = append(tried, viaMail+" refused")
		down = true
	}
	if down && n.Attempts < notifyRetries {
		s.retryNotice(n, now, about, tried)
		return
	}
	if len(tried) == 0 {
		tried = []string{"no way to reach them"}
	}
	finish(store.NoticeUndelivered, "", strings.Join(tried, " → "))
}

// retryNotice puts n back, due after the next backoff, or gives it up after
// the last retry.
func (s *Server) retryNotice(n store.Notice, now time.Time, about string, tried []string) {
	why := strings.Join(tried, " → ")
	if n.Attempts >= notifyRetries {
		if err := s.Store.FinishNotice(n.ID, store.NoticeUndelivered, "", now); err != nil {
			log.Printf("notify %s: %v", n.ID, err)
		}
		_ = s.Store.HubAudit(notifyActor, "notify.undelivered", n.Owner, "ok", about+" · "+why+" · gave up", now)
		return
	}
	wait := notifyBackoff << n.Attempts
	if err := s.Store.RetryNotice(n.ID, n.Attempts+1, now.Add(wait)); err != nil {
		log.Printf("notify %s: %v", n.ID, err)
	}
	_ = s.Store.HubAudit(notifyActor, "notify.retry", n.Owner, "error",
		fmt.Sprintf("%s · %s · try %d again in %s", about, why, n.Attempts+2, wait), now)
}

// wxWhy says a WeChat failure for the audit: its errcode, never its words.
func wxWhy(code int) string {
	if code == 0 {
		return "unreachable"
	}
	return fmt.Sprintf("errcode %d", code)
}

func (s *Server) wxTemplate(kind string) string {
	switch kind {
	case store.NotifyKindNewReq, store.NotifyKindUpgrade, store.NotifyKindQRBurst, store.NotifyKindPoolReauth, store.NotifyKindPoolBack:
		return s.WxGW.TplNewReq
	case store.NotifyKindNotice, store.NotifyKindTrialPurge, "schedule_result", tmNoticeKind:
		return s.WxGW.TplNotice
	}
	return s.WxGW.TplReview
}

// markUnfollowed records that the openid's person left the account.
func (s *Server) markUnfollowed(r reachOf, now time.Time) {
	if r.owner == "" {
		return
	}
	if err := s.Store.SetHubReach(store.HubReach{Owner: r.owner, Channel: store.ReachWeChatMP, Addr: r.OpenID,
		Followed: false, UpdatedAt: r.ChatAt}); err != nil {
		log.Printf("notify: unfollowed: %v", err)
	}
}

// noticeReach is where n's owner can be reached: the newest openid of the
// owner (and, for an applicant, of the person their sign-in names now), the
// address the request named, else their email sign-in, else a mail on record.
func (s *Server) noticeReach(n store.Notice) (reachOf, error) {
	var r reachOf
	owners := []string{n.Owner}
	var signinMail string
	if rest, ok := strings.CutPrefix(n.Owner, "applicant:"); ok {
		kind, subject, _ := strings.Cut(rest, ":")
		if kind == store.IdentityEmail {
			signinMail = subject
		}
		pid, err := s.Store.IdentityPrincipal(kind, subject)
		if err != nil {
			return r, err
		}
		if pid != "" {
			owners = append(owners, pid)
		}
	} else {
		ids, err := s.Store.HubIdentities(n.Owner)
		if err != nil {
			return r, err
		}
		for _, id := range ids {
			if id.Kind == store.IdentityEmail {
				signinMail = id.Subject
				break
			}
		}
	}
	var onRecord string
	for _, o := range owners {
		rows, err := s.Store.HubReachOf(o)
		if err != nil {
			return r, err
		}
		for _, x := range rows {
			switch x.Channel {
			case store.ReachWeChatMP:
				if r.OpenID == "" || x.UpdatedAt.After(r.ChatAt) {
					r.OpenID, r.Followed, r.ChatAt, r.owner = x.Addr, x.Followed, x.UpdatedAt, o
				}
			case store.ReachEmail:
				if onRecord == "" {
					onRecord = x.Addr
				}
			}
		}
	}
	r.Email = firstSet(n.Email, signinMail, onRecord)
	return r, nil
}

func firstSet(v ...string) string {
	for _, s := range v {
		if s = strings.TrimSpace(s); s != "" {
			return s
		}
	}
	return ""
}

// noticeMsg puts n into words; false when there is nothing left to say (the
// request was withdrawn, every gathered one decided already).
func (s *Server) noticeMsg(n store.Notice) (noticeMsg, bool, error) {
	en := i18n.Normalize(n.Lang) == i18n.EN && strings.TrimSpace(n.Lang) != ""
	base := s.humanURL(nil)
	rq := s.Store.Requests()
	switch n.Kind {
	case tmNoticeKind:
		return s.tmNoticeMsg(n, en, base)
	case "schedule_result":
		if len(n.Refs) == 0 {
			return noticeMsg{}, false, nil
		}
		run, e := s.Store.ScheduleRun(n.Owner, n.Refs[0])
		if e != nil {
			return noticeMsg{}, false, e
		}
		row, e := s.Store.Schedule(n.Owner, run.ScheduleID)
		if e != nil {
			return noticeMsg{}, false, e
		}
		if row.Spec.Deleted || !row.Spec.Delivery.WeChat {
			return noticeMsg{}, false, nil
		}
		state := run.State
		if !en {
			switch state {
			case "succeeded":
				state = "已完成"
			case "failed":
				state = "运行失败"
			}
		}
		body := row.Spec.Name + " · " + state + "\n" + clipText(run.Summary, 180)
		if run.Error != "" {
			body = row.Spec.Name + " · " + state + "\n" + clipText(scheduleErrorWords(run.Error, en), 180)
		}
		link := base + "/app/schedules?id=" + row.Spec.ID
		if spent := budgetWords(run.Error); spent != "" && !en {
			// the trial or plan ran out while the run was going: the engine's
			// words for it are «Failed to authenticate», and the card said «运行失败»
			// — 35 people met that card by 2026-12-22 and 34 never ran again. It
			// says what happened and opens the page where it is put right.
			body = spent + "，任务已暂停 · " + row.Spec.Name + "\n" + clipText(scheduleErrorWords(run.Error, en), 180)
			link = base + tmPlanPage
		}
		var delivery map[string]any
		_ = json.Unmarshal(run.Delivery, &delivery)
		if page := asString(delivery["artifact_url"]); page != "" && run.State == "succeeded" {
			// the result page: the card's line is the result, its tap the page —
			// a Tokenman-opened space through /app/r/ (signed in silently in WeChat)
			link = page
			if strings.Contains(page, runtimeOpen) {
				link = base + resultPagePrefix + url.PathEscape(row.Spec.ID)
			}
			h := asString(delivery["brief"]) // the run's own line, when it gave one
			if h == "" {
				h = scheduleHeadline(run.Summary)
			}
			if h != "" {
				body = h + " · " + row.Spec.Name
			}
		}
		if words := s.trialEndingWords(n.Owner, time.Now()); words != "" && !en {
			// after the result: the card's 20-character line stays the result's,
			// the mail and the chat text carry this line too
			body += "\n（" + words + "）"
		}
		sn := &store.ServiceNotice{Body: body, Link: link, CreatedAt: time.Unix(run.Ended, 0)}
		fields := [][2]string{}
		if s.WxGW != nil {
			fields = s.noticeTplFields()
		}
		m := serviceNoticeMsg(sn, en, base, fields)
		for _, f := range fields { // the card's one line ends at a break, not mid-word
			if f[1] == "body" && strings.HasPrefix(f[0], "thing") {
				m.Tpl[f[0]] = clipAtBreak(oneLine(body), 20)
			}
		}
		return m, true, nil
	case store.NotifyKindReview:
		if len(n.Refs) == 0 {
			return noticeMsg{}, false, nil
		}
		req, err := rq.Get(n.Refs[0])
		if err != nil {
			return noticeMsg{}, false, err
		}
		if req == nil || (req.State != store.RequestApproved && req.State != store.RequestRejected) {
			return noticeMsg{}, false, nil
		}
		return reviewMsg(req, en, base), true, nil
	case store.NotifyKindNewReq:
		var waiting []store.AccessRequest
		for _, id := range n.Refs {
			req, err := rq.Get(id)
			if err != nil {
				return noticeMsg{}, false, err
			}
			if req != nil && req.State == store.RequestPending {
				waiting = append(waiting, *req)
			}
		}
		if len(waiting) == 0 {
			return noticeMsg{}, false, nil
		}
		return newReqMsg(waiting, en, base), true, nil
	case store.NotifyKindNotice:
		if len(n.Refs) == 0 {
			return noticeMsg{}, false, nil
		}
		sn, err := s.Store.ServiceNotice(n.Refs[0])
		if err != nil {
			return noticeMsg{}, false, err
		}
		if sn == nil {
			return noticeMsg{}, false, nil
		}
		return serviceNoticeMsg(sn, en, base, s.noticeTplFields()), true, nil
	case store.NotifyKindUpgrade:
		if len(n.Refs) == 0 {
			return noticeMsg{}, false, nil
		}
		pid := n.Refs[0]
		set, err := s.Store.FleetSettings()
		if err != nil {
			return noticeMsg{}, false, err
		}
		at := upgradeAskedOf(set, pid)
		if _, trial := memberLimitsOf(set, pid); !trial || at == nil {
			return noticeMsg{}, false, nil // made a member (or the ask cleared) already
		}
		users, err := s.Store.HubUsers()
		if err != nil {
			return noticeMsg{}, false, err
		}
		name := pid
		for _, u := range users {
			if u.PrincipalID == pid && strings.TrimSpace(u.Login) != "" {
				name = u.Login
			}
		}
		return upgradeMsg(pid, name, *at, en, base), true, nil
	case store.NotifyKindQRBurst:
		if len(n.Refs) == 0 {
			return noticeMsg{}, false, nil
		}
		code, err := s.Store.TrialCode(n.Refs[0])
		if err != nil {
			return noticeMsg{}, false, err
		}
		if code == nil || code.State != store.TrialCodePaused {
			return noticeMsg{}, false, nil // resumed already
		}
		return qrBurstMsg(code, en, base), true, nil
	case store.NotifyKindTrialPurge:
		return s.trialPurgeNoticeMsg(n, en, base)
	case store.NotifyKindPoolReauth, store.NotifyKindPoolBack:
		return s.poolReauthNoticeMsg(n, en, base)
	case store.NotifyKindLivePageEnd:
		if len(n.Refs) == 0 {
			return noticeMsg{}, false, nil
		}
		c, err := s.Store.PartnerCred(n.Refs[0], store.PartnerLivePage)
		if err != nil {
			return noticeMsg{}, false, err
		}
		if c == nil || c.RevokedAt.IsZero() || c.RevokeReason != livePageExpired {
			return noticeMsg{}, false, nil // a key given out again since
		}
		return livePageEndMsg(c.RevokedAt, en, base, s.tmTrialBuyLink() != ""), true, nil
	}
	return noticeMsg{}, false, errors.New("no notice of kind " + n.Kind)
}

// beijing is the time the notices say (the service account's people are in
// China); an English notice says so.
var beijing = time.FixedZone("UTC+8", 8*3600)

func noticeTime(t time.Time, en bool) string {
	s := t.In(beijing).Format("2006-01-02 15:04")
	if en {
		s += " (UTC+8)"
	}
	return s
}

// reviewMsg: a request's result.
func reviewMsg(req *store.AccessRequest, en bool, base string) noticeMsg {
	m := noticeMsg{}
	if base != "" {
		m.Link = base + ApplyPath
	}
	when := noticeTime(req.DecidedAt, en)
	ok := req.State == store.RequestApproved
	var head, content, advice, why string
	switch {
	case ok && en:
		head, content, advice = Brand+": your request is approved", Brand+": your request to use it is approved", "Open "+Brand+" and start"
	case ok:
		head, content, advice = Brand+"：申请已通过", Brand+"：你的使用申请已通过", "打开 "+Brand+" 开始使用"
	case en:
		head = Brand + ": your request was not approved"
		content = Brand + ": your request was not approved: " + req.Reason
		advice = "You may ask again now"
		if !req.CooldownUntil.IsZero() {
			advice = "You may ask again from " + req.CooldownUntil.In(beijing).Format("2006-01-02")
		}
	default:
		head = Brand + "：申请未通过"
		content = Brand + "：你的使用申请未通过：" + req.Reason
		advice = "现在就可以再申请"
		if !req.CooldownUntil.IsZero() {
			advice = req.CooldownUntil.In(beijing).Format("2006-01-02") + " 起可以再申请"
		}
	}
	m.Tpl = map[string]string{
		"thing3":             ternary(en, Brand+" access", Brand+" 使用申请"),
		"character_string14": wxAccount(req),
		"thing5":             ternary(ok, ternary(en, "Approved", "已通过"), ternary(en, "Not approved", "未通过")),
		"time6":              noticeTime(req.DecidedAt, false),
	}
	m.Subject = head
	var b strings.Builder
	if en {
		b.WriteString(content + "\n\nDecided: " + when + "\n" + advice + ".\n")
		if m.Link != "" {
			b.WriteString("\nYour request: " + m.Link + "\n")
		}
		why = "You got this mail because you asked to use " + Brand + " and chose to hear the result here."
	} else {
		b.WriteString(content + "\n\n审核时间：" + when + "\n" + advice + "。\n")
		if m.Link != "" {
			b.WriteString("\n你的申请：" + m.Link + "\n")
		}
		why = "你收到这封信，是因为你申请使用 " + Brand + " 时选了用这个邮箱接收结果。"
	}
	b.WriteString("\n" + why + "\n")
	m.Body = b.String()
	m.Text = content + "\n" + advice
	if m.Link != "" {
		m.Text += "\n" + m.Link
	}
	return m
}

// newReqMsg: requests waiting for an admin, oldest first.
func newReqMsg(waiting []store.AccessRequest, en bool, base string) noticeMsg {
	first := waiting[0]
	m := noticeMsg{}
	if base != "" {
		m.Link = base + AdminPrefix + "/requests/" + first.ID
	}
	name := clipRunes(oneLine(firstSet(first.Display, first.Kind)), 20)
	n := len(waiting)
	var head, content, advice string
	if en {
		head = fmt.Sprintf(Brand+": %d new request(s) to review", n)
		content = fmt.Sprintf(Brand+": %d new request(s) to review (%s", n, name)
		if n > 1 {
			content += " and others"
		}
		content += ")"
		advice = "Tap to review it"
	} else {
		head = fmt.Sprintf(Brand+"：%d 条新申请待审核", n)
		content = fmt.Sprintf(Brand+"：%d 条新申请待审核（%s", n, name)
		if n > 1 {
			content += " 等"
		}
		content += "）"
		advice = "点开直接审核"
	}
	who := name
	if n > 1 {
		who = clipRunes(oneLine(firstSet(first.Display, first.Kind)), 12) + ternary(en, fmt.Sprintf(" +%d", n-1), fmt.Sprintf(" 等 %d 人", n))
	}
	m.Tpl = map[string]string{
		"thing1":             Brand,
		"thing2":             clipRunes(who, 20),
		"time6":              noticeTime(first.CreatedAt, false),
		"character_string10": fmt.Sprint(n),
	}
	m.Subject = head
	var b strings.Builder
	for _, r := range waiting {
		b.WriteString("· " + firstSet(r.Display, r.Kind) + " — " + clipRunes(oneLine(r.Use), 80) + "\n")
	}
	if en {
		m.Body = content + "\n\n" + b.String()
		if m.Link != "" {
			m.Body += "\nReview: " + m.Link + "\n"
		}
		m.Body += "\nYou got this mail because you are an admin of " + Brand + " and someone asked to use it.\n"
	} else {
		m.Body = content + "\n\n" + b.String()
		if m.Link != "" {
			m.Body += "\n去审核：" + m.Link + "\n"
		}
		m.Body += "\n你收到这封信，是因为你是 " + Brand + " 的管理员，有人提交了使用申请。\n"
	}
	m.Text = content + "\n" + advice
	if m.Link != "" {
		m.Text += "\n" + m.Link
	}
	return m
}

// upgradeMsg: a trial member asked to 转正. The template is the new-request
// one (用户注册申请审核提醒): 平台名称 · 用户名称 · 申请时间 · 待审批数 1.
func upgradeMsg(pid, name string, at time.Time, en bool, base string) noticeMsg {
	m := noticeMsg{}
	if base != "" {
		m.Link = base + AdminPrefix + "/people/" + url.PathEscape(pid)
	}
	name = clipRunes(oneLine(name), 20)
	var head, advice string
	if en {
		head, advice = Brand+": "+name+" asks to become a member", "Tap to open them and make them a member"
	} else {
		head, advice = Brand+"："+name+" 申请转正", "点开直达成员页，一键转正"
	}
	m.Tpl = map[string]string{
		"thing1":             Brand,
		"thing2":             clipRunes(name+ternary(en, " · member", " · 转正"), 20),
		"time6":              noticeTime(at, false),
		"character_string10": "1",
	}
	m.Subject = head
	if en {
		m.Body = head + " (trial).\n\nAsked: " + noticeTime(at, true) + "\n"
		if m.Link != "" {
			m.Body += "\nOpen: " + m.Link + "\n"
		}
		m.Body += "\nYou got this mail because you are an admin of " + Brand + " and a trial member asked to become a member.\n"
	} else {
		m.Body = head + "（试用中）。\n\n申请时间：" + noticeTime(at, false) + "\n"
		if m.Link != "" {
			m.Body += "\n去处理：" + m.Link + "\n"
		}
		m.Body += "\n你收到这封信，是因为你是 " + Brand + " 的管理员，有试用成员申请转正。\n"
	}
	m.Text = head + "\n" + advice
	if m.Link != "" {
		m.Text += "\n" + m.Link
	}
	return m
}

// qrBurstMsg: a 试用二维码 paused itself on a burst of trials.
func qrBurstMsg(code *store.TrialCode, en bool, base string) noticeMsg {
	m := noticeMsg{}
	if base != "" {
		m.Link = base + AdminPrefix + "/trial-codes/" + url.PathEscape(code.ID)
	}
	ch := clipRunes(oneLine(code.Channel), 20)
	var head, advice string
	if en {
		head, advice = Brand+": trial code "+ch+" paused itself", "Too many trials too fast — check it, then resume or keep it stopped"
	} else {
		head, advice = Brand+"：试用码「"+ch+"」已自动暂停", "开通太快，像是有人在刷号——看看再决定恢复还是停用"
	}
	m.Tpl = map[string]string{
		"thing1":             Brand,
		"thing2":             clipRunes(ch+ternary(en, " · paused", " · 已暂停"), 20),
		"time6":              noticeTime(code.UpdatedAt, false),
		"character_string10": "1",
	}
	m.Subject = head
	m.Body = head + "\n\n" + burstWords(code.PausedWhy, en) + "\n"
	if m.Link != "" {
		m.Body += "\n" + ternary(en, "Open: ", "去处理：") + m.Link + "\n"
	}
	m.Text = head + "\n" + advice
	if m.Link != "" {
		m.Text += "\n" + m.Link
	}
	return m
}

// wxAccount is a request's 申请账号 as a template's character_string can
// carry it: the first of its mail address, its name, its id that is all
// letters, digits and symbols, at most 32.
func wxAccount(req *store.AccessRequest) string {
	var mail string
	switch {
	case strings.Contains(req.NotifyAddr, "@"):
		mail = req.NotifyAddr
	case req.Kind == store.IdentityEmail:
		mail = req.Subject
	}
	for _, c := range []string{mail, req.Display, req.ID} {
		if c = strings.TrimSpace(c); c != "" && wxCharString(c) {
			if len(c) > 32 {
				c = c[:32]
			}
			return c
		}
	}
	return "-"
}

// wxCharString: s is printable ASCII with no space — what a character_string takes.
func wxCharString(s string) bool {
	for _, r := range s {
		if r <= ' ' || r > '~' {
			return false
		}
	}
	return true
}

func ternary(c bool, a, b string) string {
	if c {
		return a
	}
	return b
}

// noticeTplDefault is the service notice template's fields when
// CCQUOTA_WX_TPL_NOTICE_FIELDS is unset.
const noticeTplDefault = "thing1=title,thing2=body,time3=time"

// noticeTplFields reads CCQUOTA_WX_TPL_NOTICE_FIELDS: "<field>=<what>" pairs,
// comma-separated, <what> one of title · body · time · link. A pair it cannot
// read is skipped; none read = the default.
func (s *Server) noticeTplFields() [][2]string {
	var out [][2]string
	for _, src := range []string{s.WxGW.TplNoticeFields, noticeTplDefault} {
		for _, pair := range strings.Split(src, ",") {
			k, v, ok := strings.Cut(strings.TrimSpace(pair), "=")
			k, v = strings.TrimSpace(k), strings.TrimSpace(v)
			switch {
			case !ok || k == "":
			case v == "title" || v == "body" || v == "time" || v == "link":
				out = append(out, [2]string{k, v})
			}
		}
		if len(out) > 0 {
			return out
		}
	}
	return out
}

// serviceNoticeMsg: an admin's service notice, as the admin wrote it.
func serviceNoticeMsg(sn *store.ServiceNotice, en bool, base string, fields [][2]string) noticeMsg {
	m := noticeMsg{Link: sn.Link}
	if m.Link == "" && base != "" {
		m.Link = base + "/app"
	}
	title := ternary(en, Brand+" service notice", Brand+" 服务通知")
	when := noticeTime(sn.CreatedAt, en)
	m.Subject = title + ternary(en, ": ", "：") + clipRunes(oneLine(sn.Body), 40)
	m.Tpl = map[string]string{}
	for _, f := range fields {
		var v string
		switch f[1] {
		case "title":
			v = title
		case "body":
			v = oneLine(sn.Body)
		case "time":
			v = noticeTime(sn.CreatedAt, false)
		case "link":
			v = m.Link
		}
		switch {
		case strings.HasPrefix(f[0], "thing"):
			v = clipRunes(v, 20)
		case strings.HasPrefix(f[0], "character_string"):
			if !wxCharString(v) {
				v = "-"
			} else if len(v) > 32 {
				v = v[:32]
			}
		}
		m.Tpl[f[0]] = v
	}
	var b strings.Builder
	b.WriteString(title + "\n\n" + sn.Body + "\n")
	if sn.Link != "" {
		b.WriteString("\n" + sn.Link + "\n")
	}
	if en {
		b.WriteString("\nSent: " + when + "\n")
		b.WriteString("\nYou got this mail because you are a member of " + Brand + "; it is a service notice about your account.\n")
	} else {
		b.WriteString("\n发送时间：" + when + "\n")
		b.WriteString("\n你收到这封信，是因为你是 " + Brand + " 的成员；这是和你的账号有关的服务通知。\n")
	}
	m.Body = b.String()
	m.Text = title + "\n" + sn.Body
	if sn.Link != "" {
		m.Text += "\n" + sn.Link
	}
	return m
}

func clipRunes(s string, n int) string {
	if utf8.RuneCountInString(s) <= n {
		return s
	}
	r := []rune(s)
	return string(r[:n-1]) + "…"
}

// clipAtBreak fits a line into n runes for a card: a line that is too long
// ends at its last natural break inside the limit (a clause mark, or the
// " · " before a task's name) instead of mid-word — 87% of the result lines
// of 2026-12-19..21 were over a card's 20 characters and were cut wherever the
// 20th fell. With no break in the second half of the limit it is clipRunes.
func clipAtBreak(s string, n int) string {
	r := []rune(s)
	if len(r) <= n {
		return s
	}
	for i := n; i >= n/2; i-- { // r[i] is the break; r[:i] is kept
		if strings.ContainsRune("，,；;。！!？?、：:·|/（(", r[i]) || r[i] == ' ' {
			if out := strings.TrimRight(string(r[:i]), " ·，,；;、：:|/"); utf8.RuneCountInString(out) >= n/2 {
				return out
			}
		}
	}
	return clipRunes(s, n)
}

var scheduleErrMinutes = regexp.MustCompile(`(\d+) min`)

// scheduleErrorWords says, in the notice's language, which limit ended a run
// (issue #5800). The node's runner (bin/fleet_schedule_run.py) writes the
// error; an English notice keeps it as written, a Chinese one gets the plain
// words for each limit, and anything else is shown as it came.
func scheduleErrorWords(err string, en bool) string {
	if en {
		return err
	}
	mins := ""
	if m := scheduleErrMinutes.FindStringSubmatch(err); m != nil {
		mins = m[1]
	}
	rest := func(prefix string) string {
		if i := strings.Index(err, " — "); i >= 0 && strings.HasPrefix(err, prefix) {
			return "：" + strings.TrimSpace(err[i+len(" — "):])
		}
		return ""
	}
	switch {
	case strings.Contains(err, PersonBudgetExceeded):
		return budgetRefusal(err)
	case strings.HasPrefix(err, "run ceiling reached") && mins != "":
		return "运行到上限 " + mins + " 分钟时仍在工作，已停止（上限由管理员设置）"
	case strings.HasPrefix(err, "idle limit reached") && mins != "":
		return "连续 " + mins + " 分钟没有进展，已停止"
	case strings.HasPrefix(err, "start queue limit reached") && mins != "":
		return "排队 " + mins + " 分钟仍没有空出会话位置，没能开始" + rest("start queue limit reached")
	case strings.HasPrefix(err, "session start refused"):
		return "会话没能开始" + rest("session start refused")
	case err == "task exceeded its one-hour limit":
		return "运行超过一小时，已停止"
	case err == "task needs your input":
		return "任务停下来等你回答"
	case err == "no final answer":
		return "会话结束了，但没有给出结论"
	}
	return err
}

// budgetRefusal is the hub's own refusal out of a run's error — the engine
// wraps it («engine_error: … Failed to authenticate. API Error: 403 <words>
// （person_budget_exceeded）») — or the error as it came.
func budgetRefusal(err string) string {
	if !strings.Contains(err, PersonBudgetExceeded) {
		return err
	}
	msg := err
	if i := strings.LastIndex(msg, " 403 "); i >= 0 {
		msg = msg[i+len(" 403 "):]
	}
	msg = strings.ReplaceAll(budgetCode.ReplaceAllString(msg, ""), PersonBudgetExceeded, "")
	if msg = strings.TrimSpace(msg); msg == "" {
		return err
	}
	return msg
}

var budgetCode = regexp.MustCompile(`[（(]` + PersonBudgetExceeded + `[^）)]*[）)]`)

// budgetWords is what ran out, in a few words for a card's line («试用额度已用完»),
// when a run's error is a trial or a plan used up; "" for any other error —
// a rolling window's limit too (已达个人额度：…后恢复), which comes back by itself.
func budgetWords(err string) string {
	if !strings.Contains(err, PersonBudgetExceeded) || !strings.Contains(err, "已用完") {
		return ""
	}
	head := budgetRefusal(err)
	if i := strings.IndexAny(head, "（：。(:"); i > 0 {
		head = head[:i]
	}
	head = strings.TrimSpace(strings.TrimPrefix(strings.TrimSpace(head), Brand))
	if n := utf8.RuneCountInString(head); n == 0 || n > 12 || strings.Contains(head, PersonBudgetExceeded) {
		return "额度已用完"
	}
	return head
}
