package api

import (
	"bytes"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"net/http"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/control"
)

// A trusted machine's own login's token (a hub switch, BREAK-IT
// machine-login-token-misissued): only the machine asks — an endpoint that is
// itself trusted, signing with its own registered key, alone under its name —
// only when the hub trusts the machine, only for a person's login name, only
// on the asker's own enrolled machine, never a person's device-enrolled
// endpoint; bounded; one audit line each; a second ask reissues the same
// endpoint.

// signedAsk is a FleetSig header for one POST to the door, fresh nonce.
func signedAsk(t *testing.T, n sigNode) string {
	t.Helper()
	b := make([]byte, 12)
	if _, err := rand.Read(b); err != nil {
		t.Fatal(err)
	}
	return n.header(http.MethodPost, LoginTokenNodePath, "n-"+hex.EncodeToString(b), time.Now())
}

// vouchingMachine is root on host, joined with a trusted code, its key
// registered.
func vouchingMachine(t *testing.T, h *harness, label, host string) (string, sigNode) {
	t.Helper()
	tok := enrollAs(t, h, label, host, "root")
	if err := h.srv.Store.SetEndpointTrust("ep_"+label, TrustTrusted, store.TrustSourceJoinCode); err != nil {
		t.Fatal(err)
	}
	n := newSigNode(t)
	if st, got := sigCall(t, h, "Bearer "+tok, http.MethodPost, NodeKeyPath, map[string]any{"public_key": n.pub, "proof": n.proof()}); st != 200 {
		t.Fatalf("register %s's key = %d %v", label, st, got)
	}
	return tok, n
}

