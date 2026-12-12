package api

import (
	"bytes"
	"encoding/json"
	"net/http"
	"testing"

	"github.com/verkyyi/claude-fleet/tokenledger/shared/control"
)

// A trusted machine's own login's token (a hub switch, BREAK-IT
// machine-login-token-misissued): only the machine asks, only when the hub
// trusts it, only for a person's login name, only on the asker's own enrolled
// machine; one audit line each; a second ask reissues the same endpoint.

func loginTokenCall(t *testing.T, h *harness, token, method string, body any) (int, AdminTokenResponse, string) {
	t.Helper()
	b, _ := json.Marshal(body)
	if body == nil {
		b = nil
	}
	req, _ := http.NewRequest(method, h.http.URL+LoginTokenNodePath, bytes.NewReader(b))
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	req.Header.Set("Content-Type", "application/json")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	var raw bytes.Buffer
	_, _ = raw.ReadFrom(resp.Body)
	var out AdminTokenResponse
	if resp.StatusCode == http.StatusOK {
		if err := json.Unmarshal(raw.Bytes(), &out); err != nil {
			t.Fatalf("decode %s: %v", raw.String(), err)
		}
	}
	return resp.StatusCode, out, raw.String()
}

func loginTokenAudits(t *testing.T, h *harness) int {
	t.Helper()
	var n int
	if err := h.srv.Store.DB().QueryRow(`SELECT COUNT(*) FROM fleet_audit WHERE action = 'login_token'`).Scan(&n); err != nil {
		t.Fatal(err)
	}
	return n
}

func TestNodeLoginToken(t *testing.T) {
	h := newFleetHarness(t)
	mach := enrollAs(t, h, "mac-a-root", "mac-a", "root")
	frank := enrollAs(t, h, "mac-a-frank", "mac-a", "frank")
	other := enrollAs(t, h, "mac-b-root", "mac-b", "root")
	stranger := enrollAs(t, h, "mac-c-root", "mac-c", "root")
	setHubSetting(t, h.srv, trustKey("mac-a"), TrustTrusted)
	setHubSetting(t, h.srv, trustKey("mac-b"), TrustTrusted)

	// the refusals, each before anything is minted
	refuse := []struct {
		name, token, method string
		body                any
		want                int
	}{
		{"GET", mach, http.MethodGet, nil, http.StatusMethodNotAllowed},
		{"no token", "", http.MethodPost, map[string]string{"login": "gina"}, http.StatusUnauthorized},
		{"a login's own token", frank, http.MethodPost, map[string]string{"login": "gina"}, http.StatusForbidden},
		{"a machine the hub does not trust", stranger, http.MethodPost, map[string]string{"login": "gina"}, http.StatusForbidden},
		{"root", mach, http.MethodPost, map[string]string{"login": "root"}, http.StatusForbidden},
		{"the admin role account", mach, http.MethodPost, map[string]string{"login": "_fleetadmin"}, http.StatusForbidden},
		{"no login", mach, http.MethodPost, map[string]string{"login": ""}, http.StatusBadRequest},
		{"not a login name", mach, http.MethodPost, map[string]string{"login": "../gina"}, http.StatusBadRequest},
	}
	for _, c := range refuse {
		if st, _, body := loginTokenCall(t, h, c.token, c.method, c.body); st != c.want {
			t.Fatalf("%s = %d %s; want %d", c.name, st, body, c.want)
		}
	}
	if n := loginTokenAudits(t, h); n != 0 {
		t.Fatalf("refusals wrote %d audit lines", n)
	}

	// a login this hub has never seen on mac-a: a new endpoint pinned to
	// mac-a — the body's machine is never read
	st, out, body := loginTokenCall(t, h, mach, http.MethodPost, map[string]any{"login": "gina", "machine": "mac-b"})
	if st != http.StatusOK || out.Outcome != "issued" || out.Login != "gina" || out.Machine != "mac-a" || out.Token == "" {
		t.Fatalf("issue = %d %s", st, body)
	}
	ep, err := h.srv.Store.EndpointByTokenHash(HashToken(out.Token))
	if err != nil || ep.ID != out.EndpointID || ep.OSUser != "gina" || h.srv.endpointHost(*ep) != "mac-a" {
		t.Fatalf("token resolves to %+v %v", ep, err)
	}
	machEP, err := h.srv.Store.EndpointByTokenHash(HashToken(mach))
	if err != nil {
		t.Fatal(err)
	}
	if got, _, why := h.srv.loginEndpoint(*machEP, "gina", control.Hello{LoginToken: out.Token}); got == nil || got.ID != out.EndpointID {
		t.Fatalf("mac-a's link refuses its login's token: %s", why)
	}
	otherEP, err := h.srv.Store.EndpointByTokenHash(HashToken(other))
	if err != nil {
		t.Fatal(err)
	}
	if got, _, _ := h.srv.loginEndpoint(*otherEP, "gina", control.Hello{LoginToken: out.Token}); got != nil {
		t.Fatalf("mac-b's link took mac-a's login token")
	}

	// another trusted machine asking for the same name gets ITS OWN login,
	// never mac-a's endpoint
	st, onB, body := loginTokenCall(t, h, other, http.MethodPost, map[string]string{"login": "gina"})
	if st != http.StatusOK || onB.Machine != "mac-b" || onB.EndpointID == out.EndpointID {
		t.Fatalf("mac-b's ask = %d %s (mac-a's endpoint %s)", st, body, out.EndpointID)
	}

	// the login that already has an endpoint on mac-a: the same endpoint, a
	// new token, the old one still answers for the grace
	frankEP, err := h.srv.Store.EndpointByTokenHash(HashToken(frank))
	if err != nil {
		t.Fatal(err)
	}
	st, fr, body := loginTokenCall(t, h, mach, http.MethodPost, map[string]string{"login": "frank"})
	if st != http.StatusOK || fr.Outcome != "reissued" || fr.EndpointID != frankEP.ID || fr.Token == frank {
		t.Fatalf("frank's reissue = %d %s (endpoint %s)", st, body, frankEP.ID)
	}
	if got, _, why := h.srv.loginEndpoint(*machEP, "frank", control.Hello{LoginToken: fr.Token}); got == nil || got.ID != frankEP.ID {
		t.Fatalf("mac-a's link refuses frank's new token: %s", why)
	}
	if n := loginTokenAudits(t, h); n != 3 {
		t.Fatalf("three issues wrote %d audit lines; want 3", n)
	}

	// trust taken back: the door closes again
	setHubSetting(t, h.srv, trustKey("mac-a"), TrustUntrusted)
	if st, _, body := loginTokenCall(t, h, mach, http.MethodPost, map[string]string{"login": "gina"}); st != http.StatusForbidden {
		t.Fatalf("untrusted again = %d %s; want 403", st, body)
	}
}
