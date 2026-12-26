package api

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"net/url"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credvault"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// setupProbe is the messages endpoint for a pasted setup-token: "…BAD…" is
// refused, "…DOWN…" cannot be asked, any other is good. It keeps every token
// it was asked about.
type setupProbe struct {
	mu   sync.Mutex
	seen []string
}

func (p *setupProbe) fn(_ context.Context, token string) error {
	p.mu.Lock()
	p.seen = append(p.seen, token)
	p.mu.Unlock()
	switch {
	case strings.Contains(token, "BAD"):
		return credvault.ErrTokenInvalid
	case strings.Contains(token, "DOWN"):
		return errors.New("unreachable")
	}
	return nil
}

func (p *setupProbe) asked() int { p.mu.Lock(); defer p.mu.Unlock(); return len(p.seen) }

// idRefresher refreshes a Codex token into one whose id_token names a
// workspace; "rt-dead…" is refused for good, "rt-down…" cannot be asked.
type idRefresher struct{}

func (idRefresher) Refresh(_ context.Context, provider string, s credvault.Secret) (credvault.Access, credvault.Secret, error) {
	switch {
	case strings.HasPrefix(s.RefreshToken, "rt-dead"):
		return credvault.Access{}, s, &credvault.ProviderRefusal{Status: 400, Code: "invalid_grant", Body: `{"error":"invalid_grant"}`}
	case strings.HasPrefix(s.RefreshToken, "rt-down"):
		return credvault.Access{}, s, credvault.ErrRefreshUnavailable
	}
	next := s
	next.RefreshToken = s.RefreshToken + "-rotated"
	if provider == credvault.Codex {
		next.IDToken = quotaIDToken("ws-9", "user-9")
	}
	exp := time.Now().Add(time.Hour)
	return credvault.Access{AccessToken: provider + "-access", ExpiresAt: &exp}, next, nil
}

// remoteLoginHub is a hub with no vault of its own and no OAuthExchange,
// talking to a real core that exchanges and probes (§2.16, P2b).
func remoteLoginHub(t *testing.T) (*harness, *store.Store, *fakeExchange, *setupProbe) {
	t.Helper()
	h, _, _ := newVaultHarness(t)
	ex, pr := &fakeExchange{}, &setupProbe{}
	core := remoteCoreVault(t, h, func(v *credvault.Vault) {
		v.Exchange, v.ProbeSetup, v.Refresher = ex.fn, pr.fn, idRefresher{}
	})
	h.srv.Vault, h.srv.OAuthExchange, h.srv.HubQuota = nil, nil, nil
	return h, core, ex, pr
}

