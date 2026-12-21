package api

import (
	"context"
	"html/template"
	"net/http"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/authz"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// Who is behind a request, for the page header (claude-fleet#1467).
//
// Every human page on this hub — the dashboard, 连接, 我的会话, 机器节点,
// 凭据发放 — carries the same header: the signed-in person and a way out.
// The console draws it on every page from ONE answer, /v1/me: the
// door the gate let this request through, and the person when the door names
// one. "Who am I" is a fact the gate records as it admits the request, never
// something a page infers from which of its fetches happened to succeed.
//
// The shape: the name top-right with how they got in under it, a popover with
// the account, and 退出 as a plain same-origin form POST to /logout that
// clears this site's own cookie.

// The doors, as viewerOnly records them.
const (
	doorOpen   = "open"   // --no-auth: no viewer token at all
	doorToken  = "token"  // the viewer token, as a bearer or its cookie
	doorGitHub = "github" // a person's sign-in on the list (claude-fleet#1984; any way since #3603)
)

// viewerCookie is where viewerOnly parks the viewer token once a browser
// has presented it as ?token= (30 days). Hub-minted, like the session cookie,
// and cleared with it by /logout.
const viewerCookie = "ccquota_token"

type doorKey struct{}
type sessionKey struct{}

func withDoor(ctx context.Context, door string) context.Context {
	return context.WithValue(ctx, doorKey{}, door)
}

func doorOf(ctx context.Context) string {
	d, _ := ctx.Value(doorKey{}).(string)
	return d
}

func withSession(ctx context.Context, sess *authz.Session) context.Context {
	return context.WithValue(ctx, sessionKey{}, sess)
}

func sessionOf(ctx context.Context) *authz.Session {
	s, _ := ctx.Value(sessionKey{}).(*authz.Session)
	return s
}

// Me is the body of /v1/me.
type Me struct {
	Studio bool `json:"studio,omitempty"`
	// Materials says the 物料台 is open to this person (materials.go):
	// a member of fleet.materials.org, signed in as themselves.
	Materials bool `json:"materials,omitempty"`
	// Via is the door: open | token | how a person signed in (github,
	// email, wechat — store.IdentityKinds).
	Via string `json:"via"`
	// Role is roleOf: admin | user | operator (claude-fleet#1984).
	Role string `json:"role,omitempty"`
	// Person is the signed-in person's principal (gh:<id> or p:<uuid>).
	Person string `json:"person,omitempty"`
	// Name is the person's GitHub username.
	Name string `json:"name,omitempty"`
	// Login is, for a GitHub person, the machine login the hub knows as
	// theirs: the os_user a user's rows are cut to (claude-fleet#1985).
	// Empty when none is set.
	Login string `json:"login,omitempty"`
	// Logins is who the person is on the machines (claude-fleet#2514): every
	// (machine, login) pair the hub holds as theirs — what their rows are cut
	// to. A login name alone is not them; the same name on another machine is
	// someone else. Absent for the operator's doors and a hub without the
	// fleet module.
	Logins []store.LoginPair `json:"logins,omitempty"`
	// Pages is what the menu shows this role (claude-fleet#1985): a user's
	// overview, sessions, devices, config; an admin's every page.
	Pages []string `json:"pages"`
	// Entry says the direct door's keys page (/fleet/keys, claude-fleet#3069)
	// is there: fleet.entry is on. The overview links it only then.
	Entry bool `json:"entry,omitempty"`
	// Reach says whether the notices can find the person (claude-fleet#4057):
	// present only for a person while the service account's road is on.
	Reach *MeReach `json:"reach,omitempty"`
	// CanLogout says a cookie THIS hub minted is behind the request, so
	// POST /logout has something to clear. A bearer header has none.
	CanLogout bool `json:"can_logout"`
	// ViewAs says an admin is looking through this person's eyes, read-only
	// (claude-fleet#3944): the page draws its 只读预览 bar off it.
	ViewAs *MeViewAs `json:"view_as,omitempty"`
	// ReadOnly says the request rides a read-only console ticket (task
	// T844): a session the person's own acceptance session asked the hub for.
	ReadOnly bool `json:"read_only,omitempty"`
}

// MeViewAs is /v1/me's view_as: whom the page shows, and who is looking.
type MeViewAs struct {
	Person string `json:"person"`
	Name   string `json:"name"`
	By     string `json:"by"`
}

// handleMe answers who the gate admitted. Mounted unconditionally, inside
// viewerOnly: the header is on the dashboard of a hub without the fleet
// module too, so this cannot live under /v1/fleet/.
func (s *Server) handleMe(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		w.Header().Set("Allow", "GET")
		httpError(w, http.StatusMethodNotAllowed, "GET only")
		return
	}
	out := Me{Studio: s.studioAllowed(r), Materials: s.materialsAllowed(r), Via: doorOf(r.Context()), Role: roleOf(r.Context())}
	out.Pages = pagesFor(out.Role)
	if s.Fleet && !memberRole(out.Role) && out.Role != "" {
		// 发布列车 (claude-fleet#3870): the release ledger is the fleet module's.
		out.Pages = append(out.Pages, trainsPageID)
	}
	out.Entry = s.entryOn()
	if pid := principalOf(r.Context()); pid != "" {
		login, err := s.machineLoginOf(pid)
		if err != nil {
			httpError(w, http.StatusInternalServerError, err.Error())
			return
		}
		out.Login = login
		if out.Logins, err = s.loginPairsOf(pid); err != nil {
			httpError(w, http.StatusInternalServerError, err.Error())
			return
		}
		if out.Reach, err = s.meReach(pid); err != nil {
			httpError(w, http.StatusInternalServerError, err.Error())
			return
		}
	}
	switch out.Via {
	case doorGitHub:
		// The person's principal, the name they signed in under, and the
		// way they signed in (claude-fleet#3603): github for a GitHub
		// sign-in, as it always said.
		sess := sessionOf(r.Context())
		out.Person, out.Name, out.CanLogout = sess.Principal(), sess.Name, true
		out.Via = sess.Sub
		if sess.RO {
			// a read-only console ticket (task T844): nothing to sign out of
			out.ReadOnly, out.CanLogout = true, false
		}
	case doorToken:
		_, err := r.Cookie(viewerCookie)
		out.CanLogout = err == nil
	}
	if v := viewAsOf(r.Context()); v != nil {
		out.ViewAs, out.CanLogout = &MeViewAs{Person: v.Person, Name: v.Name, By: v.AdminName}, false
	}
	w.Header().Set("Cache-Control", "no-store")
	writeJSON(w, http.StatusOK, out)
}

