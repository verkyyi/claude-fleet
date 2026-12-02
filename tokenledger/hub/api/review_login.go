package api

import (
	"html/template"
	"log"
	"net/http"
	"strings"
	"sync"
	"time"

	"golang.org/x/crypto/bcrypt"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/i18n"
)

// The platform reviewers' way in: a marketplace (WorkBuddy) reviews a
// connector by signing in through its OAuth page, and its people cannot scan
// our WeChat code. ONE account, named by the deploy:
//
//	CCQUOTA_REVIEW_LOGIN_EMAIL          the account: an email way in, admitted as a
//	                                    mail sign-in would be — a listed person's,
//	                                    or a new person on the invite the browser
//	                                    carries (an ordinary person: its role,
//	                                    limits and grants are theirs)
//	CCQUOTA_REVIEW_LOGIN_PASSWORD_HASH  bcrypt of its password (Secret only;
//	                                    the password itself is never deployed)
//
//	GET  /auth/review   the form (user · password)
//	POST /auth/review   checked → that person's session, as a mail sign-in would
//
// Unset (either) ⇒ /auth/review answers 404 and /signin draws no link: byte
// for byte as before. Wrong tries are counted for the whole hub (one account,
// so per-address counting means nothing): reviewLoginMaxFails in
// reviewLoginWindow locks the form until the window passes. Every try is a
// hub_audit row.
type ReviewLogin struct {
	Email        string
	PasswordHash string

	mu    sync.Mutex
	fails []time.Time
}

const (
	ReviewLoginPath      = "/auth/review"
	reviewLoginMaxFails  = 10
	reviewLoginWindow    = 15 * time.Minute
	reviewLoginFormLimit = 4 << 10
)

// NewReviewLogin is the deploy's review account, or nil when it names none.
func NewReviewLogin(email, hash string) *ReviewLogin {
	email, hash = strings.TrimSpace(email), strings.TrimSpace(hash)
	if email == "" || hash == "" {
		return nil
	}
	if _, err := bcrypt.Cost([]byte(hash)); err != nil {
		log.Printf("WARN review sign-in: off — CCQUOTA_REVIEW_LOGIN_PASSWORD_HASH is not a bcrypt hash")
		return nil
	}
	return &ReviewLogin{Email: store.NormIdentitySubject(store.IdentityEmail, email), PasswordHash: hash}
}

func (x *ReviewLogin) ready() bool { return x != nil && x.Email != "" && x.PasswordHash != "" }

// locked reports whether too many wrong tries fell in the window.
func (x *ReviewLogin) locked(now time.Time) bool {
	x.mu.Lock()
	defer x.mu.Unlock()
	keep := x.fails[:0]
	for _, t := range x.fails {
		if now.Sub(t) < reviewLoginWindow {
			keep = append(keep, t)
		}
	}
	x.fails = keep
	return len(x.fails) >= reviewLoginMaxFails
}

func (x *ReviewLogin) fail(now time.Time) {
	x.mu.Lock()
	x.fails = append(x.fails, now)
	x.mu.Unlock()
}

// check: the pair is the account's. The hash is compared even for a wrong
// user, so the answer takes as long either way.
func (x *ReviewLogin) check(user, password string) bool {
	okPass := bcrypt.CompareHashAndPassword([]byte(x.PasswordHash), []byte(password)) == nil
	okUser := constantTimeEqual(store.NormIdentitySubject(store.IdentityEmail, strings.TrimSpace(user)), x.Email)
	return okUser && okPass
}

type reviewLoginPage struct {
	pageView
	Note string
}

