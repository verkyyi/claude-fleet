package api

import (
	"context"
	"html"
	"html/template"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/shared/i18n"
)

// Which language a PAGE is drawn in (claude-fleet#2023).
//
// One rule:
//
//	?lang=zh|en in the link  >  the signed-in account's user.<id>.lang
//	                         >  the cf_lang cookie  >  fallbackLocale (中文 on
//	                            tokenman.io, else the browser's language)
//
// A link wins so a shared link opens in the language it was sent in. The
// account wins over the cookie so a choice made on one device follows the
// person to the next. The browser's language is only the first guess: any zh*
// is 中文, everything else English (i18n.FromAcceptLanguage).
//
// The server resolves it so a public page arrives already in its language,
// with <html lang> set — no English painted first and swapped after. The
// cookie is readable by script (not HttpOnly) on purpose: it is a display
// preference, and the app's own pickLocale reads it to agree with the server.
const (
	langCookie    = "cf_lang"
	langCookieAge = 365 * 24 * 3600
)

// langSettingKey is the account setting that carries a person's choice, in
// the hub's settings table (EPIC #1982 C4's user.<id>.* family): a GitHub
// person's bare GitHub ID, as it always was; anyone else's principal
// (claude-fleet#3603).
func langSettingKey(pid string) string {
	if id, ok := githubIDOf(pid); ok {
		return "user." + strconv.FormatInt(id, 10) + ".lang"
	}
	return "user." + pid + ".lang"
}

// parseLang reads a ?lang= or cookie value: zh / zh-CN / en and friends.
// Anything this build has no dictionary for is "" — not a choice.
func parseLang(v string) string {
	v = strings.TrimSpace(v)
	if v == "" {
		return ""
	}
	got := i18n.Normalize(v)
	if got == i18n.EN {
		if p, _, _ := strings.Cut(strings.ToLower(v), "-"); p != "en" {
			return ""
		}
	}
	return got
}

// pageLocale resolves r's language and keeps the two remembered copies in
// step: a ?lang= choice is written to the cookie and, for a signed-in GitHub
// person, to their account; an account choice that differs from this
// browser's cookie refreshes the cookie, so the app's script reads the same
// answer on a new device.
func (s *Server) pageLocale(w http.ResponseWriter, r *http.Request) string {
	if loc, ok := r.Context().Value(pageLangKey{}).(string); ok {
		return loc // withPageLang already settled it, cookie and all
	}
	var account string
	var pid string
	var signedIn bool
	if s.signinOn() && s.Store != nil {
		if _, p, ok := s.personSession(r); ok {
			pid, signedIn = p, true
			if set, err := s.Store.FleetSettings(); err == nil {
				account = parseLang(set[langSettingKey(pid)])
			}
		}
	}
	var cookie string
	if c, err := r.Cookie(langCookie); err == nil {
		cookie = parseLang(c.Value)
	}

	if q := parseLang(r.URL.Query().Get("lang")); q != "" {
		if signedIn && q != account {
			// Through the settings store, so the change is audited like
			// every other setting (claude-fleet#1986).
			_, _ = s.putHubSetting(pid, langSettingKey(pid), q, time.Now())
		}
		if q != cookie {
			setLangCookie(w, r, q)
		}
		return q
	}
	if account != "" {
		if account != cookie {
			setLangCookie(w, r, account)
		}
		return account
	}
	if cookie != "" {
		return cookie
	}
	loc := s.fallbackLocale(r)
	if w != nil && s.zhFirst(r) {
		// remembered, so the app's script (which reads cf_lang, else the
		// browser's language) draws the page in the language chosen here
		setLangCookie(w, r, loc)
	}
	return loc
}

// zhFirst: r is for tokenman.io — the portal, or the sandbox edition it shows.
func (s *Server) zhFirst(r *http.Request) bool { return s.portalHost(r) || s.siteSandbox(r) }

// fallbackLocale is a page's language when nothing chose one: no ?lang=, no
// account setting, no cf_lang cookie. tokenman.io (the portal, and the sandbox
// edition it shows) is Chinese first — English is one click away on every page
// and at /en/ — whatever the browser says (2026-12-02, the owner). Any other
// hub keeps the browser's first guess.
func (s *Server) fallbackLocale(r *http.Request) string {
	if s.zhFirst(r) {
		return i18n.ZhCN
	}
	return i18n.FromAcceptLanguage(r.Header.Get("Accept-Language"))
}

