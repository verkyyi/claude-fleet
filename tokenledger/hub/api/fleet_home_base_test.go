package api

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"net/http"
	"strings"
	"testing"
)

// A person's home base on the hub (claude-fleet#5715, phase 2).

func homeBaseCall(t *testing.T, h *harness, method, token string, body any, query string) (int, map[string]any, string) {
	t.Helper()
	rd := bytes.NewReader(nil)
	if body != nil {
		b, _ := json.Marshal(body)
		rd = bytes.NewReader(b)
	}
	req, _ := http.NewRequest(method, h.http.URL+"/v1/node/home-base"+query, rd)
	asNode(token)(req.Header)
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	var raw bytes.Buffer
	raw.ReadFrom(resp.Body)
	out := map[string]any{}
	_ = json.Unmarshal(raw.Bytes(), &out)
	return resp.StatusCode, out, raw.String()
}

func b64(s string) string { return base64.StdEncoding.EncodeToString([]byte(s)) }

// The completion criterion: one copy per person, read the same from each of
// their machines; a write on a stale version is refused with the current one;
// another person's machine never sees it; a login bound to no one has none; an
// oversized bundle is refused; and the copy goes with its person.
func TestHomeBaseFollowsThePerson(t *testing.T) {
	h, _, n := peerHarness(t) // Alice: alice on mac-e + mac-e-mac-c; Bob: bob on mac-e-mac-c; frank: no one

	if code, out, raw := homeBaseCall(t, h, http.MethodGet, n["alice5"].token, nil, ""); code != 200 || out["version"] != float64(0) {
		t.Fatalf("before any PUT: HTTP %d %s, want version 0", code, raw)
	}
	code, out, raw := homeBaseCall(t, h, http.MethodPut, n["alice5"].token, map[string]any{"base": 0, "bundle": b64("bundle-1"), "host": "mac-d"}, "")
	if code != 200 || out["version"] != float64(1) || out["host"] != "mac-d" {
		t.Fatalf("first PUT: HTTP %d %s, want version 1 from mac-d", code, raw)
	}
	// the other machine reads the same bytes; ?have=1 answers without them
	code, out, raw = homeBaseCall(t, h, http.MethodGet, n["alice4"].token, nil, "")
	if code != 200 || out["version"] != float64(1) || out["bundle"] != b64("bundle-1") {
		t.Fatalf("alice@mac-c reads: HTTP %d %s, want version 1 and the same bundle", code, raw)
	}
	code, out, raw = homeBaseCall(t, h, http.MethodGet, n["alice4"].token, nil, "?have=1")
	if code != 200 || out["unchanged"] != true || out["bundle"] != nil {
		t.Fatalf("have=1: HTTP %d %s, want unchanged and no bundle", code, raw)
	}
	// a write made on version 0 again is stale: 409 with the current version, nothing written
	code, out, raw = homeBaseCall(t, h, http.MethodPut, n["alice4"].token, map[string]any{"base": 0, "bundle": b64("stale")}, "")
	if code != http.StatusConflict || out["version"] != float64(1) {
		t.Fatalf("stale PUT: HTTP %d %s, want 409 naming version 1", code, raw)
	}
	code, out, raw = homeBaseCall(t, h, http.MethodPut, n["alice4"].token, map[string]any{"base": 1, "bundle": b64("bundle-2")}, "")
	if code != 200 || out["version"] != float64(2) || out["host"] != "mac-e-mac-c" {
		t.Fatalf("PUT on version 1: HTTP %d %s, want version 2 from the node's own machine", code, raw)
	}
	// Bob's machine is Bob's: nothing of Alice's
	if code, out, raw := homeBaseCall(t, h, http.MethodGet, n["bob4"].token, nil, ""); code != 200 || out["version"] != float64(0) {
		t.Fatalf("bob@mac-c: HTTP %d %s, want his own version 0", code, raw)
	}
	// a login bound to no one has no home base on the hub
	for _, m := range []string{http.MethodGet, http.MethodPut} {
		if code, _, raw := homeBaseCall(t, h, m, n["verk5"].token, map[string]any{"base": 0, "bundle": b64("x")}, ""); code != http.StatusNotFound || !strings.Contains(raw, "no person for this login") {
			t.Fatalf("frank %s: HTTP %d %s, want 404", m, code, raw)
		}
	}
	// bad bodies
	if code, _, raw := homeBaseCall(t, h, http.MethodPut, n["alice5"].token, map[string]any{"base": 2, "bundle": "%%%"}, ""); code != http.StatusBadRequest {
		t.Fatalf("non-base64 bundle: HTTP %d %s, want 400", code, raw)
	}
	old := homeBaseMax
	homeBaseMax = 8
	defer func() { homeBaseMax = old }()
	if code, _, raw := homeBaseCall(t, h, http.MethodPut, n["alice5"].token, map[string]any{"base": 2, "bundle": b64("0123456789")}, ""); code != http.StatusRequestEntityTooLarge {
		t.Fatalf("oversized bundle: HTTP %d %s, want 413", code, raw)
	}
	homeBaseMax = old

	// the copy goes with its person: a principal the hub no longer knows
	if _, err := h.srv.Store.DB().Exec(`DELETE FROM fleet_accounts WHERE principal_id = ?`, pAlice); err != nil {
		t.Fatal(err)
	}
	if _, err := h.srv.Store.DB().Exec(`DELETE FROM fleet_principals WHERE principal_id = ?`, pAlice); err != nil {
		t.Fatal(err)
	}
	h.srv.dropOrphanHomeBases()
	var left int
	if err := h.srv.Store.DB().QueryRow(`SELECT COUNT(*) FROM fleet_home_bases`).Scan(&left); err != nil || left != 0 {
		t.Fatalf("after Alice is gone: %d home base row(s) (err %v), want 0", left, err)
	}
}