func (s *Server) handleReviewLogin(w http.ResponseWriter, r *http.Request) {
	if !s.ReviewLogin.ready() {
		http.NotFound(w, r)
		return
	}
	loc := s.pageLocale(w, r)
	switch r.Method {
	case http.MethodGet, http.MethodHead:
		writeAuthPage(w, http.StatusOK, reviewLoginTmpl, loc, reviewLoginPage{pageView: newPageView(r, loc)})
		return
	case http.MethodPost:
	default:
		w.Header().Set("Allow", "GET, POST")
		httpError(w, http.StatusMethodNotAllowed, "GET or POST")
		return
	}
	now := time.Now().UTC()
	again := func(code int, key string) {
		writeAuthPage(w, code, reviewLoginTmpl, loc, reviewLoginPage{pageView: newPageView(r, loc), Note: pageT(loc, key)})
	}
	if s.ReviewLogin.locked(now) {
		_ = s.Store.HubAudit("review:?", "signin.review", s.ReviewLogin.Email, "refused", "locked: too many wrong tries", now)
		again(http.StatusTooManyRequests, "review.note.locked")
		return
	}
	r.Body = http.MaxBytesReader(w, r.Body, reviewLoginFormLimit)
	if err := r.ParseForm(); err != nil {
		again(http.StatusBadRequest, "review.note.wrong")
		return
	}
	if !s.ReviewLogin.check(r.PostForm.Get("user"), r.PostForm.Get("password")) {
		s.ReviewLogin.fail(now)
		_ = s.Store.HubAudit("review:?", "signin.review", s.ReviewLogin.Email, "refused", "wrong user or password", now)
		again(http.StatusUnauthorized, "review.note.wrong")
		return
	}
	// What the account opens is decided as for a mail sign-in (admitPerson):
	// the listed person who signs in with the address; else, on the invite
	// this browser carries, a new person. Never a trial, never an applicant.
	invite := s.takeInviteCookie(w, r)
	pid, role, refusal, err := s.admitPerson(store.IdentityEmail, s.ReviewLogin.Email, "", invite, now)
	if err != nil {
		log.Printf("review sign-in: %v", err)
		httpError(w, http.StatusInternalServerError, "could not read the people list")
		return
	}
	if role == "" {
		// Configured, but nobody listed carries the address and no invite came
		// with it: the operator's half is missing — say so plainly.
		_ = s.Store.HubAudit("review:?", "signin.review", s.ReviewLogin.Email, "refused", "not listed ("+refusal+")", now)
		again(http.StatusForbidden, "review.note.unlisted")
		return
	}
	_ = s.Store.HubAudit(pid, "signin.review", s.ReviewLogin.Email, "ok", "platform review account", now)
	s.signInAs(w, r, store.IdentityEmail, pid, "", role, now)
}

// reviewLoginLink is the link /signin carries when the account is configured.
const reviewLoginLink = `{{if .Review}}<p class="fine"><a id="reviewLogin" href="` + ReviewLoginPath + `">{{t "review.link"}}</a></p>{{end}}`

var reviewLoginTmpl = template.Must(template.New("review-login").Funcs(pageFuncs(i18n.EN)).Parse(authPageHead + `
<title>{{t "review.title"}}</title></head><body><div class="page">` + entryTop + `
<main class="col"><h1>{{t "review.h1"}}<span class="dot">.</span></h1>
<p class="lead">{{t "review.lead"}}</p>
{{if .Note}}<p class="alert" role="status">` + alertIcon + `<span>{{.Note}}</span></p>{{end}}
<form class="stack" method="post" action="` + ReviewLoginPath + `">
<label for="user">{{t "review.user"}}</label>
<input class="input" id="user" name="user" autocomplete="username" required autofocus>
<label for="password">{{t "review.password"}}</label>
<input class="input" type="password" id="password" name="password" autocomplete="current-password" required>
<button class="btn primary" type="submit">{{t "review.button"}}</button></form>
<p class="fine"><a href="/app/signin">{{t "review.back"}}</a></p>
</main></div></body></html>`))

func init() {
	for k, v := range map[string]i18n.Text{
		"review.link":     {i18n.EN: "Platform review account sign-in", i18n.ZhCN: "平台审核账号登录"},
		"review.title":    {i18n.EN: "Review account sign-in", i18n.ZhCN: "审核账号登录"},
		"review.h1":       {i18n.EN: "Review account", i18n.ZhCN: "审核账号登录"},
		"review.lead":     {i18n.EN: "For platform reviewers only. Everyone else signs in with WeChat.", i18n.ZhCN: "仅供平台审核人员使用。其他用户请用微信登录。"},
		"review.user":     {i18n.EN: "Account", i18n.ZhCN: "账号"},
		"review.password": {i18n.EN: "Password", i18n.ZhCN: "密码"},
		"review.button":   {i18n.EN: "Sign in", i18n.ZhCN: "登录"},
		"review.back":     {i18n.EN: "Back to the other ways in", i18n.ZhCN: "返回其他登录方式"},
		"review.note.wrong": {
			i18n.EN: "That account and password don't match.", i18n.ZhCN: "账号或密码不对。"},
		"review.note.locked": {
			i18n.EN: "Too many wrong tries. Try again in 15 minutes.", i18n.ZhCN: "错误次数太多，请 15 分钟后再试。"},
		"review.note.unlisted": {
			i18n.EN: "This review account is not set up on this hub yet. Contact us.", i18n.ZhCN: "本入口还没有开通这个审核账号，请联系我们。"},
	} {
		pageText[k] = v
	}
}
