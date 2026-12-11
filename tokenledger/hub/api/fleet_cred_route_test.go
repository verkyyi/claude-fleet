package api

import (
	"bytes"
	"encoding/json"
	"io"
	"net/http"
	"strings"
	"testing"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credvault"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// nodeSelfRaw is /v1/node/self's body for tok's node.
func nodeSelfRaw(t *testing.T, h *harness, tok string) []byte {
	t.Helper()
	req, _ := http.NewRequest(http.MethodGet, h.http.URL+"/v1/node/self", nil)
	req.Header.Set("Authorization", "Bearer "+tok)
	res, err := h.http.Client().Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer res.Body.Close()
	b, _ := io.ReadAll(res.Body)
	if res.StatusCode != http.StatusOK {
		t.Fatalf("/v1/node/self = %d %s", res.StatusCode, b)
	}
	return b
}

// No fleet.cred_route key: the lease, /v1/node/self and the settings answer
// say nothing of a route — byte for byte as before.
func TestCredRouteOffAddsNothing(t *testing.T) {
	h, tok, _ := newVaultHarness(t)
	putCred(t, h, credvault.Claude, "main", credvault.Secret{RefreshToken: "rt"})
	putCred(t, h, credvault.GitHub, "alice", credvault.Secret{Token: "ghp_x", User: "alice"})
	code, body := rawLease(t, h, tok)
	if code != http.StatusOK || bytes.Contains(body, []byte("route")) {
		t.Fatalf("lease: %d %s", code, body)
	}
	var got NodeCredentialsResponse
	_ = json.Unmarshal(body, &got)
	if len(got.Credentials) != 2 {
		t.Fatalf("lease = %+v", got)
	}
	if b := nodeSelfRaw(t, h, tok); bytes.Contains(b, []byte("cred_route")) {
		t.Fatalf("/v1/node/self names a route: %s", b)
	}
	if s, _ := h.srv.Store.FleetSettings(); func() bool {
		for k := range s {
			if strings.HasPrefix(k, CredRoutePrefix) {
				return true
			}
		}
		return false
	}() {
		t.Fatalf("a route key appeared: %v", s)
	}
}

// fleet.cred_route.<machine>=central: the machine keeps its trust, its lease
// is the person's GitHub row alone (the Claude / Codex copies drop out of the
// answer, so the node prunes them), nothing but GitHub is audited as issued,
// /v1/node/self says cred_route=central; "" puts the lease back.
func TestCredRouteCentralLeasesGitHubOnly(t *testing.T) {
	h, tok, _ := newVaultHarness(t)
	putCred(t, h, credvault.Claude, "main", credvault.Secret{RefreshToken: "rt"})
	putCred(t, h, credvault.Codex, "main", credvault.Secret{RefreshToken: "rt-c", AccountID: "acct-1"})
	putCred(t, h, credvault.GitHub, "alice", credvault.Secret{Token: "ghp_x", User: "alice"})
	if code, got, _ := lease(t, h, tok); code != http.StatusOK || len(got.Credentials) != 3 {
		t.Fatalf("before: %d %+v", code, got)
	}

	putSetting(t, h, CredRoutePrefix+"mac-c", "bogus", http.StatusBadRequest)
	putSetting(t, h, CredRoutePrefix+"Mac-C", CredRouteCentral, http.StatusOK)
	if s, _ := h.srv.Store.FleetSettings(); s[CredRoutePrefix+"mac-c"] != CredRouteCentral {
		t.Fatalf("the key is stored lower-case: %v", s)
	}
	auditBefore, err := h.srv.Store.CredAuditLog(pAlice, 1000)
	if err != nil {
		t.Fatal(err)
	}
	code, got, refusal := lease(t, h, tok)
	if code != http.StatusOK || len(got.Credentials) != 1 || got.Credentials[0].Provider != credvault.GitHub ||
		got.Credentials[0].Access == nil {
		t.Fatalf("central: %d %+v %v", code, got, refusal)
	}
	rows, err := h.srv.Store.CredAuditLog(pAlice, 1000)
	if err != nil {
		t.Fatal(err)
	}
	gh := 0
	for _, a := range rows[:len(rows)-len(auditBefore)] { // newest first
		if a.Action == store.CredIssue && a.Provider != credvault.GitHub {
			t.Fatalf("a central-route lease issued %s/%s", a.Provider, a.Account)
		}
		if a.Action == store.CredIssue && a.Provider == credvault.GitHub {
			gh++
		}
	}
	if gh != 1 {
		t.Fatalf("the central-route lease's audit: %d github issue rows, want 1", gh)
	}
	var self NodeView
	if err := json.Unmarshal(nodeSelfRaw(t, h, tok), &self); err != nil {
		t.Fatal(err)
	}
	if self.CredRoute != CredRouteCentral || self.Trust != TrustTrusted {
		t.Fatalf("/v1/node/self: route=%q trust=%q", self.CredRoute, self.Trust)
	}

	putSetting(t, h, CredRoutePrefix+"mac-c", "", http.StatusOK)
	if code, got, _ := lease(t, h, tok); code != http.StatusOK || len(got.Credentials) != 3 {
		t.Fatalf("after the key went: %d %+v", code, got)
	}
	if b := nodeSelfRaw(t, h, tok); bytes.Contains(b, []byte("cred_route")) {
		t.Fatalf("/v1/node/self still names a route: %s", b)
	}
}

// The route matches like trust — the whole name or its first label — on the
// enrolled machine or the reported host, either one enough.
func TestCredRouteOf(t *testing.T) {
	s := map[string]string{CredRoutePrefix + "mac-c": CredRouteCentral, CredRoutePrefix + "mac-d": "junk"}
	for _, tc := range []struct {
		names []string
		want  string
	}{
		{[]string{"mac-c"}, CredRouteCentral},
		{[]string{"mac-c.local"}, CredRouteCentral},
		{[]string{"MAC-C"}, CredRouteCentral},
		{[]string{"other", "mac-c"}, CredRouteCentral},
		{[]string{"mac-d"}, ""},
		{[]string{"mac-cc"}, ""},
		{[]string{""}, ""},
	} {
		if got := credRouteOf(s, tc.names...); got != tc.want {
			t.Errorf("credRouteOf(%v) = %q, want %q", tc.names, got, tc.want)
		}
	}
}
