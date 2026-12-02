package api

import (
	"encoding/json"
	"io"
	"net/http"
	"strings"
	"testing"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

func peersGet(t *testing.T, h *harness, tok string) (int, PeersResponse, string) {
	t.Helper()
	req, _ := http.NewRequest(http.MethodGet, h.http.URL+"/v1/node/peers", nil)
	if tok != "" {
		req.Header.Set("Authorization", "Bearer "+tok)
	}
	res, err := h.http.Client().Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer res.Body.Close()
	raw, _ := io.ReadAll(res.Body)
	var out PeersResponse
	if res.StatusCode == http.StatusOK {
		if err := json.Unmarshal(raw, &out); err != nil {
			t.Fatalf("answer does not parse: %v %s", err, raw)
		}
	}
	return res.StatusCode, out, string(raw)
}

// claude-fleet#3482: a login asks for its person's OTHER logins and gets each
// with every way in — never another person's login, never its own machine.
func TestNodePeersSamePersonOnly(t *testing.T) {
	h, _, n := peerHarness(t)

	st, got, raw := peersGet(t, h, n["alice5"].token)
	if st != 200 || got.Login != "alice" || got.Hostname != "mac-e" {
		t.Fatalf("alice@mac-d: HTTP %d %s", st, raw)
	}
	if len(got.Peers) != 1 || got.Peers[0].Hostname != "mac-e-mac-c" || got.Peers[0].Login != "alice" || got.Peers[0].Alias != "mac-c" {
		t.Fatalf("alice@mac-d peers %+v; want alice on mac-e-mac-c (mac-c) only", got.Peers)
	}
	routes := map[string]FleetRoute{}
	for _, r := range got.Peers[0].Routes {
		routes[r.Name] = r
	}
	if routes["public"].Host != "203.0.113.4" || routes["public"].Port != 22023 || routes["tailnet"].Host != "mac-c.example.ts.net" {
		t.Fatalf("mac-c's routes %+v; want its public port and tailnet name", got.Peers[0].Routes)
	}

	// The operator's own login (no person owns it): the same name elsewhere.
	if st, got, raw := peersGet(t, h, n["verk4"].token); st != 200 || len(got.Peers) != 1 || got.Peers[0].Login != "frank" || got.Peers[0].Hostname != "mac-e" {
		t.Fatalf("frank@mac-c: HTTP %d %+v %s; want frank on mac-e", st, got.Peers, raw)
	}
	// Bob has no login on another machine: nobody — not alice, not frank.
	if st, got, raw := peersGet(t, h, n["bob4"].token); st != 200 || len(got.Peers) != 0 {
		t.Fatalf("bob@mac-c: HTTP %d %+v %s; want none", st, got.Peers, raw)
	}
	if st, _, _ := peersGet(t, h, ""); st != 401 {
		t.Fatalf("no token: HTTP %d; want 401", st)
	}
}

// A login typed client (a person's terminal, claude-fleet#4886) hosts no
// session, so it is no peer: the keeper would only dial it and fail every
// beat. Managed or untyped stays listed.
func TestNodePeersSkipsClient(t *testing.T) {
	h, _, n := peerHarness(t)

	if err := h.srv.Store.SetEndpointRole(n["verk5"].id, store.NodeRoleManaged); err != nil {
		t.Fatal(err)
	}
	if st, got, raw := peersGet(t, h, n["verk4"].token); st != 200 || len(got.Peers) != 1 || got.Peers[0].Hostname != "mac-e" {
		t.Fatalf("frank@mac-c, mac-e managed: HTTP %d %+v %s; want frank on mac-e", st, got.Peers, raw)
	}
	if err := h.srv.Store.SetEndpointRole(n["verk5"].id, store.NodeRoleClient); err != nil {
		t.Fatal(err)
	}
	if st, got, raw := peersGet(t, h, n["verk4"].token); st != 200 || len(got.Peers) != 0 {
		t.Fatalf("frank@mac-c, mac-e a client: HTTP %d %+v %s; want none", st, got.Peers, raw)
	}
	// The client itself still sees the hosting machine.
	if st, got, raw := peersGet(t, h, n["verk5"].token); st != 200 || len(got.Peers) != 1 || got.Peers[0].Hostname != "mac-e-mac-c" {
		t.Fatalf("frank@mac-e (client): HTTP %d %+v %s; want frank on mac-e-mac-c", st, got.Peers, raw)
	}
}

func acctSet(as []PeerAccount) string {
	out := []string{}
	for _, a := range as {
		out = append(out, a.Hostname+"="+a.Login)
	}
	return strings.Join(out, " ")
}

// BREAK-IT peer-login-not-from-accounts: "this person's login on machine M"
// is the hub's account table — every active row of the person, the caller's
// own machine included, a machine with no node and no session too, read fresh
// on every ask (an account assigned now is in the next answer, no restart).
func TestNodePeersAccountsAreTheAccountTable(t *testing.T) {
	h, _, n := peerHarness(t)

	st, got, raw := peersGet(t, h, n["alice5"].token)
	if st != 200 || acctSet(got.Accounts) != "mac-e=alice mac-e-mac-c=alice" {
		t.Fatalf("alice@mac-e accounts: HTTP %d %+v %s; want both of alice's rows, her own machine too", st, got.Accounts, raw)
	}
	if got.Accounts[1].Alias != "mac-c" {
		t.Fatalf("mac-e-mac-c's alias %q; want mac-c", got.Accounts[1].Alias)
	}
	// a new account for alice on a machine with no node and no session: in the
	// very next answer
	if code := operatorPost(t, h, FleetAccountRequest{Action: "adopt", PrincipalID: pAlice, Hostname: "pod-a", Login: "alice"}); code != 200 {
		t.Fatalf("adopt alice on pod-a: HTTP %d", code)
	}
	if _, got, raw := peersGet(t, h, n["alice4"].token); acctSet(got.Accounts) != "mac-e=alice mac-e-mac-c=alice pod-a=alice" {
		t.Fatalf("after the adopt: %+v %s; want pod-a=alice listed at once", got.Accounts, raw)
	}
	// the peers list (live nodes) is unchanged by it: no node on pod-a
	if _, got, _ := peersGet(t, h, n["alice4"].token); len(got.Peers) != 1 || got.Peers[0].Hostname != "mac-e" {
		t.Fatalf("peers %+v; want mac-e only", got.Peers)
	}
	// Bob: his one row; never alice's or frank's
	if _, got, raw := peersGet(t, h, n["bob4"].token); acctSet(got.Accounts) != "mac-e-mac-c=bob" {
		t.Fatalf("bob accounts %+v %s", got.Accounts, raw)
	}
	// frank (no person owns it): the same name on every active node no person owns
	if _, got, raw := peersGet(t, h, n["verk4"].token); acctSet(got.Accounts) != "mac-e=frank mac-e-mac-c=frank" {
		t.Fatalf("frank accounts %+v %s", got.Accounts, raw)
	}
	// an account on its way out (no longer active) leaves the answer
	if code := operatorPost(t, h, FleetAccountRequest{Action: "remove", PrincipalID: pAlice, Hostname: "pod-a", Delete: true}); code != 200 {
		t.Fatalf("remove alice on pod-a: HTTP %d", code)
	}
	if _, got, raw := peersGet(t, h, n["alice4"].token); acctSet(got.Accounts) != "mac-e=alice mac-e-mac-c=alice" {
		t.Fatalf("after the remove: %+v %s", got.Accounts, raw)
	}
}

// 2026-12-02: one person, two logins on one machine (the operator's own and a
// managed one). A peer certificate names one principal — peerLoginOn's pick —
// so the peers list carries that login only; the other was dialled with the
// pick's certificate and refused every beat (link availability 0 %, the
// status page's relay figure at 80 %).
func TestPeerLoginOnIsTheOneLogin(t *testing.T) {
	rows := []store.Node{
		{EndpointID: "ep-off", Hostname: "m", OSUser: "ghost"},
		{EndpointID: "ep-other", Hostname: "m", OSUser: "bob"},
		{EndpointID: "ep-a", Hostname: "m", OSUser: "alice"},
		{EndpointID: "ep-b", Hostname: "m", OSUser: "alice-admin"},
		{EndpointID: "ep-c", Hostname: "n", OSUser: "alice"},
	}
	active := map[string]bool{"ep-other": true, "ep-a": true, "ep-b": true, "ep-c": true}
	mine := func(n *store.Node) (bool, error) {
		return strings.HasPrefix(n.OSUser, "alice") || n.OSUser == "ghost", nil
	}
	hit, err := peerLoginOn(rows, active, "m", mine)
	if err != nil || hit == nil || hit.EndpointID != "ep-a" {
		t.Fatalf("pick on m: %+v %v; want ep-a (first active row of the person's)", hit, err)
	}
	if hit, _ := peerLoginOn(rows, active, "n", mine); hit == nil || hit.EndpointID != "ep-c" {
		t.Fatalf("pick on n: %+v; want ep-c", hit)
	}
	if hit, _ := peerLoginOn(rows, active, "nowhere", mine); hit != nil {
		t.Fatalf("pick on an unknown machine: %+v; want none", hit)
	}
	none := func(*store.Node) (bool, error) { return false, nil }
	if hit, _ := peerLoginOn(rows, active, "m", none); hit != nil {
		t.Fatalf("nobody's: %+v; want none", hit)
	}
}
