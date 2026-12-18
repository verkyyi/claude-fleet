package api

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/url"
	"strings"
	"testing"
)

// registerDCR registers a client with one redirect and returns its id.
func registerDCR(t *testing.T, h *harness, name, redirect string) string {
	t.Helper()
	reg, _ := json.Marshal(map[string]any{"client_name": name, "redirect_uris": []string{redirect}})
	resp, err := http.Post(h.http.URL+OAuthRegisterPath, "application/json", bytes.NewReader(reg))
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	var cl map[string]any
	json.NewDecoder(resp.Body).Decode(&cl)
	id, _ := cl["client_id"].(string)
	if resp.StatusCode != 201 || id == "" {
		t.Fatalf("register %s: HTTP %d %v", redirect, resp.StatusCode, cl)
	}
	return id
}

// consentScope runs the consent request and an approve that posts perms,
// returning what the page was offered and the token's scope.
func consentScope(t *testing.T, h *harness, clientID, redirect, scope string, perms []string) (map[string]any, string) {
	t.Helper()
	verifier := strings.Repeat("w", 50)
	q := url.Values{"response_type": {"code"}, "client_id": {clientID}, "redirect_uri": {redirect},
		"code_challenge": {pkceS256(verifier)}, "code_challenge_method": {"S256"}}
	if scope != "" {
		q.Set("scope", scope)
	}
	code, req := jsonAsPerson(t, h, http.MethodGet, MeOAuthRequestPath+"?"+q.Encode(), pAlice, nil)
	if code != 200 {
		t.Fatalf("consent request: HTTP %d %v", code, req)
	}
	code, ans := jsonAsPerson(t, h, http.MethodPost, MeOAuthApprovePath, pAlice,
		map[string]any{"query": q.Encode(), "permissions": perms, "days": 30, "approve": true})
	red, _ := url.Parse(fmt.Sprint(ans["redirect"]))
	if code != 200 || red.Query().Get("code") == "" {
		t.Fatalf("approve: HTTP %d %v", code, ans)
	}
	code, tok := agentPostForm(t, h.http.URL+OAuthTokenPath, url.Values{"grant_type": {"authorization_code"},
		"code": {red.Query().Get("code")}, "client_id": {clientID}, "code_verifier": {verifier}})
	if code != 200 {
		t.Fatalf("token: HTTP %d %v", code, tok)
	}
	return req, fmt.Sprint(tok["scope"])
}

// WorkBuddy registers itself (DCR) with https callbacks on workbuddy.cn. Its
// consent page must start with what the connector needs — schedule_create is
// worker:start — and a page that posts no ticks must not end at read alone:
// on 2026-12-03 half the first WorkBuddy users got read-only grants and every
// schedule they asked for was refused.
func TestOAuthWorkBuddyStartsWithWhatTheConnectorNeeds(t *testing.T) {
	h := newAgentHarness(t)
	for _, ru := range []string{"https://open.workbuddy.cn/oauth/callback/connectivity",
		"https://www.workbuddy.cn/console/as/p/connector/oauth/tokenman/connect"} {
		id := registerDCR(t, h, "WorkBuddy Connector", ru)
		for _, scope := range []string{"", "read", "fleet:read"} {
			req, _ := consentScope(t, h, id, ru, scope, []string{"read", "talk", "start", "stop", "answer"})
			if req["verified"] != true {
				t.Errorf("%s scope %q: verified %v; want true (https on a listed host)", ru, scope, req["verified"])
			}
			got := fmt.Sprint(req["permissions"])
			if strings.Contains(got, "plugins") || strings.Contains(got, "runtime") {
				t.Fatalf("unexpected runtime permissions %s", got)
			}
			for _, p := range []string{"read", "talk", "start", "stop", "answer"} {
				if !strings.Contains(got, p) {
					t.Errorf("%s scope %q: offered %s; want %s among them", ru, scope, got, p)
				}
			}
		}
		// a script that lost its state posts no ticks: the page's offer, never read alone
		_, sc := consentScope(t, h, id, ru, "", nil)
		if strings.Contains(sc, "runtime:") {
			t.Fatalf("old client silently granted new scope %q", sc)
		}
		if !strings.Contains(sc, "worker:start") || !strings.Contains(sc, "worker:message") {
			t.Errorf("%s: empty ticks gave %q; want the offered set", ru, sc)
		}
		// The upgraded connector can request the two new permissions, but
		// only an explicit selection conveys either of them.
		const requested = "fleet:read runtime:use runtime:manage"
		_, sc = consentScope(t, h, id, ru, requested, nil)
		if strings.Contains(sc, "runtime:") {
			t.Fatalf("missing ticks silently granted %q", sc)
		}
		for word, want := range map[string]string{"runtime": "runtime:use", "plugins": "runtime:manage"} {
			_, sc = consentScope(t, h, id, ru, requested, []string{"read", word})
			if !strings.Contains(sc, want) || strings.Count(sc, "runtime:") != 1 {
				t.Fatalf("%s grant got %q", word, sc)
			}
		}
		// the person's own choice still wins
		_, sc = consentScope(t, h, id, ru, "", []string{"read"})
		if sc != "fleet:read" {
			t.Errorf("%s: ticked read alone, got %q", ru, sc)
		}
	}
}

// Any other registered client stays unverified: it starts at read on the page
// (consentPerms), and posting no ticks gives read alone.
func TestOAuthUnlistedDCRStaysReadAlone(t *testing.T) {
	h := newAgentHarness(t)
	for _, ru := range []string{"https://agent.example.com/cb", "http://127.0.0.1:4000/cb"} {
		id := registerDCR(t, h, "WorkBuddy Connector", ru)
		req, sc := consentScope(t, h, id, ru, "", nil)
		if req["verified"] != false {
			t.Errorf("%s: verified %v; want false", ru, req["verified"])
		}
		if sc != "fleet:read" {
			t.Errorf("%s: empty ticks gave %q; want fleet:read", ru, sc)
		}
	}
}

// A connection without a scope is told, in words an agent can pass on, what
// is missing and how to get it.
func TestGrantMissingScopeMessage(t *testing.T) {
	m := grantMissingScopeMessage("worker:start")
	for _, want := range []string{"worker:start", "新建会话和定时任务", "重新连接", "允许", "WorkBuddy"} {
		if !strings.Contains(m, want) {
			t.Errorf("message %q lacks %q", m, want)
		}
	}
	err := (&Server{}).authorize(fleetPrincipal{Person: pAlice, Grant: []string{"fleet:read"}}, "worker:start", "")
	var f *FleetFault
	if !errors.As(err, &f) || f.Scope != "worker:start" || !strings.Contains(f.Error(), "新建会话和定时任务") {
		t.Fatalf("authorize: %v", err)
	}
}
