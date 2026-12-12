package api

import (
	"bytes"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"net/http"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// A machine back on a hub it was on before retires ITS OWN earlier root
// endpoint by the key it set aside (REPORT-3 F1, BREAK-IT hub-return-own-twin)
// — never one in use, never with a proof made for another endpoint, never
// twice with one proof, never by an asker the hub would not let vouch.

func rpProof(t *testing.T, k sigNode, hub, askerID string, at time.Time) RetirePreviousProof {
	t.Helper()
	b := make([]byte, 12)
	if _, err := rand.Read(b); err != nil {
		t.Fatal(err)
	}
	ts, nonce := strconv.FormatInt(at.Unix(), 10), "rp-"+hex.EncodeToString(b)
	sig := ed25519.Sign(k.key, RetirePreviousMessage(hub, askerID, k.id, ts, nonce))
	return RetirePreviousProof{KeyID: k.id, TS: ts, Nonce: nonce, Sig: base64.RawURLEncoding.EncodeToString(sig)}
}

func rpCall(t *testing.T, h *harness, auth string, body any) (int, RetirePreviousResponse, string) {
	t.Helper()
	b, _ := json.Marshal(body)
	req, _ := http.NewRequest(http.MethodPost, h.http.URL+RetirePreviousNodePath, bytes.NewReader(b))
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
	var out RetirePreviousResponse
	_ = json.Unmarshal(raw.Bytes(), &out)
	return resp.StatusCode, out, raw.String()
}

func rpSigned(t *testing.T, n sigNode) string {
	t.Helper()
	b := make([]byte, 12)
	if _, err := rand.Read(b); err != nil {
		t.Fatal(err)
	}
	return n.header(http.MethodPost, RetirePreviousNodePath, "n-"+hex.EncodeToString(b), time.Now())
}

func rpAudits(t *testing.T, h *harness, prefix string) int {
	t.Helper()
	var n int
	if err := h.srv.Store.DB().QueryRow(`SELECT COUNT(*) FROM fleet_audit WHERE action = 'node_retire_previous' AND outcome LIKE ?`,
		prefix+"%").Scan(&n); err != nil {
		t.Fatal(err)
	}
	return n
}

func TestNodeRetirePrevious(t *testing.T) {
	h := newFleetHarness(t)
	defer func(q time.Duration, n int, b time.Time) {
		RetirePreviousQuiet, RetirePreviousRate, RetirePreviousBootAt = q, n, b
	}(RetirePreviousQuiet, RetirePreviousRate, RetirePreviousBootAt)
	RetirePreviousRate = 1000
	RetirePreviousBootAt = time.Now().Add(-time.Hour)
	// the hub's configured addresses: its public URL and one public host's origin
	h.srv.FleetPublicURL = h.http.URL + "/"
	h.srv.PublicHosts = map[string]string{"alt.example": "https://alt.example"}
	setHubSetting(t, h.srv, trustKey("mac-a"), TrustTrusted)
	setHubSetting(t, h.srv, trustKey("mac-b"), TrustTrusted)
	// mac-a was on this hub before (kOld), went elsewhere, and joins again
	// (kNew): its old root endpoint is still live, so the vouch door is 409
	_, kOld := vouchingMachine(t, h, "mac-a-before", "mac-a")
	_, kB := vouchingMachine(t, h, "mac-b-root", "mac-b")
	_, kNew := vouchingMachine(t, h, "mac-a-again", "mac-a")
	gina := map[string]string{"login": "gina"}
	st, _, body := loginTokenCall(t, h, signedAsk(t, kNew), http.MethodPost, gina)
	if st != http.StatusConflict || !strings.Contains(body, `"code":"`+RootTwinCode+`"`) {
		t.Fatalf("vouch beside the old endpoint = %d %s; want 409 %s", st, body, RootTwinCode)
	}
	// the 409 names the twin (id · enrolled · last heard) and the hub a proof
	// must name — what the operator decides on before --retire-previous
	var twin struct {
		Hubs  []string   `json:"hubs"`
		Twins []RootTwin `json:"twins"`
	}
	if err := json.Unmarshal([]byte(body), &twin); err != nil || strings.Join(twin.Hubs, " ") != h.http.URL+" https://alt.example" || len(twin.Twins) != 1 ||
		twin.Twins[0].EndpointID != "ep_mac-a-before" || twin.Twins[0].EnrolledAt.IsZero() || twin.Twins[0].LastHeartbeat == nil {
		t.Fatalf("the 409's twins = %s", body)
	}
	hub := h.http.URL
	asker := "ep_mac-a-again"
	// the operator named the earlier endpoint (--retire-previous=ep_mac-a-before)
	named := func(ids ...string) func(RetirePreviousProof) map[string]any {
		return func(p RetirePreviousProof) map[string]any {
			return map[string]any{"endpoint_id": asker, "retire": ids, "proofs": []RetirePreviousProof{p}}
		}
	}
	ok := named("ep_mac-a-before")

	// the refusals that never reach a proof
	newTok := h.tokens["mac-a-again"]
	for _, c := range []struct {
		name, auth string
		body       any
		want       int
	}{
		{"no credential", "", ok(rpProof(t, kOld, hub, asker, time.Now())), http.StatusUnauthorized},
		{"the asker's bare token", "Bearer " + newTok, ok(rpProof(t, kOld, hub, asker, time.Now())), http.StatusUnauthorized},
		{"endpoint_id not the asker's", rpSigned(t, kNew), map[string]any{"endpoint_id": "ep_mac-a-before",
			"proofs": []RetirePreviousProof{rpProof(t, kOld, hub, "ep_mac-a-before", time.Now())}}, http.StatusBadRequest},
		{"no proof", rpSigned(t, kNew), map[string]any{"endpoint_id": asker, "retire": []string{"ep_mac-a-before"}}, http.StatusBadRequest},
		{"no endpoint named (a blanket yes)", rpSigned(t, kNew), map[string]any{"endpoint_id": asker,
			"proofs": []RetirePreviousProof{rpProof(t, kOld, hub, asker, time.Now())}}, http.StatusBadRequest},
	} {
		if st, _, body := rpCall(t, h, c.auth, c.body); st != c.want {
			t.Fatalf("%s = %d %s; want %d", c.name, st, body, c.want)
		}
	}

	// proofs that are refused, each leaving the old endpoint live
	stale := rpProof(t, kOld, hub, asker, time.Now().Add(-5*time.Minute))
	forOther := rpProof(t, kOld, hub, "ep_mac-b-root", time.Now()) // made for another asker
	notTwin := rpProof(t, kB, hub, asker, time.Now())              // mac-b's key: no endpoint of mac-a
	own := rpProof(t, kNew, hub, asker, time.Now())
	otherHub := rpProof(t, kOld, "https://another-hub.invalid", asker, time.Now()) // made for another hub
	for _, c := range []struct {
		name string
		p    RetirePreviousProof
		why  string
	}{
		{"a proof for the right key, its endpoint not the one named", rpProof(t, kB, hub, asker, time.Now()), "not one the operator named"},
		{"a stale proof", stale, "outside"},
		{"a proof made for another endpoint", forOther, "bad signature"},
		{"a proof made for another hub", otherHub, "bad signature"},
		{"another machine's key", notTwin, "no live root endpoint"},
		{"the asker's own key", own, "asker's own"},
	} {
		body := ok(c.p)
		if c.p.KeyID == kB.id && c.why != "not one the operator named" {
			body = named("ep_mac-b-root")(c.p) // named, yet not mac-a's
		}
		st, out, raw := rpCall(t, h, rpSigned(t, kNew), body)
		if st != http.StatusConflict || len(out.Results) != 1 || out.Results[0].Retired || !strings.Contains(out.Results[0].Why, c.why) {
			t.Fatalf("%s = %d %s; want 409 %q", c.name, st, raw, c.why)
		}
	}

	// the old endpoint was heard from a moment ago (enrollAs beats): a key
	// retires nothing that may be in use
	fresh := rpProof(t, kOld, hub, asker, time.Now())
	if st, out, body := rpCall(t, h, rpSigned(t, kNew), ok(fresh)); st != http.StatusConflict || !strings.Contains(out.Results[0].Why, "heard from") {
		t.Fatalf("a recently heard endpoint = %d %s", st, body)
	}
	// connected now: the same, whatever its heartbeat says
	RetirePreviousQuiet = 0
	fake := &nodeConn{}
	h.srv.nodes.put("ep_mac-a-before", fake)
	if st, out, body := rpCall(t, h, rpSigned(t, kNew), ok(rpProof(t, kOld, hub, asker, time.Now()))); st != http.StatusConflict ||
		!strings.Contains(out.Results[0].Why, "connected") {
		t.Fatalf("a connected endpoint = %d %s", st, body)
	}
	h.srv.nodes.drop("ep_mac-a-before", fake)

	// a thief with the stolen old key and a code of their own: an untrusted
	// one, a plain one — refused before any proof is read; even a trusted
	// one is refused when the endpoint it names enrolled after it
	for _, c := range []struct{ label, trust string }{
		{"mac-a-thief-untrusted", TrustUntrusted},
		{"mac-a-thief-plain", ""},
	} {
		_, kT := vouchingMachine(t, h, c.label, "mac-a")
		src := store.TrustSourceJoinCode
		if c.trust == "" {
			src = ""
		}
		if err := h.srv.Store.SetEndpointTrust("ep_"+c.label, c.trust, src); err != nil {
			t.Fatal(err)
		}
		p := rpProof(t, kOld, hub, "ep_"+c.label, time.Now())
		if st, _, body := rpCall(t, h, rpSigned(t, kT), map[string]any{"endpoint_id": "ep_" + c.label, "retire": []string{"ep_mac-a-before"},
			"proofs": []RetirePreviousProof{p}}); st != http.StatusForbidden {
			t.Fatalf("%s = %d %s; want 403", c.label, st, body)
		}
		if _, err := h.srv.Store.RetireEndpoint("ep_" + c.label); err != nil {
			t.Fatal(err)
		}
	}
	// a later endpoint is never "previous": the old one cannot retire the new
	if st, out, body := rpCall(t, h, rpSigned(t, kOld), map[string]any{"endpoint_id": "ep_mac-a-before", "retire": []string{"ep_mac-a-again"},
		"proofs": []RetirePreviousProof{rpProof(t, kNew, hub, "ep_mac-a-before", time.Now())}}); st != http.StatusConflict ||
		!strings.Contains(out.Results[0].Why, "enrolled after") {
		t.Fatalf("retiring a later endpoint = %d %s", st, body)
	}
	if _, err := h.srv.Store.LiveEndpoint("ep_mac-a-before"); err != nil {
		t.Fatalf("a refused proof retired the old endpoint: %v", err)
	}
	refused := rpAudits(t, h, "REFUSED")
	if refused == 0 {
		t.Fatal("a verified, refused proof left no audit line")
	}
	if rpAudits(t, h, "REJECTED") < 3 { // stale · another endpoint · another hub
		t.Fatal("a proof rejected before its signature was checked left no audit line")
	}

	// a hub that does not know its own address, or that has just started:
	// the door is shut before any proof is read
	h.srv.FleetPublicURL = ""
	if st, _, body := rpCall(t, h, rpSigned(t, kNew), ok(rpProof(t, kOld, hub, asker, time.Now()))); st != http.StatusConflict ||
		!strings.Contains(body, "CCQUOTA_FLEET_PUBLIC_URL") {
		t.Fatalf("no public URL = %d %s", st, body)
	}
	h.srv.FleetPublicURL = h.http.URL
	RetirePreviousBootAt, RetirePreviousQuiet = time.Now(), 2*time.Minute
	if st, _, body := rpCall(t, h, rpSigned(t, kNew), ok(rpProof(t, kOld, hub, asker, time.Now()))); st != http.StatusServiceUnavailable ||
		!strings.Contains(body, "restarted") {
		t.Fatalf("a hub just started = %d %s", st, body)
	}
	RetirePreviousBootAt, RetirePreviousQuiet = time.Now().Add(-time.Hour), 0

	// the machine's own proof, bound to the hub's OTHER configured address
	// (the public host's origin): retired, the vouch door answers again
	good := rpProof(t, kOld, "https://alt.example", asker, time.Now())
	st, out, body := rpCall(t, h, rpSigned(t, kNew), ok(good))
	if st != http.StatusOK || len(out.Results) != 1 || !out.Results[0].Retired || out.Results[0].EndpointID != "ep_mac-a-before" || out.Twins != 0 ||
		out.Results[0].LastHeartbeat == nil || out.Results[0].EnrolledAt == nil {
		t.Fatalf("own earlier endpoint = %d %s", st, body)
	}
	if _, err := h.srv.Store.LiveEndpoint("ep_mac-a-before"); err == nil {
		t.Fatal("still live after the retire")
	}
	if n := rpAudits(t, h, "RETIRED"); n != 1 {
		t.Fatalf("retire audit lines = %d", n)
	}
	// the same proof again: its nonce is spent
	if st, out, body := rpCall(t, h, rpSigned(t, kNew), ok(good)); st != http.StatusConflict || !strings.Contains(out.Results[0].Why, "already used") {
		t.Fatalf("a replayed proof = %d %s", st, body)
	}
	st, lt, body := loginTokenCall(t, h, signedAsk(t, kNew), http.MethodPost, gina)
	if st != http.StatusOK || lt.Machine != "mac-a" {
		t.Fatalf("vouch after the retire = %d %s", st, body)
	}
	// the rate: an asker past it is refused before any proof is read
	RetirePreviousRate = 1
	if st, _, body := rpCall(t, h, rpSigned(t, kNew), ok(rpProof(t, kOld, hub, asker, time.Now()))); st != http.StatusTooManyRequests {
		t.Fatalf("past the rate = %d %s; want 429", st, body)
	}
}

// REPORT-3 F8: a login the vouch door opens on a managed machine is a managed
// node, as the hub's own account road types it; an untyped one it reissues
// takes the machine's role; an untyped machine's stays untyped.
func TestNodeLoginTokenRole(t *testing.T) {
	h := newFleetHarness(t)
	setHubSetting(t, h.srv, trustKey("mac-m"), TrustTrusted)
	setHubSetting(t, h.srv, trustKey("mac-u"), TrustTrusted)
	_, kM := vouchingMachine(t, h, "mac-m-root", "mac-m")
	if err := h.srv.Store.SetEndpointRole("ep_mac-m-root", store.NodeRoleManaged); err != nil {
		t.Fatal(err)
	}
	_, kU := vouchingMachine(t, h, "mac-u-root", "mac-u")
	role := func(id string) string {
		t.Helper()
		et, err := h.srv.Store.EndpointTrustOf(id)
		if err != nil {
			t.Fatal(err)
		}
		return et.Role
	}
	st, out, body := loginTokenCall(t, h, signedAsk(t, kM), http.MethodPost, map[string]string{"login": "gina"})
	if st != http.StatusOK || out.Outcome != "issued" || role(out.EndpointID) != store.NodeRoleManaged {
		t.Fatalf("issued on a managed machine = %d %s, role %q", st, body, role(out.EndpointID))
	}
	// an untyped seat (an older hub's issue) is typed on its reissue
	if err := h.srv.Store.SetEndpointRole(out.EndpointID, ""); err != nil {
		t.Fatal(err)
	}
	st, out2, body := loginTokenCall(t, h, signedAsk(t, kM), http.MethodPost, map[string]string{"login": "gina"})
	if st != http.StatusOK || out2.Outcome != "reissued" || role(out2.EndpointID) != store.NodeRoleManaged {
		t.Fatalf("reissued = %d %s, role %q", st, body, role(out2.EndpointID))
	}
	st, out3, body := loginTokenCall(t, h, signedAsk(t, kU), http.MethodPost, map[string]string{"login": "gina"})
	if st != http.StatusOK || role(out3.EndpointID) != "" {
		t.Fatalf("issued on an untyped machine = %d %s, role %q", st, body, role(out3.EndpointID))
	}
}

// The rate's book keeps no asker whose asks have all expired (#5937 L7).
func TestRetirePreviousRatePrunes(t *testing.T) {
	now := time.Now()
	retirePrevious.Lock()
	retirePrevious.asks = map[string][]time.Time{"ep_gone": {now.Add(-time.Hour)}, "ep_recent": {now.Add(-time.Minute)}}
	retirePrevious.Unlock()
	if !retirePreviousAllow("ep_new", now) {
		t.Fatal("a first ask refused")
	}
	retirePrevious.Lock()
	defer retirePrevious.Unlock()
	if _, ok := retirePrevious.asks["ep_gone"]; ok {
		t.Fatal("an asker whose asks all expired is still in the book")
	}
	if len(retirePrevious.asks["ep_recent"]) != 1 || len(retirePrevious.asks["ep_new"]) != 1 {
		t.Fatalf("book = %v", retirePrevious.asks)
	}
}
