package api

import (
	"net/http"
	"net/url"
	"strings"
	"testing"
	"testing/fstest"
	"time"

	"golang.org/x/crypto/bcrypt"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

func reviewHash(t *testing.T, pw string) string {
	t.Helper()
	h, err := bcrypt.GenerateFromPassword([]byte(pw), bcrypt.MinCost)
	if err != nil {
		t.Fatal(err)
	}
	return string(h)
}

// The platform review account: off ⇒ nothing; on ⇒ a link on /signin, a form,
// the listed person's session on the right pair, back where the browser was.
func TestReviewLogin(t *testing.T) {
	h := newWaysHarness(t)
	h.srv.ConsoleFS = fstest.MapFS{"app/index.html": {Data: []byte("APP-ENTRY")}}
	b := newBrowser(t, "")

	// Off: 404, and /signin names no such way.
	if resp, _ := b.do(http.MethodGet, h.http.URL+ReviewLoginPath, nil); resp.StatusCode != http.StatusNotFound {
		t.Fatalf("off: GET %s = %d; want 404", ReviewLoginPath, resp.StatusCode)
	}
	if _, body := b.do(http.MethodGet, h.http.URL+"/app/signin", nil); strings.Contains(body, "reviewLogin") {
		t.Fatalf("off: /signin carries the review link")
	}

	h.srv.ReviewLogin = NewReviewLogin("Review@Example.com", reviewHash(t, "s3cret-pass"))
	if _, body := b.do(http.MethodGet, h.http.URL+"/app/signin", nil); !strings.Contains(body, `id="reviewLogin"`) {
		t.Fatalf("on: /signin lacks the review link: %s", body)
	}
	if resp, body := b.do(http.MethodGet, h.http.URL+ReviewLoginPath, nil); resp.StatusCode != http.StatusOK ||
		!strings.Contains(body, `name="user"`) || !strings.Contains(body, `name="password"`) {
		t.Fatalf("on: GET %s = %d %q", ReviewLoginPath, resp.StatusCode, body)
	}

	// Configured but nobody listed carries the address, no invite: refused, nobody made.
	form := url.Values{"user": {"review@example.com"}, "password": {"s3cret-pass"}}
	if resp, _ := b.do(http.MethodPost, h.http.URL+ReviewLoginPath, form); resp.StatusCode != http.StatusForbidden {
		t.Fatalf("unlisted: %d; want 403", resp.StatusCode)
	}

	pid, _ := newPersonPrincipal()
	_ = h.srv.Store.UpsertHubUser(store.HubUser{PrincipalID: pid, Login: "workbuddy-review", Role: store.RoleUser, AddedBy: "test", AddedAt: time.Now()})
	_ = h.srv.Store.AddHubIdentity(store.HubIdentity{Kind: store.IdentityEmail, Subject: "review@example.com", PrincipalID: pid, VerifiedAt: time.Now()})

	// Wrong password, wrong user: 401, no cookie.
	for _, f := range []url.Values{
		{"user": {"review@example.com"}, "password": {"nope"}},
		{"user": {"other@example.com"}, "password": {"s3cret-pass"}},
	} {
		resp, _ := b.do(http.MethodPost, h.http.URL+ReviewLoginPath, f)
		if resp.StatusCode != http.StatusUnauthorized {
			t.Fatalf("wrong pair %v: %d; want 401", f, resp.StatusCode)
		}
		if me, _ := b.session(h); me != "" {
			t.Fatalf("wrong pair %v signed in as %s", f, me)
		}
	}

	// The right pair, from a browser that asked for a session page first:
	// that person's session, back on that page.
	b.do(http.MethodGet, h.http.URL+"/app/s/K3F9", nil)
	resp, _ := b.do(http.MethodPost, h.http.URL+ReviewLoginPath, url.Values{"user": {" REVIEW@example.com "}, "password": {"s3cret-pass"}})
	if resp.StatusCode != http.StatusFound || resp.Header.Get("Location") != "/app/s/K3F9" {
		t.Fatalf("right pair: %d → %q; want 302 /app/s/K3F9", resp.StatusCode, resp.Header.Get("Location"))
	}
	if me, _ := b.session(h); me != pid {
		t.Fatalf("signed in as %q; want %s", me, pid)
	}
}

// Ten wrong tries lock the form for everyone, the right pair included.
func TestReviewLoginLocks(t *testing.T) {
	h := newWaysHarness(t)
	h.srv.ReviewLogin = NewReviewLogin("review@example.com", reviewHash(t, "s3cret-pass"))
	pid, _ := newPersonPrincipal()
	_ = h.srv.Store.UpsertHubUser(store.HubUser{PrincipalID: pid, Login: "workbuddy-review", Role: store.RoleUser, AddedBy: "test", AddedAt: time.Now()})
	_ = h.srv.Store.AddHubIdentity(store.HubIdentity{Kind: store.IdentityEmail, Subject: "review@example.com", PrincipalID: pid, VerifiedAt: time.Now()})
	b := newBrowser(t, "")
	for i := 0; i < reviewLoginMaxFails; i++ {
		b.do(http.MethodPost, h.http.URL+ReviewLoginPath, url.Values{"user": {"review@example.com"}, "password": {"x"}})
	}
	resp, _ := b.do(http.MethodPost, h.http.URL+ReviewLoginPath, url.Values{"user": {"review@example.com"}, "password": {"s3cret-pass"}})
	if resp.StatusCode != http.StatusTooManyRequests {
		t.Fatalf("after %d wrong tries: %d; want 429", reviewLoginMaxFails, resp.StatusCode)
	}
}

// A deploy whose hash is not bcrypt turns the way off rather than on.
func TestReviewLoginBadHashIsOff(t *testing.T) {
	if NewReviewLogin("review@example.com", "plaintext") != nil || NewReviewLogin("", "x") != nil {
		t.Fatal("a missing or non-bcrypt hash must leave the way off")
	}
}

// With no listed person behind the address, an invite the browser carries
// lets the review account in as a new person, spending the invite — the
// operator's way to set the account up.
func TestReviewLoginAdmitsOnInvite(t *testing.T) {
	h := inviteHarness(t)
	h.srv.ReviewLogin = NewReviewLogin("review@example.com", reviewHash(t, "s3cret-pass"))
	inv := h.mintInvite(t, "")
	post := func(withInvite bool) *http.Response {
		req, _ := http.NewRequest(http.MethodPost, h.http.URL+ReviewLoginPath,
			strings.NewReader(url.Values{"user": {"review@example.com"}, "password": {"s3cret-pass"}}.Encode()))
		req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
		req.Header.Set("Accept", "text/html")
		if withInvite {
			req.AddCookie(inviteCookieOf(inv.Code))
		}
		resp, err := (&http.Client{CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}).Do(req)
		if err != nil {
			t.Fatal(err)
		}
		resp.Body.Close()
		return resp
	}
	if resp := post(false); resp.StatusCode != http.StatusForbidden {
		t.Fatalf("no invite: %d; want 403", resp.StatusCode)
	}
	if resp := post(true); resp.StatusCode != http.StatusFound {
		t.Fatalf("with invite: %d; want 302", resp.StatusCode)
	}
	pid, err := h.srv.Store.IdentityPrincipal(store.IdentityEmail, "review@example.com")
	if err != nil || pid == "" {
		t.Fatalf("no person carries the address after the invite: %q %v", pid, err)
	}
	if role, _ := h.srv.personRole(pid); role != roleUser {
		t.Fatalf("role %q; want %s", role, roleUser)
	}
	// Listed now: no invite needed any more.
	if resp := post(false); resp.StatusCode != http.StatusFound {
		t.Fatalf("listed, no invite: %d; want 302", resp.StatusCode)
	}
}