// The admin's pasted token with a remote core: probed by the core, a bad one
// refused on the spot (422, nothing kept), one that cannot be checked 502
// with words that say nothing was saved — never the old «稍后重试» for a
// road that cannot work.
func TestCredgateRemoteAdminToken(t *testing.T) {
	h, core, _, pr := remoteLoginHub(t)
	call := func(provider, account, token string, again bool) (int, map[string]any) {
		return adminSubsCall(t, h, "admin", AdminSubsTokenPath, map[string]any{"provider": provider, "account": account, "token": token, "again": again})
	}
	t0 := time.Now()
	code, out := call("claude", "st1", "sk-ant-oat01-GOOD1", false)
	t1 := time.Now()
	if code != 200 || out["owner"] != "pool" || out["duplicate"] != false || out["quota"] != "pending" {
		t.Fatalf("good token: %d %v", code, out)
	}
	c, err := core.Credential("pool", "claude", "st1")
	if err != nil || c == nil {
		t.Fatalf("the core kept nothing: %v", err)
	}
	// The paste states no end: the core records the latest a setup token can
	// have, a year from the connect — a row with none is one a node cannot file.
	const year = 365 * 24 * time.Hour
	if c.SecretExpiresAt == nil || c.SecretExpiresAt.Before(t0.Add(year-2*time.Second)) || c.SecretExpiresAt.After(t1.Add(year+time.Second)) {
		t.Fatalf("connect by token recorded no end a year out: %v", c.SecretExpiresAt)
	}
	if rows, _ := h.srv.Store.Credentials("pool"); len(rows) != 0 {
		t.Fatal("the hub's own store holds a credential")
	}
	if code, out = call("claude", "st1", "sk-ant-oat01-GOOD1", false); code != 200 || out["duplicate"] != true {
		t.Fatalf("same token again: %d %v", code, out)
	}
	if code, _ = call("claude", "st1", "sk-ant-oat01-GOOD2", false); code != 409 {
		t.Fatalf("an existing name: %d", code)
	}
	if code, _ = call("claude", "nope", "sk-ant-oat01-GOOD3", true); code != 404 {
		t.Fatalf("again for a missing name: %d", code)
	}
	code, out = call("claude", "st2", "sk-ant-oat01-BAD", false)
	if code != 422 || !strings.Contains(fmt.Sprint(out["error"]), "无效") {
		t.Fatalf("bad token: %d %v", code, out)
	}
	code, out = call("claude", "st3", "sk-ant-oat01-DOWN", false)
	if code != 502 || !strings.Contains(fmt.Sprint(out["error"]), "没有保存") {
		t.Fatalf("unchecked token: %d %v", code, out)
	}
	if code, _ = call("claude", "st4", "not-a-setup-token", false); code != 422 {
		t.Fatalf("malformed token: %d", code)
	}
	if code, _ = call("codex", "cx1", "rt-dead-1", false); code != 422 {
		t.Fatalf("refused codex token: %d", code)
	}
	if code, out = call("codex", "cx2", "rt-good-1", false); code != 200 {
		t.Fatalf("codex token: %d %v", code, out)
	}
	for _, a := range []string{"st2", "st3", "st4", "cx1"} {
		if c, _ := core.Credential("pool", "", a); c != nil {
			t.Fatalf("%s was kept", a)
		}
	}
	if pr.asked() == 0 {
		t.Fatal("the core never probed a setup-token")
	}
}

// The admin's Codex web sign-in with a remote core: the core mints the
// flow, the hub never has an OAuthExchange, a flow is the admin's own, a
// paste of another sign-in is 422, the finish stores the pool's row on the
// core, a replay is 410; Claude's web sign-in stays refused.
func TestCredgateRemoteAdminWebLogin(t *testing.T) {
	h, core, ex, _ := remoteLoginHub(t)
	code, flow := adminSubsCall(t, h, "admin-a", AdminSubsLoginPath, map[string]any{"provider": "codex", "account": "web"})
	if code != 200 {
		t.Fatalf("start: %d %v", code, flow)
	}
	au, _ := url.Parse(flow["authorize_url"].(string))
	if au.Host != "auth.openai.com" || au.Query().Get("code_challenge_method") != "S256" || flow["paste"] != "url" {
		t.Fatalf("not the provider's PKCE: %v", flow)
	}
	cb := func(state string) string { return "http://localhost:1455/auth/callback?code=code&state=" + state }
	finish := map[string]any{"flow": flow["flow"], "paste": cb(au.Query().Get("state"))}
	if code, _ := adminSubsCall(t, h, "admin-b", AdminSubsFinishPath, finish); code != 410 {
		t.Fatalf("another admin: %d", code)
	}
	if code, _ := adminSubsCall(t, h, "admin-a", AdminSubsFinishPath, map[string]any{"flow": flow["flow"], "paste": cb("wrong")}); code != 422 {
		t.Fatalf("another sign-in's paste: %d", code)
	}
	code, out := adminSubsCall(t, h, "admin-a", AdminSubsFinishPath, finish)
	if code != 200 || out["owner"] != "pool" {
		t.Fatalf("finish: %d %v", code, out)
	}
	if c, err := core.Credential("pool", "codex", "web"); err != nil || c == nil {
		t.Fatalf("the core kept nothing: %v", err)
	}
	if code, _ := adminSubsCall(t, h, "admin-a", AdminSubsFinishPath, finish); code != 410 {
		t.Fatalf("replay: %d", code)
	}
	if len(ex.forms) != 1 || ex.forms[0]["code_verifier"] == "" {
		t.Fatalf("the core's exchanges: %v", ex.forms)
	}
	if code, out := adminSubsCall(t, h, "admin-a", AdminSubsLoginPath, map[string]any{"provider": "claude", "account": "web2"}); code != 400 ||
		!strings.Contains(fmt.Sprint(out["error"]), "setup-token") {
		t.Fatalf("claude web start: %d %v", code, out)
	}
	if code, _ := adminSubsCall(t, h, "admin-a", AdminSubsLoginPath, map[string]any{"provider": "codex", "account": "web"}); code != 409 {
		t.Fatalf("an existing name: %d", code)
	}
}

