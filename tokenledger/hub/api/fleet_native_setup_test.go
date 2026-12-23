package api

import (
	"html"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"
	"time"
)

func TestNativeReturnAfterSignIn(t *testing.T) {
	h, _, _, _, _ := sessHarness(t)
	enablePeople(t, h, pAlice)
	setup := NativeSetupPath + "?task=T12"
	review := NativeHandoffPath + "?run=12345678-4321-4321-8321-123456789012"
	for _, to := range []string{setup, review, nativeSettingPage} {
		resp := h.raw(t, to, map[string]string{"Accept": "text/html"})
		resp.Body.Close()
		c := cookieNamed(resp, entryReturnCookie)
		if resp.StatusCode != 302 || resp.Header.Get("Location") != "/app/signin" || c == nil || !c.HttpOnly || c.Value != to {
			t.Fatalf("signed-out %s lost destination (%d)", to, resp.StatusCode)
		}
		req := httptest.NewRequest("GET", "/", nil)
		req.AddCookie(c)
		rec := httptest.NewRecorder()
		if loginReturn(rec, req) != to || cookieNamed(rec.Result(), entryReturnCookie).MaxAge >= 0 {
			t.Fatal("expected a one-use return to the original page")
		}
	}
	for _, to := range []string{NativeSetupPath, setup + "&action=select", setup + "&task=T2", review + "&action=approve",
		nativeSettingPage + "?draft=123", "/admin/settings/other", NativeSetupPath + "?task=T0", "//host" + setup} {
		if nativeReturnOK(to) {
			t.Fatalf("unexpected return to %s", to)
		}
	}
	for _, req := range []*http.Request{
		httptest.NewRequest("POST", setup, nil), httptest.NewRequest("GET", review, nil),
	} {
		if req.Method == "POST" {
			req.Header.Set("Accept", "text/html")
		}
		w := httptest.NewRecorder()
		rememberNativeReturn(w, req)
		if len(w.Result().Cookies()) > 0 {
			t.Fatal("only an interactive page visit gets a return")
		}
	}
}

// Continue through the real device and owner review gates in the calling
// test. Saving the setting cannot replace either of those steps.
func exerciseNativeSetup(t *testing.T, h *harness, owner string, i nativeIntent) {
	exerciseProviderSetup(t, h, owner, i, NativeHandoffKey)
}

func exerciseProviderSetup(t *testing.T, h *harness, owner string, i nativeIntent, setting string) {
	t.Helper()
	old := h.srv.Admins
	defer func() { h.srv.Admins = old }()
	path := NativeSetupPath + "?task=" + i.Task
	page := func(who, body, origin string, want int) string {
		t.Helper()
		method := "GET"
		if body != "" {
			method = "POST"
		}
		req, _ := http.NewRequest(method, h.http.URL+path, strings.NewReader(body))
		req.AddCookie(personCookie(who, ""))
		req.Header.Set("Accept", "text/html")
		if body != "" {
			req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
			req.Header.Set("Origin", origin)
		}
		resp, err := h.http.Client().Do(req)
		if err != nil {
			t.Fatal(err)
		}
		defer resp.Body.Close()
		b, _ := io.ReadAll(resp.Body)
		if resp.StatusCode != want || (want != 200 && strings.Contains(string(b), i.ID)) {
			t.Fatalf("native setup: %d want %d %.140s", resp.StatusCode, want, b)
		}
		if want == 200 && (resp.Header.Get("Cache-Control") != "no-store" || resp.Header.Get("X-Frame-Options") != "DENY") {
			t.Fatal("missing page protections")
		}
		return string(b)
	}
	page(owner, "", "", 403)
	h.srv.Admins = []string{owner, pBob}
	page(pBob, "", "", 404)
	doc := page(owner, "", "", 200)
	if setting == NativeClaudeHandoffKey && (!strings.Contains(doc, "CLAUDE") || strings.Contains(doc, "CODEX")) {
		t.Fatal("wrong provider on admin page")
	}
	_, after, ok := strings.Cut(doc, `name="review" value="`)
	review, _, _ := strings.Cut(after, `"`)
	if !ok || review == "" || !strings.Contains(doc, i.ID) || !strings.Contains(doc, "mac-d") || !strings.Contains(doc, i.Native) {
		t.Fatal("missing original task information")
	}
	body := url.Values{"action": {"select"}, "review": {html.UnescapeString(review)}}.Encode()
	page(owner, body+"x", h.http.URL, 400)
	page(owner, body+"&action=select", h.http.URL, 400)
	page(owner, body, "https://other.example", 403)
	h.srv.Admins = nil
	page(owner, body, h.http.URL, 403)
	h.srv.Admins = []string{owner}
	if h.srv.setting(setting) != "off" {
		t.Fatal("read, stale form or missing role changed admission")
	}
	const other = "12345678-4321-4321-8321-123456789012"
	st := h.srv.Store
	if err := st.SetFleetSetting(setting, other, time.Now()); err != nil {
		t.Fatal(err)
	}
	page(owner, body, h.http.URL, 409)
	if html := page(owner, "", "", 200); strings.Contains(html, "<form") || strings.Contains(html, other) || h.srv.setting(setting) != other {
		t.Fatal("another rollout must be preserved")
	}
	if err := st.SetFleetSetting(setting, "off", time.Now()); err != nil {
		t.Fatal(err)
	}
	saved := page(owner, body, h.http.URL, 200)
	if !strings.Contains(saved, "已开放接管申请") || strings.Contains(saved, "<form") || h.srv.setting(setting) != i.ID {
		t.Fatal("selection did not stick")
	}
	page(owner, body, h.http.URL, 409)
	if ok, err := st.HubAuditTargetHas("setting", setting); !ok || err != nil {
		t.Fatal("missing administrator audit")
	}
}