func loginTokenCall(t *testing.T, h *harness, auth, method string, body any) (int, AdminTokenResponse, string) {
	t.Helper()
	b, _ := json.Marshal(body)
	if body == nil {
		b = nil
	}
	req, _ := http.NewRequest(method, h.http.URL+LoginTokenNodePath, bytes.NewReader(b))
	if auth != "" {
		req.Header.Set("Authorization", auth)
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
	mach, kA := vouchingMachine(t, h, "mac-a-root", "mac-a")
	frank := enrollAs(t, h, "mac-a-frank", "mac-a", "frank")
	_, kB := vouchingMachine(t, h, "mac-b-root", "mac-b")
	_, kC := vouchingMachine(t, h, "mac-c-root", "mac-c")
	setHubSetting(t, h.srv, trustKey("mac-a"), TrustTrusted)
	setHubSetting(t, h.srv, trustKey("mac-b"), TrustTrusted)
	// mac-c joined with a trusted code, but the operator says no
	setHubSetting(t, h.srv, trustKey("mac-c"), TrustUntrusted)
	gina := map[string]string{"login": "gina"}

	// a key nobody registered, and mac-a's key id over another key's signature
	stray := newSigNode(t)
	forged := stray
	forged.id = kA.id

	// the refusals, each before anything is minted
	refuse := []struct {
		name, auth, method string
		body               any
		want               int
	}{
		{"GET", signedAsk(t, kA), http.MethodGet, nil, http.StatusMethodNotAllowed},
		{"no credential", "", http.MethodPost, gina, http.StatusUnauthorized},
		{"a login's own token", "Bearer " + frank, http.MethodPost, gina, http.StatusForbidden},
		{"the machine's bare token, unsigned", "Bearer " + mach, http.MethodPost, gina, http.StatusUnauthorized},
		{"a key the hub never registered", signedAsk(t, stray), http.MethodPost, gina, http.StatusUnauthorized},
		{"mac-a's key id, another key's signature", signedAsk(t, forged), http.MethodPost, gina, http.StatusUnauthorized},
		{"a machine the hub does not trust", signedAsk(t, kC), http.MethodPost, gina, http.StatusForbidden},
		{"root", signedAsk(t, kA), http.MethodPost, map[string]string{"login": "root"}, http.StatusForbidden},
		{"the admin role account", signedAsk(t, kA), http.MethodPost, map[string]string{"login": "_fleetadmin"}, http.StatusForbidden},
		{"no login", signedAsk(t, kA), http.MethodPost, map[string]string{"login": ""}, http.StatusBadRequest},
		{"not a login name", signedAsk(t, kA), http.MethodPost, map[string]string{"login": "../gina"}, http.StatusBadRequest},
	}
	for _, c := range refuse {
		if st, _, body := loginTokenCall(t, h, c.auth, c.method, c.body); st != c.want {
			t.Fatalf("%s = %d %s; want %d", c.name, st, body, c.want)
		}
	}

	// The name is anybody's to report: an endpoint that enrolled as mac-a/root
	// with an untrusted code, with a plain one, or even a second trusted one,
	// signing with its own key, gets nothing — and while it is live, neither
	// does mac-a (two programs claim one machine: the operator settles it).
	for _, c := range []struct{ label, trust string }{
		{"mac-a-dup-untrusted", TrustUntrusted},
		{"mac-a-dup-plain", ""},
		{"mac-a-dup-trusted", TrustTrusted},
	} {
		_, kD := vouchingMachine(t, h, c.label, "mac-a")
		src := store.TrustSourceJoinCode
		if c.trust == "" {
			src = ""
		}
		if err := h.srv.Store.SetEndpointTrust("ep_"+c.label, c.trust, src); err != nil {
			t.Fatal(err)
		}
		want := http.StatusForbidden
		if c.trust == TrustTrusted {
			want = http.StatusConflict
		}
		if st, _, body := loginTokenCall(t, h, signedAsk(t, kD), http.MethodPost, gina); st != want {
			t.Fatalf("%s = %d %s; want %d", c.label, st, body, want)
		}
		if st, _, body := loginTokenCall(t, h, signedAsk(t, kA), http.MethodPost, gina); st != http.StatusConflict {
			t.Fatalf("mac-a beside %s = %d %s; want 409", c.label, st, body)
		}
		if _, err := h.srv.Store.RetireEndpoint("ep_" + c.label); err != nil {
			t.Fatal(err)
		}
	}
	if n := loginTokenAudits(t, h); n != 0 {
		t.Fatalf("refusals wrote %d audit lines", n)
	}

	// a login this hub has never seen on mac-a: a new endpoint pinned to
	// mac-a — the body's machine is never read
	st, out, body := loginTokenCall(t, h, signedAsk(t, kA), http.MethodPost, map[string]any{"login": "gina", "machine": "mac-b"})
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
	otherEP, err := h.srv.Store.LiveEndpoint("ep_mac-b-root")
	if err != nil {
		t.Fatal(err)
	}
	if got, _, _ := h.srv.loginEndpoint(*otherEP, "gina", control.Hello{LoginToken: out.Token}); got != nil {
		t.Fatalf("mac-b's link took mac-a's login token")
	}

	// another trusted machine asking for the same name gets ITS OWN login,
	// never mac-a's endpoint
	st, onB, body := loginTokenCall(t, h, signedAsk(t, kB), http.MethodPost, gina)
	if st != http.StatusOK || onB.Machine != "mac-b" || onB.EndpointID == out.EndpointID {
		t.Fatalf("mac-b's ask = %d %s (mac-a's endpoint %s)", st, body, out.EndpointID)
	}

	// the login that already has an endpoint on mac-a: the same endpoint, a
	// new token, the old one still answers for the grace
	frankEP, err := h.srv.Store.EndpointByTokenHash(HashToken(frank))
	if err != nil {
		t.Fatal(err)
	}
	st, fr, body := loginTokenCall(t, h, signedAsk(t, kA), http.MethodPost, map[string]string{"login": "frank"})
	if st != http.StatusOK || fr.Outcome != "reissued" || fr.EndpointID != frankEP.ID || fr.Token == frank {
		t.Fatalf("frank's reissue = %d %s (endpoint %s)", st, body, frankEP.ID)
	}
	if got, _, why := h.srv.loginEndpoint(*machEP, "frank", control.Hello{LoginToken: fr.Token}); got == nil || got.ID != frankEP.ID {
		t.Fatalf("mac-a's link refuses frank's new token: %s", why)
	}

	// a person's DEVICE-enrolled endpoint for a login on mac-a is theirs: the
	// machine's ask enrolls its own, never reissues the device's
	enrollAs(t, h, "mac-a-hank", "mac-a", "hank")
	if err := h.srv.Store.LinkDeviceEndpoint(HashToken("hank-device-code"), "SHA256:hank-device", "ep_mac-a-hank", time.Now()); err != nil {
		t.Fatal(err)
	}
	st, hk, body := loginTokenCall(t, h, signedAsk(t, kA), http.MethodPost, map[string]string{"login": "hank"})
	if st != http.StatusOK || hk.Outcome != "issued" || hk.EndpointID == "ep_mac-a-hank" {
		t.Fatalf("hank = %d %s; want a new endpoint beside the device's", st, body)
	}
	if n := loginTokenAudits(t, h); n != 4 {
		t.Fatalf("four issues wrote %d audit lines; want 4", n)
	}

	// bounds: the rate is above the cap, so a full machine follows in one run
	if LoginTokenRate < LoginTokenMaxLogins {
		t.Fatalf("rate %d per %s is below the cap of %d logins", LoginTokenRate, LoginTokenWindow, LoginTokenMaxLogins)
	}
	var issued int
	if err := h.srv.Store.DB().QueryRow(`SELECT COUNT(*) FROM fleet_audit WHERE action = 'login_token_issued'`).Scan(&issued); err != nil || issued != 4 {
		t.Fatalf("issued lines = %d %v; want 4", issued, err)
	}
	// no new login past the cap (a reissue still goes), and the rate
	defer func(m, r int) { LoginTokenMaxLogins, LoginTokenRate = m, r }(LoginTokenMaxLogins, LoginTokenRate)
	LoginTokenMaxLogins = 3 // frank, gina, hank
	if st, _, body := loginTokenCall(t, h, signedAsk(t, kA), http.MethodPost, map[string]string{"login": "ivan"}); st != http.StatusConflict {
		t.Fatalf("a login past the cap = %d %s; want 409", st, body)
	}
	if st, _, body := loginTokenCall(t, h, signedAsk(t, kA), http.MethodPost, gina); st != http.StatusOK {
		t.Fatalf("a reissue at the cap = %d %s", st, body)
	}
	LoginTokenRate = 4 // gina, frank, hank, gina again — four on mac-a so far
	if st, _, body := loginTokenCall(t, h, signedAsk(t, kA), http.MethodPost, gina); st != http.StatusTooManyRequests {
		t.Fatalf("past the rate = %d %s; want 429", st, body)
	}
	if st, _, body := loginTokenCall(t, h, signedAsk(t, kB), http.MethodPost, gina); st != http.StatusOK {
		t.Fatalf("mac-b under its own rate = %d %s", st, body)
	}

	// trust taken back: the door closes again
	setHubSetting(t, h.srv, trustKey("mac-a"), TrustUntrusted)
	LoginTokenRate = 1000
	if st, _, body := loginTokenCall(t, h, signedAsk(t, kA), http.MethodPost, gina); st != http.StatusForbidden {
		t.Fatalf("untrusted again = %d %s; want 403", st, body)
	}
}