// A member's own sign-in with a remote core: the card says the browser
// sign-in is there, the finish keeps the row under the member on the core,
// another member cannot finish it, a refused code says the provider's word.
func TestCredgateRemoteMeLogin(t *testing.T) {
	h, core, ex, _ := remoteLoginHub(t)
	enablePeople(t, h, pAlice, pBob)
	if code, out := meSubsCall(t, h, pAlice, MeSubsPath, nil); code != 200 || out["login"] != true {
		t.Fatalf("the card: %d %v", code, out)
	}
	code, start := meSubsCall(t, h, pAlice, MeSubsLoginPath, map[string]any{"provider": "claude", "account": "mine"})
	if code != 200 {
		t.Fatalf("start: %d %v", code, start)
	}
	u, _ := url.Parse(start["authorize_url"].(string))
	paste := "code#" + u.Query().Get("state")
	if code, _ := meSubsCall(t, h, pBob, MeSubsFinishPath, map[string]any{"flow": start["flow"], "paste": paste}); code != 410 && code != 403 {
		t.Fatalf("another member: %d", code)
	}
	code, out := meSubsCall(t, h, pAlice, MeSubsFinishPath, map[string]any{"flow": start["flow"], "paste": paste})
	if code != 200 || out["account"] != "mine" {
		t.Fatalf("finish: %d %v", code, out)
	}
	if c, err := core.Credential(pAlice, "claude", "mine"); err != nil || c == nil {
		t.Fatalf("the core kept nothing under alice: %v", err)
	}
	ex.mu.Lock()
	ex.fail = true
	ex.mu.Unlock()
	code, start = meSubsCall(t, h, pAlice, MeSubsLoginPath, map[string]any{"provider": "codex", "account": "mine2"})
	if code != 200 {
		t.Fatalf("second start: %d %v", code, start)
	}
	u, _ = url.Parse(start["authorize_url"].(string))
	code, out = meSubsCall(t, h, pAlice, MeSubsFinishPath, map[string]any{"flow": start["flow"],
		"paste": "http://localhost:1455/auth/callback?code=c&state=" + u.Query().Get("state")})
	if code != 422 || !strings.Contains(fmt.Sprint(out["error"]), "invalid_grant") {
		t.Fatalf("refused code: %d %v", code, out)
	}
}

// Item 5: POST /v1/fleet/credentials put with a remote core asks the
// provider first — a bad token is 400 and nothing is kept (it answered 200
// before); a refresh token is kept as the refresh rotated it; a key with
// nothing to probe is kept as before.
func TestCredgateRemotePutChecked(t *testing.T) {
	h, core, _, _ := remoteLoginHub(t)
	put := func(provider, account string, s credvault.Secret) (int, map[string]any) {
		return h.post(t, "/v1/fleet/credentials", FleetCredentialRequest{Action: "put", PrincipalID: store.PoolPrincipal, Provider: provider, Account: account, Secret: s})
	}
	if code, out := put("claude", "bad", credvault.Secret{SetupToken: "sk-ant-oat01-BAD"}); code != http.StatusBadRequest ||
		!strings.Contains(fmt.Sprint(out["error"]), "nothing was stored") {
		t.Fatalf("bad setup-token: %d %v", code, out)
	}
	if code, _ := put("codex", "dead", credvault.Secret{RefreshToken: "rt-dead-2", AccountID: "a1"}); code != http.StatusBadRequest {
		t.Fatalf("refused refresh token: %d", code)
	}
	if code, _ := put("codex", "down", credvault.Secret{RefreshToken: "rt-down-2", AccountID: "a2"}); code != http.StatusBadGateway {
		t.Fatalf("unchecked refresh token: %d", code)
	}
	for _, a := range []string{"bad", "dead", "down"} {
		if c, _ := core.Credential("pool", "", a); c != nil {
			t.Fatalf("%s was kept", a)
		}
	}
	if code, out := put("claude", "good", credvault.Secret{SetupToken: "sk-ant-oat01-GOOD"}); code != 200 {
		t.Fatalf("good setup-token: %d %v", code, out)
	}
	if code, out := put("codex", "fresh", credvault.Secret{RefreshToken: "rt-good-2", AccountID: "a3"}); code != 200 {
		t.Fatalf("good refresh token: %d %v", code, out)
	}
	// the same token again: the core already rotated it — 409, never a 200
	// that kept nothing (#5908 second review)
	if code, out := put("codex", "fresh", credvault.Secret{RefreshToken: "rt-good-2", AccountID: "a3"}); code != http.StatusConflict ||
		!strings.Contains(fmt.Sprint(out["error"]), "nothing was stored") {
		t.Fatalf("a rotated token pasted again: %d %v", code, out)
	}
	if code, out := put("github", "gh", credvault.Secret{Token: "ghp_example"}); code != 200 {
		t.Fatalf("github token: %d %v", code, out)
	}
	if code, _ := put("claude", "malformed", credvault.Secret{SetupToken: "nope"}); code != http.StatusBadRequest {
		t.Fatalf("malformed: %d", code)
	}
}