type pageLangKey struct{}

func setLangCookie(w http.ResponseWriter, r *http.Request, loc string) {
	http.SetCookie(w, &http.Cookie{
		Name: langCookie, Value: loc, Path: "/", MaxAge: langCookieAge,
		SameSite: http.SameSiteLaxMode, Secure: isHTTPS(r),
	})
}

// withPageLang settles the language for every page under "/" — the front
// page and the app's own .html — before the page is served, so a ?lang= link
// into the app is remembered and a signed-in person's choice reaches this
// browser's cookie. Assets (.js, .css, …) pass untouched.
func (s *Server) withPageLang(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodGet || r.Method == http.MethodHead {
			p := r.URL.Path
			if base := p[strings.LastIndexByte(p, '/')+1:]; !strings.Contains(base, ".") || strings.HasSuffix(base, ".html") {
				loc := s.pageLocale(w, r)
				r = r.WithContext(context.WithValue(r.Context(), pageLangKey{}, loc))
			}
		}
		next.ServeHTTP(w, r)
	})
}

// langHref is r's own URL with lang set: the switch keeps every other query
// parameter (a /fleet/login?code=…, a /signin?e=…) where it was.
func langHref(r *http.Request, loc string) string {
	q := url.Values{}
	if r != nil {
		for k, v := range r.URL.Query() {
			q[k] = v
		}
	}
	q.Set("lang", langParam(loc))
	return "?" + q.Encode()
}

// langParam is the short form a link carries: zh or en.
func langParam(loc string) string {
	if loc == i18n.ZhCN {
		return "zh"
	}
	return "en"
}

// pageView is what every public page's template gets besides its own data.
type pageView struct {
	Lang   string // en | zh-CN, for <html lang>
	ZhHref string // this page in 中文
	EnHref string // this page in English
	IsZh   bool
}

func newPageView(r *http.Request, loc string) pageView {
	return pageView{Lang: loc, IsZh: loc == i18n.ZhCN, ZhHref: langHref(r, i18n.ZhCN), EnHref: langHref(r, i18n.EN)}
}

// pageFuncs gives a page template its t (plain text, escaped by the
// template) and tb (a sentence with one bolded, escaped value in it).
func pageFuncs(loc string) template.FuncMap {
	return template.FuncMap{
		"t": func(key string) string { return pageT(loc, key) },
		"tb": func(key, v string) template.HTML {
			return template.HTML(i18n.Interpolate(html.EscapeString(pageT(loc, key)),
				map[string]string{"v": "<b>" + html.EscapeString(v) + "</b>"}))
		},
	}
}

// pageT is one public-page string in loc. A key with no text at all renders
// as itself — visibly a bug, never a blank (pagelang_test.go keeps every key
// in both languages).
func pageT(loc, key string) string {
	txt, ok := pageText[key]
	if !ok {
		return key
	}
	return i18n.Interpolate(txt.In(loc), brandArgs)
}

// brandArgs fills {brand} in every page text (brand.go); any other placeholder
// stands for its caller to fill.
var brandArgs = map[string]string{"brand": Brand}

// langSwitch is the 中文 / EN pair on the public pages' top bar (styled by
// entryCSS). Plain links: the server does the remembering, so it works with
// no script at all.
const langSwitch = `<span class="langsw" role="group" aria-label="{{t "lang.label"}}"><a href="{{.ZhHref}}" lang="zh-CN" hreflang="zh-CN"{{if .IsZh}} aria-current="true"{{end}}>中文</a><a href="{{.EnHref}}" lang="en" hreflang="en"{{if not .IsZh}} aria-current="true"{{end}}>EN</a></span>`

// zhTypeCSS sets Chinese as Chinese: the system's Chinese faces (no web font —
// a Chinese one is megabytes), no letter-spacing or case change on labels,
// and a taller line for body text.
const zhTypeCSS = `:lang(zh){--f-ui:-apple-system,"PingFang SC","Hiragino Sans GB","Noto Sans SC","Microsoft YaHei",system-ui,sans-serif;--f-display:-apple-system,"PingFang SC","Hiragino Sans GB","Noto Sans SC","Microsoft YaHei",system-ui,sans-serif}
html:lang(zh) body{line-height:1.75}
:lang(zh) h1,:lang(zh) h2,:lang(zh) h3{line-height:1.25;letter-spacing:0}
:lang(zh) .eyebrow{letter-spacing:0;text-transform:none}
`