// handleLogout is the way out.
//
// POST clears every cookie this hub minted — the GitHub session, the parked
// viewer token, a pending `fleet login` code — and sends the browser to the
// signed-out page. It is mounted OUTSIDE viewerOnly on purpose: a browser
// whose session has already expired must still be able to drop it, and the
// gate would otherwise bounce a signed-out browser straight back to /signin.
// Same-origin only: SameSite=Lax already keeps the cookies off a cross-site
// POST, and the Origin check is the second lock, so no page elsewhere can
// sign someone out.
//
// This hub's OWN cookies, and nothing beyond them: GitHub's own session is
// not this host's to end, so 重新登录 may come straight back through it.
//
// GET is the signed-out page. Neither method takes a destination — no `rd`,
// `next` or `return` — so there is no open redirect: the one link out is the
// gate (/signin), or "/" when GitHub sign-in is not wired up.
func (s *Server) handleLogout(w http.ResponseWriter, r *http.Request) {
	switch r.Method {
	case http.MethodPost:
		if !sameOrigin(r) {
			httpError(w, http.StatusForbidden, "cross-origin form")
			return
		}
		if err := s.logoutAttachments(r); err != nil {
			httpError(w, http.StatusServiceUnavailable, "could not close browser attachments; retry sign-out")
			return
		}
		if err := s.revokeSession(r); err != nil {
			httpError(w, http.StatusServiceUnavailable, "could not end this sign-in; retry sign-out")
			return
		}
		for _, name := range []string{authz.CookieName, viewerCookie, loginCookie} {
			http.SetCookie(w, &http.Cookie{
				Name: name, Value: "", Path: "/", MaxAge: -1,
				HttpOnly: true, SameSite: http.SameSiteLaxMode, Secure: isHTTPS(r),
			})
		}
		w.Header().Set("Cache-Control", "no-store")
		http.Redirect(w, r, s.logoutTo(r), http.StatusSeeOther)
	case http.MethodGet:
		page := logoutPage{Again: AppPrefix}
		if s.signinOn() {
			page.Again, page.GitHub = appURL("/signin"), s.GitHub.ready()
		}
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		w.Header().Set("Cache-Control", "no-store")
		w.Header().Set("X-Frame-Options", "DENY")
		_ = logoutTmpl.Execute(w, page)
	default:
		w.Header().Set("Allow", "GET, POST")
		httpError(w, http.StatusMethodNotAllowed, "GET or POST")
	}
}

