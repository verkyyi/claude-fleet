package api

import (
	"bytes"
	"context"
	"io"
	"log"
	"net/http"
	"net/http/httptest"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credvault"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/codex"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/model"
)

// fakeUpstreams is api.anthropic.com's /v1/messages and chatgpt.com's
// /backend-api/wham/usage on one stub: what a direct hub reads. No relay sits
// in front, so a relay pass reaching it is a bug the test catches.
type fakeUpstreams struct {
	srv    *httptest.Server
	mu     sync.Mutex
	auth   []string
	acct   []string
	passes []string // RelayHeader values seen (must stay empty)
	region bool     // answer 403 unsupported_country_region_territory
}

func newFakeUpstreams(t *testing.T) *fakeUpstreams {
	f := &fakeUpstreams{}
	reset := time.Now().Add(3 * time.Hour).Unix()
	week := time.Now().Add(4 * 24 * time.Hour).Unix()
	f.srv = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		f.mu.Lock()
		f.auth = append(f.auth, r.Header.Get("Authorization"))
		f.acct = append(f.acct, r.Header.Get("ChatGPT-Account-Id"))
		if p := r.Header.Get(credvault.RelayPassHeader); p != "" {
			f.passes = append(f.passes, p)
		}
		region := f.region
		f.mu.Unlock()
		if region {
			http.Error(w, `{"error":{"code":"unsupported_country_region_territory"}}`, http.StatusForbidden)
			return
		}
		switch r.URL.Path {
		case "/v1/messages":
			w.Header().Set("anthropic-ratelimit-unified-5h-utilization", "0.42")
			w.Header().Set("anthropic-ratelimit-unified-5h-reset", strconv.FormatInt(reset, 10))
			w.Header().Set("anthropic-ratelimit-unified-7d-utilization", "0.17")
			w.Header().Set("anthropic-ratelimit-unified-7d-reset", strconv.FormatInt(week, 10))
			w.Write([]byte(`{}`))
		case "/backend-api" + codex.UsagePath:
			writeJSON(w, http.StatusOK, map[string]any{"plan_type": "plus",
				"rate_limit": map[string]any{"allowed": true, "limit_reached": false,
					"primary_window":   map[string]any{"used_percent": 12, "limit_window_seconds": 18000, "reset_at": reset},
					"secondary_window": map[string]any{"used_percent": 34, "limit_window_seconds": 604800, "reset_at": week}},
				"credits": map[string]any{"has_credits": false, "unlimited": false, "balance": "0"}})
		default:
			http.NotFound(w, r)
		}
	}))
	t.Cleanup(f.srv.Close)
	return f
}

func (f *fakeUpstreams) quota() *HubQuota {
	return &HubQuota{Direct: true, ClaudeURL: f.srv.URL + "/v1/messages", CodexURL: f.srv.URL + "/backend-api" + codex.UsagePath}
}