// A core of another version (no login routes: 404) is «远程接法不支持», never
// «稍后重试»: retrying will not help.
func TestCredgateRemoteLoginOldCore(t *testing.T) {
	h, _, _ := newVaultHarness(t)
	front := &coreFront{}
	remoteCoreVaultFront(t, h, nil, front)
	h.srv.Vault, h.srv.OAuthExchange = nil, nil
	front.oldLogins.Store(true) // the §2.16 routes answer as a core that predates them
	code, out := adminSubsCall(t, h, "admin", AdminSubsTokenPath, map[string]any{"provider": "claude", "account": "x", "token": "sk-ant-oat01-GOOD"})
	if code != http.StatusNotImplemented || !strings.Contains(fmt.Sprint(out["error"]), "远程接法不支持") {
		t.Fatalf("old core, token: %d %v", code, out)
	}
	code, out = adminSubsCall(t, h, "admin", AdminSubsLoginPath, map[string]any{"provider": "codex", "account": "x"})
	if code != http.StatusNotImplemented || !strings.Contains(fmt.Sprint(out["error"]), "远程接法不支持") {
		t.Fatalf("old core, login: %d %v", code, out)
	}
	if code, out := h.post(t, "/v1/fleet/credentials", FleetCredentialRequest{Action: "put", PrincipalID: store.PoolPrincipal,
		Provider: "claude", Account: "y", Secret: credvault.Secret{SetupToken: "sk-ant-oat01-GOOD"}}); code != http.StatusNotImplemented {
		t.Fatalf("old core, put: %d %v", code, out)
	}
}

// The core not answering a sign-in or a checked put (its ingress answers 503,
// no core code) is the hub's one 503 credgate_unavailable — an Unavailable is
// never read as a refusal with its own words (P2b review, low).
func TestCredgateRemoteLoginCoreDown(t *testing.T) {
	h, _, _ := newVaultHarness(t)
	front := &coreFront{}
	remoteCoreVaultFront(t, h, nil, front)
	h.srv.Vault, h.srv.OAuthExchange = nil, nil
	front.downLogins.Store(true)
	code, out := h.post(t, "/v1/fleet/credentials", FleetCredentialRequest{Action: "put", PrincipalID: store.PoolPrincipal,
		Provider: "claude", Account: "y", Secret: credvault.Secret{SetupToken: "sk-ant-oat01-GOOD"}})
	if code != http.StatusServiceUnavailable || out["error"] != credgate.UnavailableReason {
		t.Fatalf("put with the core down: %d %v", code, out)
	}
	code, out = adminSubsCall(t, h, "admin", AdminSubsTokenPath, map[string]any{"provider": "claude", "account": "x", "token": "sk-ant-oat01-GOOD"})
	if code != http.StatusServiceUnavailable || out["error"] != credgate.UnavailableReason {
		t.Fatalf("admin token with the core down: %d %v", code, out)
	}
}