// revokeSession ends the sign-in the request's cookie carries on the hub's
// side too (task J091): clearing the cookie alone left the value — a copy of
// it — good until its exp. A value with a Sid revokes that browser's sign-in
// (its renewals too) and no other; one from before Sid moves the person's
// cut-off instead, which ends every older value of theirs. No session: nothing.
func (s *Server) revokeSession(r *http.Request) error {
	sess, pid, ok := s.personSession(r)
	if !ok || s.Store == nil {
		return nil
	}
	now := time.Now()
	if sess.Sid != "" {
		return s.Store.RevokeSession(sess.Sid, pid, revokeUntil(sess, now, s.sessionTTL()), now)
	}
	return s.Store.CutSessions(pid, pid, now)
}

// revokeUntil is how long a sign-in's revocation is kept: past the latest exp
// any value of it can carry — a sliding renewal re-signs for a whole ttl from
// the moment it is made, so a copy renewed up to now lapses by now+ttl, never
// just by the presented value's exp.
func revokeUntil(sess *authz.Session, now time.Time, ttl time.Duration) time.Time {
	until := now.Add(ttl)
	if exp := time.Unix(sess.Exp, 0); exp.After(until) {
		until = exp
	}
	return until
}

// logoutTo is where a signed-out browser goes: the signed-out page, or — when
// the form says to=site / site-en and this hub serves the public site — back to
// the site's front page in that language (claude-fleet#3798). A fixed word,
// never an address, so it is no open redirect.
func (s *Server) logoutTo(r *http.Request) string {
	if s.siteServed(r) {
		switch r.PostFormValue("to") {
		case "site":
			return "/"
		case "site-en":
			return "/en/"
		}
	}
	return appURL("/logout")
}

type logoutPage struct {
	// Again is where 重新登录 goes: /signin, or "/" without GitHub sign-in.
	Again  string
	GitHub bool
}

var logoutTmpl = template.Must(template.New("logout").Parse(`<!doctype html>
<html lang="zh-CN"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<meta name="robots" content="noindex, nofollow">
<title>已退出登录</title>
<link rel="icon" href="/favicon.ico?v=` + AppIconV + `" sizes="32x32">
<link rel="icon" href="/favicon.svg?v=` + AppIconV + `" type="image/svg+xml">
<link rel="apple-touch-icon" href="/apple-touch-icon.png?v=` + AppIconV + `">
<style>
:root{--bg:#f9f9f7;--fg:#0b0b0b;--mut:#85847e;--card:#fcfcfb;--line:#e3e2dd;--btn:#2a78d6}
@media (prefers-color-scheme:dark){:root{--bg:#0d0d0d;--fg:#fff;--mut:#8b8a81;--card:#1a1a19;--line:#2f2f2c;--btn:#3987e5}}
body{background:var(--bg);color:var(--fg);font:15px/1.6 ui-sans-serif,-apple-system,"PingFang SC",system-ui,sans-serif;margin:0;padding:48px 16px}
main{max-width:420px;margin:0 auto;background:var(--card);border:1px solid var(--line);border-radius:12px;padding:24px}
h1{font-size:20px;margin:0 0 10px}
p{margin:0 0 10px}.mut{color:var(--mut);font-size:13px}
.btn{display:inline-block;margin-top:14px;padding:9px 18px;border-radius:8px;background:var(--btn);color:#fff;text-decoration:none;font-weight:600}
</style></head><body><main>
<h1>已退出登录</h1>
<p>这个入口自己的登录状态已经清除。</p>
{{if .GitHub}}<p class="mut">GitHub 那边的登录仍然有效：点「重新登录」用同一个 GitHub 账号再进来。</p>
{{else}}<p class="mut">这台入口没有接 GitHub 登录；带上查看令牌重新打开即可。</p>{{end}}
<a class="btn" href="{{.Again}}">重新登录</a>
</main></body></html>`))