// CCQUOTA_FLEET_HUB_QUOTA=direct: every pool credential is read straight from
// the upstreams — no relay, no pass on the wire — and filed exactly as a relay
// read is (same endpoint, same identities, same read_via), so the page and the
// Codex pick are unchanged. It runs under the task profile too: that hub is
// the one holding the pool's credentials.
func TestHubQuotaReadsDirect(t *testing.T) {
	h, _, _ := newVaultHarness(t)
	h.srv.SessionCredKey = bytes.Repeat([]byte{9}, 32)
	h.srv.Profile = ProfileTask
	up := newFakeUpstreams(t)
	h.srv.HubQuota = up.quota()

	var logs bytes.Buffer
	log.SetOutput(&logs)
	t.Cleanup(func() { log.SetOutput(io.Discard) })

	exp := time.Now().Add(300 * 24 * time.Hour)
	putPool(t, h, credvault.Claude, "icloud", credvault.Secret{SetupToken: "sk-ant-oat01-ICLOUDSECRET", ExpiresAt: &exp, AccountUUID: icloudUUID})
	putPool(t, h, credvault.Codex, "codex-a", credvault.Secret{RefreshToken: "rt-CODEXSECRET", AccountID: "acct-1", IDToken: quotaIDToken("acct-1", "user-1")})

	h.srv.ReadHubQuota(context.Background())

	up.mu.Lock()
	auths, accts, passes := strings.Join(up.auth, " "), strings.Join(up.acct, " "), up.passes
	up.mu.Unlock()
	if !strings.Contains(auths, "ICLOUDSECRET") || !strings.Contains(auths, "codex-access-") || !strings.Contains(accts, "acct-1") {
		t.Fatalf("upstream saw auth=%q acct=%q", auths, accts)
	}
	if len(passes) != 0 {
		t.Fatalf("a relay pass reached the upstream: %d", len(passes))
	}
	v, err := h.srv.LimitsFor(icloudUUID)
	if err != nil {
		t.Fatal(err)
	}
	if !v.Available || v.ReadVia != HubQuotaVia || v.FiveHour.Utilization != 42 || v.SevenDay.Utilization != 17 {
		t.Fatalf("claude view: %+v", v)
	}
	cv, err := h.srv.LimitsFor(codex.AccountUUID("acct-1", "user-1"))
	if err != nil {
		t.Fatal(err)
	}
	if cv.Source != model.SourceCodex || cv.ReadVia != HubQuotaVia || len(cv.Windows) != 2 || cv.Windows[0].Utilization != 12 || cv.Plan != "plus" {
		t.Fatalf("codex view: %+v", cv)
	}
	// Filed under the same hub endpoint and credential identity as a relay read.
	for _, r := range h.srv.HubQuota.Reads() {
		if !r.OK || r.CredentialID == "" {
			t.Fatalf("read: %+v", r)
		}
		st, err := h.srv.Store.CredentialQuotaRead(r.CredentialID)
		if err != nil || st == nil || st.Error != "" {
			t.Fatalf("%s/%s: read status not persisted: %+v %v", r.Provider, r.Account, st, err)
		}
	}
	if out := logs.String(); strings.Contains(out, "SECRET") || strings.Contains(out, "codex-access-") || strings.Contains(out, "frq1.") {
		t.Fatalf("a secret reached the log: %s", out)
	}
}

// A direct hub mints no quota pass and the relay check refuses any frq1. —
// even one signed with the right key.
func TestHubQuotaDirectSignsAndAcceptsNoPass(t *testing.T) {
	h, _, _ := newVaultHarness(t)
	h.srv.SessionCredKey = bytes.Repeat([]byte{9}, 32)
	if _, err := h.srv.HubQuotaPass(); err != nil {
		t.Fatalf("off: %v", err) // minting is unchanged with the feature off
	}
	h.srv.HubQuota = &HubQuota{RelayURL: "https://relay.example"}
	pass, err := h.srv.HubQuotaPass()
	if err != nil {
		t.Fatal(err)
	}
	if code, _ := relayCheck(t, h, pass, hubQuotaClaudePath); code != http.StatusOK {
		t.Fatalf("relay mode: the pass was refused: %d", code)
	}
	h.srv.HubQuota = &HubQuota{Direct: true}
	if _, err := h.srv.HubQuotaPass(); err == nil {
		t.Fatal("direct mode minted a quota pass")
	}
	if code, body := relayCheck(t, h, pass, hubQuotaClaudePath); code != http.StatusForbidden {
		t.Fatalf("direct mode accepted a quota pass: %d %s", code, body)
	}
	if v := h.srv.verifyHubQuotaPass(pass, hubQuotaClaudePath, time.Now()); v.ok || !strings.Contains(v.why, "directly") {
		t.Fatalf("direct mode verdict: %+v", v)
	}
	if h.srv.hubQuotaDecorator() != nil {
		t.Fatal("direct mode decorates its reads")
	}
	if got := (&HubQuota{Direct: true}).claudeURL(); got != DirectClaudeQuotaURL {
		t.Fatalf("default claude upstream: %s", got)
	}
	if got := (&HubQuota{Direct: true}).codexURL(); got != DirectCodexQuotaURL {
		t.Fatalf("default codex upstream: %s", got)
	}
	if got := (&HubQuota{RelayURL: "https://relay.example/"}).codexURL(); got != "https://relay.example"+hubQuotaCodexPath {
		t.Fatalf("relay codex route: %s", got)
	}
}

