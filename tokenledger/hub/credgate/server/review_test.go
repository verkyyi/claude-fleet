package server

import (
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
)

// TestJTIWord (⑤b review): a claim's nonce outside base64url — a NUL, a
// space, a slash, a byte past ASCII — is refused 401 claims_malformed before
// the replay table is asked; base64url and hex pass.
func TestJTIWord(t *testing.T) {
	r := newRig(t)
	w := r.caller(t, "hub", credgate.AllScopes, hubSubjects, nil)
	path := "/v1/gw/revocations/list"
	for _, j := range []string{"a\x00b", "a b", "a/b", "a.b", "é", "a\nref=deadbeef"} {
		if code, out := r.do(t, w, req{path: path, jti: j}); code != http.StatusUnauthorized || out["code"] != credgate.ClaimsMalformed {
			t.Errorf("jti %q: %d %v; want 401 %s", j, code, out, credgate.ClaimsMalformed)
		}
	}
	if n, err := r.st.CredgateSeenCounts("jti:", r.clk.now()); err != nil || len(n) != 0 {
		t.Fatalf("a refused nonce reached the replay table: %v %v", n, err)
	}
	for _, j := range []string{"AbC-_09", "0123456789abcdef0123456789abcdef"} {
		if code, out := r.do(t, w, req{path: path, jti: j}); code != http.StatusOK {
			t.Errorf("jti %q: %d %v; want 200", j, code, out)
		}
	}
}

// TestLogOneLine (⑤b review): a path, a key's words or an error that carries
// a newline never forges a line in the core's log — the TLS refusal logs any
// path; an encoded %0a and a raw one stay inside the line they are on.
func TestLogOneLine(t *testing.T) {
	r := newRig(t)
	trusted, _ := ParseCIDRs("192.0.2.0/24")
	srv := New(Config{ID: coreID, Store: r.st, Vault: r.vault, SessionKey: make([]byte, 32), Logf: r.log.logf, Now: r.clk.now,
		TLSForwarded: true, TrustedProxies: trusted})
	for _, target := range []string{"/v1/gw/x%0Acredgate:%20ref=deadbeef%20forged", "/v1/gw/x%0D%0Acredgate:%20ref=deadbeef"} {
		req := httptest.NewRequest(http.MethodPost, target, nil)
		req.RemoteAddr = "198.51.100.1:5000"
		rec := httptest.NewRecorder()
		srv.ServeHTTP(rec, req)
		if rec.Code != http.StatusForbidden {
			t.Fatalf("%s: %d; want 403 %s", target, rec.Code, TLSNotForwarded)
		}
	}
	if oneLine("a\nb\r\x00c…\"") != `a\nb\r\x00c…\"` {
		t.Fatalf("oneLine: %q", oneLine("a\nb\r\x00c…\""))
	}
	for _, line := range strings.Split(strings.TrimSpace(r.log.String()), "\n") {
		if !strings.HasPrefix(line, "credgate: ") || strings.HasPrefix(line, "credgate: ref=deadbeef") {
			t.Fatalf("a forged line in the core's log: %q\n%s", line, r.log.String())
		}
	}
	if !strings.Contains(r.log.String(), `\ncredgate: ref=deadbeef`) {
		t.Fatalf("the refusal's path is not in its line, escaped:\n%s", r.log.String())
	}
}
