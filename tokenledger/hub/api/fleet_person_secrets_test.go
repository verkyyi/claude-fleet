package api

import (
	"bytes"
	"encoding/json"
	"net/http"
	"strings"
	"testing"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credvault"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/hubseal"
)

// A person's own secrets (fleet secrets).

func secretsCall(t *testing.T, h *harness, method, auth string, body any, query string) (int, map[string]any, string) {
	t.Helper()
	rd := bytes.NewReader(nil)
	if body != nil {
		b, _ := json.Marshal(body)
		rd = bytes.NewReader(b)
	}
	req, _ := http.NewRequest(method, h.http.URL+PersonSecretsPath+query, rd)
	if auth != "" {
		req.Header.Set("Authorization", "Bearer "+auth)
	}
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

// The completion criterion: stored once, sealed; names to the person and the
// operator, values only to the person's own logins on a trusted machine (304
// while current); another person's login and an untrusted machine get none; a
// write on a stale base is refused; bad names and values are refused; every
// write and every hand-out is audited; it goes with its person.
func TestPersonSecretsFollowThePerson(t *testing.T) {
	h, _, n := peerHarness(t) // Alice: alice on mac-e + mac-e-mac-c; Bob: bob on mac-e-mac-c; frank: no one

	// no sealing ⇒ off, never stored in the clear
	h.srv.Vault, h.srv.CredRemote = nil, nil
	if code, _, raw := secretsCall(t, h, http.MethodGet, n["alice5"].token, nil, ""); code != 503 {
		t.Fatalf("no sealer: HTTP %d %s, want 503", code, raw)
	}
	sl, err := hubseal.New(bytes.Repeat([]byte{7}, 32))
	if err != nil {
		t.Fatal(err)
	}
	h.srv.Vault = sl.(*credvault.Vault)

	if code, out, raw := secretsCall(t, h, http.MethodGet, n["alice5"].token, nil, ""); code != 200 || out["version"] != float64(0) {
		t.Fatalf("empty: HTTP %d %s", code, raw)
	}
	// a node token speaks for its owner; the values are never echoed
	set := map[string]any{"base": 0, "set": map[string]string{"github_token": "ghp_exampletoken", "git_email": "a@example.com", "env:CONTEXT7_KEY": "ctx-123"}}
	if code, out, raw := secretsCall(t, h, http.MethodPut, n["alice5"].token, set, ""); code != 200 || out["version"] != float64(1) || strings.Contains(raw, "ghp_") {
		t.Fatalf("put: HTTP %d %s", code, raw)
	}
	// sealed at rest: the row holds no value in the clear
	row, err := h.srv.Store.PersonSecretsOf(pAlice)
	if err != nil || row == nil || bytes.Contains(row.Sealed, []byte("ghp_exampletoken")) {
		t.Fatalf("stored in the clear or missing: %v %+v", err, row)
	}
	// stale base: 409 with the current version
	if code, out, _ := secretsCall(t, h, http.MethodPut, n["alice4"].token, set, ""); code != 409 || out["version"] != float64(1) {
		t.Fatalf("stale put: HTTP %d %v", code, out)
	}
	// names only, to the person (either machine) and the operator
	code, out, raw := secretsCall(t, h, http.MethodGet, n["alice4"].token, nil, "")
	if code != 200 || strings.Contains(raw, "ghp_") || len(out["names"].([]any)) != 3 {
		t.Fatalf("names: HTTP %d %s", code, raw)
	}
	if code, _, raw := secretsCall(t, h, http.MethodGet, viewerToken, nil, "?principal="+pAlice); code != 200 || strings.Contains(raw, "ghp_") {
		t.Fatalf("operator names: HTTP %d %s", code, raw)
	}
	if code, _, raw := secretsCall(t, h, http.MethodGet, viewerToken, nil, "?principal="+pAlice+"&values=1"); code != 403 || strings.Contains(raw, "ghp_") {
		t.Fatalf("operator values: HTTP %d %s, want 403", code, raw)
	}
	if code, _, _ := secretsCall(t, h, http.MethodGet, viewerToken, nil, ""); code != 400 {
		t.Fatalf("operator without a person: HTTP %d, want 400", code)
	}
	// values: untrusted machine refused; trusted gives them, then 304 while current
	putSetting(t, h, NodeTrustPrefix+"mac-e", TrustUntrusted, 200)
	if code, _, raw := secretsCall(t, h, http.MethodGet, n["alice5"].token, nil, "?values=1"); code != 403 || strings.Contains(raw, "ghp_") {
		t.Fatalf("untrusted values: HTTP %d %s, want 403", code, raw)
	}
	putSetting(t, h, NodeTrustPrefix+"mac-e", TrustTrusted, 200)
	code, out, raw = secretsCall(t, h, http.MethodGet, n["alice5"].token, nil, "?values=1")
	items, _ := out["items"].(map[string]any)
	if code != 200 || items["github_token"] != "ghp_exampletoken" || items["env:CONTEXT7_KEY"] != "ctx-123" || out["version"] != float64(1) {
		t.Fatalf("trusted values: HTTP %d %s", code, raw)
	}
	if code, _, _ := secretsCall(t, h, http.MethodGet, n["alice5"].token, nil, "?values=1&have=1"); code != 304 {
		t.Fatalf("have=1: HTTP %d, want 304", code)
	}
	// another person's login on a trusted machine reads only its own (none)
	putSetting(t, h, NodeTrustPrefix+"mac-e-mac-c", TrustTrusted, 200)
	if code, out, raw := secretsCall(t, h, http.MethodGet, n["bob4"].token, nil, "?values=1"); code != 200 || len(out["items"].(map[string]any)) != 0 {
		t.Fatalf("bob reads: HTTP %d %s, want his own empty set", code, raw)
	}
	if code, _, _ := secretsCall(t, h, http.MethodGet, n["bob4"].token, nil, "?principal="+pAlice+"&values=1"); code != 403 {
		t.Fatalf("bob naming alice: HTTP %d, want 403", code)
	}
	// a login bound to no one has none
	if code, _, _ := secretsCall(t, h, http.MethodGet, n["verk5"].token, nil, "?values=1"); code != 404 {
		t.Fatalf("frank: HTTP %d, want 404", code)
	}
	// bad names / values
	for _, bad := range []map[string]string{{"aws_key": "x"}, {"env:lower": "x"}, {"git_name": ""}, {"git_name": "two\nlines"}} {
		if code, _, raw := secretsCall(t, h, http.MethodPut, n["alice5"].token, map[string]any{"base": 1, "set": bad}, ""); code != 400 {
			t.Fatalf("%v: HTTP %d %s, want 400", bad, code, raw)
		}
	}
	// rm, and the operator may write for a named person
	if code, out, raw := secretsCall(t, h, http.MethodPut, viewerToken, map[string]any{"base": 1, "rm": []string{"env:CONTEXT7_KEY"}}, "?principal="+pAlice); code != 200 || out["version"] != float64(2) {
		t.Fatalf("operator rm: HTTP %d %s", code, raw)
	}
	// audited: writes and hand-outs, never a value
	audit, err := h.srv.Store.FleetAuditLog(200)
	if err != nil {
		t.Fatal(err)
	}
	seen := map[string]bool{}
	for _, a := range audit {
		if strings.Contains(a.Outcome, "ghp_") || strings.Contains(a.Outcome, "ctx-123") {
			t.Fatalf("a value in the audit: %+v", a)
		}
		if a.FleetID == pAlice {
			seen[a.Action+" "+strings.SplitN(a.Outcome, " ", 2)[0]] = true
		}
	}
	for _, want := range []string{"person_secrets_put OK", "person_secrets_read OK", "person_secrets_read REFUSED"} {
		if !seen[want] {
			t.Fatalf("no audit %q in %v", want, seen)
		}
	}
	// it goes with its person: a principal the hub no longer knows (the sweep)
	for _, q := range []string{`DELETE FROM fleet_accounts WHERE principal_id = ?`, `DELETE FROM fleet_principals WHERE principal_id = ?`} {
		if _, err := h.srv.Store.DB().Exec(q, pAlice); err != nil {
			t.Fatal(err)
		}
	}
	h.srv.dropOrphanPersonSecrets()
	if row, err := h.srv.Store.PersonSecretsOf(pAlice); err != nil || row != nil {
		t.Fatalf("kept after the person went: %v %+v", err, row)
	}
}