// An upstream refusing the hub's network (403 unsupported_country…) is the
// network's failure, not the login's: the read fails with a reason that says
// so, and however many rounds refuse, no pool_relogin is raised.
func TestHubQuotaDirectRegionRefusalIsNotALogin(t *testing.T) {
	h, _, _ := newVaultHarness(t)
	up := newFakeUpstreams(t)
	up.region = true
	clock := time.Now()
	q := up.quota()
	q.Now = func() time.Time { return clock }
	h.srv.HubQuota = q
	log.SetOutput(io.Discard)
	exp := time.Now().Add(300 * 24 * time.Hour)
	putPool(t, h, credvault.Claude, "icloud", credvault.Secret{SetupToken: "sk-ant-oat01-X", ExpiresAt: &exp, AccountUUID: icloudUUID})
	putPool(t, h, credvault.Codex, "codex-a", credvault.Secret{RefreshToken: "rt-X", AccountID: "acct-1", IDToken: quotaIDToken("acct-1", "user-1")})
	for i := 0; i < poolReloginAfter+1; i++ {
		clock = clock.Add(poolReloginSpan)
		h.srv.ReadHubQuota(context.Background())
	}
	reads := h.srv.HubQuota.Reads()
	if len(reads) != 2 {
		t.Fatalf("reads: %+v", reads)
	}
	for _, r := range reads {
		if r.OK || r.Error != errUpstreamRegion.Error() || authRefused(r.Error) {
			t.Fatalf("%s: %+v", r.Provider, r)
		}
		if _, _, open, _ := h.srv.Store.OpenFleetAlert(store.AlertPoolRelogin, poolReloginSubject(r)); open {
			t.Fatalf("%s: a region refusal raised pool_relogin", r.Provider)
		}
	}
}

// The admin page's Claude token check probes the upstream itself in direct
// mode: 200 valid, 401 invalid, a region refusal a network failure.
func TestAdminTokenValidateDirect(t *testing.T) {
	h, _, _ := newVaultHarness(t)
	status := http.StatusOK
	body := "{}"
	var passes int
	up := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get(credvault.RelayPassHeader) != "" {
			passes++
		}
		w.WriteHeader(status)
		w.Write([]byte(body))
	}))
	t.Cleanup(up.Close)
	h.srv.HubQuota = &HubQuota{Direct: true, ClaudeURL: up.URL + "/v1/messages"}
	tok := "sk-ant-oat01-" + strings.Repeat("A", 80)
	for _, c := range []struct {
		status int
		body   string
		want   error
	}{
		{http.StatusOK, "{}", nil},
		{http.StatusUnauthorized, `{"error":"invalid"}`, errAdminTokenInvalid},
		{http.StatusForbidden, `{"error":"forbidden"}`, errAdminTokenInvalid},
		{http.StatusForbidden, `{"error":{"code":"unsupported_country_region_territory"}}`, errAdminTokenNetwork},
		// a body that merely says relay_refused is the upstream's own word here
		{http.StatusForbidden, `relay_refused`, errAdminTokenInvalid},
	} {
		status, body = c.status, c.body
		if _, _, err := h.srv.validateAdminToken(context.Background(), credvault.Claude, tok); err != c.want {
			t.Fatalf("%d %s: %v, want %v", c.status, c.body, err, c.want)
		}
	}
	if passes != 0 {
		t.Fatalf("a pass reached the upstream %d times", passes)
	}
}
