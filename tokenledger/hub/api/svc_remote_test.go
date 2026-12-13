package api

import (
	"crypto/ed25519"
	"encoding/base64"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate/corestore"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credvault"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/credproxy"
)

// The service door's three credential routes in both wirings (P1 ④'s rule:
// one set of assertions, embedded and with the core on its own) — a
// service's standing pass (/v1/svc/pass, /renew) minted, renewed, used for
// Codex through the central proxy, metered and budgeted, ended with its token
// or its service; a standing pass the hub minted before the switch (a
// migrated row) still used; and the Codex pool lent to another hub
// (/v1/svc/credentials). Remote, the hub holds no vault and no pass key, the
// central proxy calls the core directly with its own signed key (as in the
// cluster after the switch), and every row and ledger line is the core's.

// svcWire is one wiring of the service door.
type svcWire struct {
	h    *harness
	rows *store.Store // where the passes, the ledger and the credential audit live
	call func(t *testing.T, provider, cred string) (int, string)
	core *httptest.Server // remote only: the core's address
	// holdUp (remote only): while set, the fake upstream signals arrived on
	// each request and answers it only once release is closed — a request
	// in flight.
	holdUp func(release, arrived chan struct{})
}

// svcBothWirings runs body once embedded and once with the core on its own.
func svcBothWirings(t *testing.T, body func(t *testing.T, w *svcWire)) {
	t.Run("embedded", func(t *testing.T) {
		r := newCPRig(t)
		if err := r.h.srv.Vault.Put(store.PoolPrincipal, credvault.Claude, "poolcl", credvault.Secret{RefreshToken: "rt-cl", AccountUUID: "89de8cf8-0000-4000-8000-000000000000"}); err != nil {
			t.Fatal(err)
		}
		if err := r.h.srv.Vault.Put(store.PoolPrincipal, credvault.DeepSeek, "ds-pool", credvault.Secret{APIKey: dsKey}); err != nil {
			t.Fatal(err)
		}
		body(t, &svcWire{h: r.h, rows: r.h.srv.Store, call: r.call})
	})
	t.Run("remote", func(t *testing.T) { body(t, svcRemoteWire(t)) })
}

// svcRemoteWire: the hub on a core of its own (remoteCoreVaultSrv) holding
// the pool's Codex, Claude and DeepSeek rows; the hub's vault and pass key gone; a
// central proxy on the core with a narrow, signed proxy key.
func svcRemoteWire(t *testing.T) *svcWire {
	t.Helper()
	h, _, _, _, _ := sessHarness(t)
	core, coreSrv := remoteCoreVaultSrv(t, h, func(v *credvault.Vault) {
		if err := v.Put(store.PoolPrincipal, credvault.Codex, "poolcx", credvault.Secret{RefreshToken: "rt-cx", AccountID: "aid-pool"}); err != nil {
			t.Fatal(err)
		}
		if err := v.Put(store.PoolPrincipal, credvault.Claude, "poolcl", credvault.Secret{RefreshToken: "rt-cl", AccountUUID: "89de8cf8-0000-4000-8000-000000000000"}); err != nil {
			t.Fatal(err)
		}
		if err := v.Put(store.PoolPrincipal, credvault.DeepSeek, "ds-pool", credvault.Secret{APIKey: dsKey}); err != nil {
			t.Fatal(err)
		}
	})
	h.srv.Vault, h.srv.SessionCredKey = nil, nil // the hub holds neither (the core does)

	pub, priv, _ := ed25519.GenerateKey(nil)
	now := time.Now()
	if err := core.PutCredgateCaller(corestore.Caller{ID: "credproxy", PublicKey: base64.StdEncoding.EncodeToString(pub),
		Scopes: []string{credgate.ScopeProxy}, Enabled: true}, now); err != nil {
		t.Fatal(err)
	}
	key, _, err := credgate.MintCallerKey(core, "credproxy", nil, now)
	if err != nil {
		t.Fatal(err)
	}
	var mu sync.Mutex
	type upHold struct{ release, arrived chan struct{} }
	var hold atomic.Pointer[upHold]
	up := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		_, _ = io.Copy(io.Discard, req.Body)
		if hd := hold.Load(); hd != nil {
			select {
			case hd.arrived <- struct{}{}:
			default:
			}
			<-hd.release
		}
		mu.Lock()
		defer mu.Unlock()
		_, _ = io.WriteString(w, `{"model":"gpt-5","content":[{"type":"text","text":"PONG"}],"usage":{"input_tokens":100,"cache_read_input_tokens":9000,"output_tokens":50}}`)
	}))
	t.Cleanup(up.Close)
	p, err := credproxy.New(credproxy.Config{
		Resolver: &credproxy.HubResolver{URL: coreSrv.URL, Token: key,
			Signer: &credproxy.CoreSigner{Caller: "credproxy", Audience: "credgate-test", Key: priv}},
		Direct: true, AnthropicURL: up.URL, CodexURL: up.URL, DeepSeekURL: up.URL, CacheTTL: cpCacheTTL, StaleFor: time.Minute,
		Audit: func(string) {},
	})
	if err != nil {
		t.Fatal(err)
	}
	proxy := httptest.NewServer(p.Handler())
	t.Cleanup(proxy.Close)
	call := func(t *testing.T, provider, cred string) (int, string) {
		t.Helper()
		req, _ := http.NewRequest(http.MethodPost, proxy.URL+cpPath(provider), strings.NewReader(`{"input":"PING"}`))
		req.Header.Set("Authorization", "Bearer "+cred)
		res, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		defer res.Body.Close()
		b, _ := io.ReadAll(res.Body)
		return res.StatusCode, string(b)
	}
	return &svcWire{h: h, rows: core, call: call, core: coreSrv,
		holdUp: func(release, arrived chan struct{}) { hold.Store(&upHold{release, arrived}) }}
}

// TestSvcStandingPassBothWirings: /v1/svc/pass and /renew, and the pass in
// use, the same in both wirings.
func TestSvcStandingPassBothWirings(t *testing.T) {
	svcBothWirings(t, func(t *testing.T, w *svcWire) {
		h := w.h
		a := svcStandingSetup(t, h, "xiaoerge", "pass:issue")
		out := svcPassMint(t, h, a, nil)
		pa, id := out["cred"].(string), out["id"].(string)
		if out["principal_id"] != "svc:xiaoerge" || out["worker_id"] != "svc-standing/xiaoerge" || out["machine"] != "svc-standing" {
			t.Fatalf("answer %v", out)
		}
		if ps, _ := out["providers"].([]any); len(ps) != 1 || ps[0] != credvault.Codex {
			t.Fatalf("providers %v; a standing pass is codex only", out["providers"])
		}
		if exp, _ := time.Parse(time.RFC3339, out["expires_at"].(string)); time.Until(exp) > SessionCredTTL || time.Until(exp) < SessionCredTTL-time.Minute {
			t.Fatalf("default life until %v", exp)
		}
		// the row is where the passes live, held to the token that minted it
		prefix, _ := svcTokenPrefix(a)
		row, err := w.rows.SessionCredByID(id)
		if err != nil || row.WorkerKey != "fcs:"+prefix || row.Machine != "svc-standing" || row.PrincipalID != "svc:xiaoerge" {
			t.Fatalf("the pass's row: %+v %v", row, err)
		}
		if w.rows != h.srv.Store {
			if _, err := h.srv.Store.SessionCredByID(id); err == nil {
				t.Fatal("with the core on its own the hub wrote the pass's row")
			}
		}
		c, why := h.srv.parseSessionPass(pa, time.Now())
		if c == nil || why != "" || c.Svc != "xiaoerge" || c.Tenant != "" || c.Run != "" {
			t.Fatalf("claims %+v %q", c, why)
		}
		valid := func(cred string) bool {
			v, _ := h.srv.verifySessionCred(cred, "", credvault.Codex, false, time.Now())
			return v.Valid
		}
		if !valid(pa) {
			t.Fatal("a fresh standing pass does not verify")
		}
		if v, _ := h.srv.verifySessionCred(pa, "", credvault.Claude, true, time.Now()); v.Valid {
			t.Fatal("a standing pass covers claude")
		}
		for _, bad := range []any{
			map[string]any{"providers": []string{"claude"}},
			map[string]any{"ttl_seconds": 60},
		} {
			if st, o := svcDo(t, h, http.MethodPost, SvcPassPath, a, bad); st != http.StatusBadRequest {
				t.Errorf("%v → %d %v; want 400", bad, st, o)
			}
		}
		short := svcPassMint(t, h, a, map[string]any{"ttl_seconds": 600})
		if exp, _ := time.Parse(time.RFC3339, short["expires_at"].(string)); time.Until(exp) > 10*time.Minute {
			t.Fatalf("ttl_seconds 600 → until %v", exp)
		}
		if !svcAudited(t, h, "svc.pass.issue", "ok") {
			t.Error("no svc.pass.issue audit row")
		}

		// used: Codex through the central proxy, metered under the service
		if st, body := w.call(t, credvault.Codex, pa); st != http.StatusOK {
			t.Fatalf("the standing pass's codex call → %d %s", st, body)
		}
		if st, _ := w.call(t, credvault.Claude, pa); st == http.StatusOK {
			t.Fatal("a standing pass reached claude through the proxy")
		}
		metered := func() int64 {
			rows, err := w.rows.SvcUsageSince("svc:xiaoerge", "", time.Now().Add(-time.Hour), time.Time{})
			if err != nil {
				t.Fatal(err)
			}
			var n int64
			for _, x := range rows {
				n += x.Tokens()
			}
			return n
		}
		waitFor(t, 3*time.Second, "the call metered under svc:xiaoerge", func() bool { return metered() == 150 })

		// renewed: the same pass, by its own service only; lapsed inside the grace
		other := svcStandingSetup(t, h, "other", "pass:issue")
		st, re := svcDo(t, h, http.MethodPost, SvcPassRenewPath, a, map[string]string{"cred": pa})
		if st != http.StatusOK || re["id"] != id || re["cred"] == "" {
			t.Fatalf("renew: %d %v", st, re)
		}
		if st, o := svcDo(t, h, http.MethodPost, SvcPassRenewPath, other, map[string]string{"cred": pa}); st != http.StatusNotFound {
			t.Fatalf("another service renewed it: %d %v", st, o)
		}
		if !svcAudited(t, h, "svc.pass.renew", "ok") {
			t.Error("no svc.pass.renew audit row")
		}
		if _, err := w.rows.RenewSessionCred(id, time.Now().Add(-time.Hour), time.Now(), time.Now().Add(-48*time.Hour)); err != nil {
			t.Fatal(err)
		}
		h.srv.cred().ForgetPass("")
		st, re = svcDo(t, h, http.MethodPost, SvcPassRenewPath, a, map[string]string{"cred": re["cred"].(string)})
		if st != http.StatusOK {
			t.Fatalf("a lapsed pass inside the grace: %d %v", st, re)
		}
		pa = re["cred"].(string)

		// a token issued just now mints a pass that holds (its document
		// reaches the core with the mint, not at the next reconcile)
		b := svcIssue(t, h, "xiaoerge")
		pb := svcPassMint(t, h, b, nil)["cred"].(string)
		if !valid(pb) {
			t.Fatal("a pass minted with a token issued just now does not verify")
		}
		if st, body := w.call(t, credvault.Codex, pb); st != http.StatusOK {
			t.Fatalf("the new token's pass through the proxy → %d %s", st, body)
		}

		// ended with its token, then with its service; back with it
		if st, o := svcAdmin(t, h, SvcAdminRequest{Op: "revoke", Prefix: prefix, Reason: "rotated"}); st != http.StatusOK {
			t.Fatalf("revoke: %d %v", st, o)
		}
		// the central proxy says no once its own answer cache is out
		// (cpCacheTTL here; 30 s in the cluster, the same in both wirings) —
		// asked first, before anything on the hub could tell the core: the
		// revoke itself told it (and dropped its verify cache)
		svcProxyRefuses(t, w, pa, "the revoked token's pass")
		if valid(pa) {
			t.Fatal("the revoked token's pass still verifies")
		}
		if !valid(pb) {
			t.Fatal("the other token's pass stopped with it")
		}
		if st, _ := svcDo(t, h, http.MethodPost, SvcPassRenewPath, b, map[string]string{"cred": pa}); st != http.StatusForbidden {
			t.Fatalf("the revoked token's pass renewed: %d", st)
		}
		if st, o := svcAdmin(t, h, SvcAdminRequest{Op: "disable", Principal: "svc:xiaoerge"}); st != http.StatusOK {
			t.Fatalf("disable: %d %v", st, o)
		}
		svcProxyRefuses(t, w, pb, "a disabled service's pass")
		if valid(pb) {
			t.Fatal("a disabled service's pass still verifies")
		}
		if st, o := svcAdmin(t, h, SvcAdminRequest{Op: "enable", Principal: "svc:xiaoerge"}); st != http.StatusOK {
			t.Fatalf("enable: %d %v", st, o)
		}
		if !valid(pb) {
			t.Fatal("enabled again, the live token's pass does not verify")
		}

		// over the service's budget: the mint is refused
		putSetting(t, h, SvcBudgetPrefix+"xiaoerge", "day=150", http.StatusOK)
		if st, o := svcDo(t, h, http.MethodPost, SvcPassPath, b, nil); st != http.StatusTooManyRequests || o["error_code"] != SvcErrQuotaExceeded {
			t.Fatalf("mint over budget: %d %v", st, o)
		}

		// no allowlist: refused, nothing minted
		bare := svcSetup(t, h, "bare", "pass:issue")
		if st, o := svcDo(t, h, http.MethodPost, SvcPassPath, bare, nil); st != http.StatusForbidden || o["error_code"] != "no_credential" {
			t.Fatalf("no allowlist: %d %v", st, o)
		}
	})
}

// TestSvcStandingPassFromBefore (the svc:ack failure of the cloud switch): a
// standing pass the hub minted with a service token before the switch — its
// row as the migration copies it, worker key fcs:<prefix> — still resolves
// Codex through the proxy, and ends with its token.
func TestSvcStandingPassFromBefore(t *testing.T) {
	svcBothWirings(t, func(t *testing.T, w *svcWire) {
		h := w.h
		tok := svcStandingSetup(t, h, "ack", "pass:issue")
		prefix, _ := svcTokenPrefix(tok)
		now := time.Now().Truncate(time.Second)
		id := "sc_from_before_" + strings.Repeat("0", 8)
		if err := w.rows.AddSessionCred(store.SessionCred{ID: id, PrincipalID: "svc:ack", WorkerID: "svc-standing/ack",
			WorkerKey: "fcs:" + prefix, Machine: "svc-standing", Providers: []string{credvault.Codex},
			IssuedAt: now, ExpiresAt: now.Add(time.Hour)}); err != nil {
			t.Fatal(err)
		}
		if err := h.srv.PushCredDocs(t.Context()); err != nil && w.rows != h.srv.Store {
			t.Fatal(err)
		}
		pass, err := h.srv.cred().SignPass(credgate.PassClaims{V: 1, ID: id, Principal: "svc:ack", WorkerID: "svc-standing/ack",
			Machine: "svc-standing", Providers: []string{credvault.Codex}, Iat: now.Unix(), Exp: now.Add(time.Hour).Unix(), Svc: "ack"})
		if err != nil {
			t.Fatal(err)
		}
		if st, body := w.call(t, credvault.Codex, pass); st != http.StatusOK {
			t.Fatalf("a standing pass from before the switch → %d %s", st, body)
		}
		if st, re := svcDo(t, h, http.MethodPost, SvcPassRenewPath, tok, map[string]string{"cred": pass}); st != http.StatusOK || re["id"] != id {
			t.Fatalf("renewing a standing pass from before the switch: %d %v", st, re)
		}
		if st, o := svcAdmin(t, h, SvcAdminRequest{Op: "revoke", Prefix: prefix, Reason: "rotated"}); st != http.StatusOK {
			t.Fatalf("revoke: %d %v", st, o)
		}
		if v, _ := h.srv.verifySessionCred(pass, "", credvault.Codex, false, time.Now()); v.Valid || !v.Revoked {
			t.Fatalf("the revoked token's pass from before the switch: %+v", v)
		}
	})
}

// TestSvcCredentialsBothWirings: the Codex pool lent to another hub, the
// same in both wirings — only shared-pool Codex, the allowlist, the pause,
// no refresh token, the audit, a borrower's refusal recorded.
func TestSvcCredentialsBothWirings(t *testing.T) {
	svcBothWirings(t, func(t *testing.T, w *svcWire) {
		h := w.h
		other := svcStandingSetup(t, h, "xiaoerge", "pass:issue")
		if st, _ := svcDo(t, h, http.MethodPost, SvcCredentialsPath, other, nil); st != http.StatusForbidden {
			t.Fatalf("without creds:lease: %d", st)
		}
		tok := svcSetup(t, h, "internal-hub", "creds:lease")
		st, out := svcDo(t, h, http.MethodPost, SvcCredentialsPath, tok, nil)
		if st != http.StatusOK || len(out["credentials"].([]any)) != 0 || len(out["withdrawn"].([]any)) != 1 {
			t.Fatalf("no allowlist: %d %v", st, out)
		}
		if err := h.srv.Store.SetFleetSetting(credUserKey("svc:internal-hub"), `"*"`, time.Now()); err != nil {
			t.Fatal(err)
		}
		if err := h.srv.Store.SetFleetSetting(PoolPausedPrefix+"poolcx", "on", time.Now()); err != nil {
			t.Fatal(err)
		}
		st, out = svcDo(t, h, http.MethodPost, SvcCredentialsPath, tok, map[string]any{"accounts": []string{"poolcx"}})
		creds, _ := out["credentials"].([]any)
		if st != http.StatusOK || len(creds) != 1 {
			t.Fatalf("lend: %d %v", st, out)
		}
		c := creds[0].(map[string]any)
		acc, _ := c["access"].(map[string]any)
		if c["paused"] != true || c["provider"] != credvault.Codex || c["account"] != "poolcx" || acc == nil || acc["access_token"] == "" || c["error"] != nil {
			t.Fatalf("lent %v", c)
		}
		if _, has := acc["refresh_token"]; has {
			t.Fatal("a refresh token was lent")
		}
		st, out = svcDo(t, h, http.MethodPost, SvcCredentialsPath, tok, map[string]any{"accounts": []string{"poolcl"}})
		if st != http.StatusOK || len(out["credentials"].([]any)) != 0 {
			t.Fatalf("claude lent: %v", out)
		}
		rows, err := w.rows.CredAuditLog("svc:internal-hub", 10)
		if err != nil || len(rows) == 0 || rows[0].Action != store.CredIssue {
			t.Fatalf("audit %+v %v", rows, err)
		}
		fp := credvault.AccessFingerprint(acc["access_token"].(string))
		if st, _ := svcDo(t, h, http.MethodPost, SvcCredentialsPath, tok, map[string]any{
			"upstream_rejected": []map[string]string{{"provider": credvault.Codex, "account": "poolcx", "fingerprint": fp, "error": "token_revoked"}},
		}); st != http.StatusOK {
			t.Fatalf("reject: %d", st)
		}
		log, _ := w.rows.CredAuditLog("", 50)
		seen := false
		for _, a := range log {
			seen = seen || a.Action == store.CredUpstreamRejected && a.Account == "poolcx"
		}
		if !seen {
			t.Fatal("the borrower's refusal was not recorded")
		}
	})
}

// TestCredgateSvcCheck: the cutover's service check (ccquota credgate
// svc-check), run as the CLI runs it — a bare Server on the hub's database
// and the core — through the hub's own routes: a service in use that mints
// standing passes is issued one, has it renewed, resolved by the core to a
// Codex access, and revoked; a lender is really lent the pool's Codex; a
// standing pass the hub holds no more (its token gone) and the core refuses
// too is ok; a service with no allowlist of its own is a skip (the hub
// refuses it in either wiring); a standing pass the core holds while the hub
// does not (a revoke the core never heard of) is a FAIL; a service nobody
// used is not asked. Embedded it refuses: nothing to check.
func TestCredgateSvcCheck(t *testing.T) {
	r := newCPRig(t)
	if _, err := r.h.srv.CredgateSvcCheck(t.Context(), time.Now(), SvcCheckOptions{}); err == nil {
		t.Fatal("an embedded hub ran the check")
	}
	w := svcRemoteWire(t)
	h := w.h
	now := time.Now().Truncate(time.Second)
	used := func(tok string) {
		prefix, _ := svcTokenPrefix(tok)
		if err := h.srv.Store.TouchSvcToken(prefix, now); err != nil {
			t.Fatal(err)
		}
	}
	used(svcStandingSetup(t, h, "xiaoerge", "pass:issue"))
	used(svcSetup(t, h, "bare", "pass:issue")) // no allowlist of its own
	used(svcStandingSetup(t, h, "internal-hub", "creds:lease"))
	used(svcSetup(t, h, "bare-lender", "creds:lease")) // no allowlist: every row withheld
	svcStandingSetup(t, h, "idle", "pass:issue")       // never used: not asked
	ack := svcStandingSetup(t, h, "ack", "pass:issue")
	used(ack)
	ackPrefix, _ := svcTokenPrefix(ack)
	// a quiet service (not in use, so no route of the check pushes its
	// document) whose token the hub alone will have revoked
	quiet := svcStandingSetup(t, h, "quiet", "pass:issue")
	quietPrefix, _ := svcTokenPrefix(quiet)
	for _, row := range []struct{ id, principal, key string }{
		{"sc_before_held", "svc:ack", "fcs:" + ackPrefix},
		{"sc_before_gone", "svc:ack", "fcs:fcsgone0"},
		{"sc_split", "svc:quiet", "fcs:" + quietPrefix},
	} {
		if err := w.rows.AddSessionCred(store.SessionCred{ID: row.id, PrincipalID: row.principal, WorkerID: "svc-standing/" + strings.TrimPrefix(row.principal, "svc:"),
			WorkerKey: row.key, Machine: "svc-standing", Providers: []string{credvault.Codex},
			IssuedAt: now, ExpiresAt: now.Add(time.Hour)}); err != nil {
			t.Fatal(err)
		}
	}
	if err := h.srv.PushCredDocs(t.Context()); err != nil {
		t.Fatal(err)
	}
	// revoked on the hub's database alone: the core's document still has it live
	if _, err := h.srv.Store.RevokeSvcToken(quietPrefix, now); err != nil {
		t.Fatal(err)
	}
	// as the CLI builds it: the database and the core, nothing else
	cli := &Server{Store: h.srv.Store, CredRemote: h.srv.CredRemote}
	if err := cli.CredRemoteInit(); err != nil {
		t.Fatal(err)
	}
	before, _ := w.rows.SessionCreds(false, time.Now(), 1000)
	lines, err := cli.CredgateSvcCheck(t.Context(), time.Now(), SvcCheckOptions{})
	if err != nil {
		t.Fatal(err)
	}
	got := map[string]SvcCheckLine{}
	for _, l := range lines {
		t.Log(l.String())
		got[l.Principal+" "+l.What] = l
	}
	type want struct{ ok, skip bool }
	wants := map[string]want{
		"svc:xiaoerge standing pass":           {ok: true},
		"svc:ack standing pass":                {ok: true},
		"svc:ack standing pass sc_before_held": {ok: true},
		"svc:ack standing pass sc_before_gone": {ok: true},
		"svc:quiet standing pass sc_split":     {},
		"svc:bare-lender lend codex":           {skip: true},
		"svc:bare standing pass":               {skip: true},
		"svc:internal-hub lend codex":          {ok: true},
	}
	for k, wt := range wants {
		if l, seen := got[k]; !seen || l.OK != wt.ok || l.Skip != wt.skip {
			t.Errorf("%s: %+v (seen %v), want ok=%v skip=%v", k, l, seen, wt.ok, wt.skip)
		}
	}
	if len(got) != len(wants) {
		t.Errorf("%d lines, want %d", len(got), len(wants))
	}
	// through the routes: the issue and the renew are the service's audit
	// lines, the lend a credential audit row on the core
	for _, a := range []string{"svc.pass.issue", "svc.pass.renew"} {
		if !svcAudited(t, h, a, "ok") {
			t.Errorf("no %s audit: the check did not go through the route", a)
		}
	}
	// the check's passes: revoked on the core by svc-check, no line of a later run
	after, _ := w.rows.SessionCreds(false, time.Now(), 1000)
	had := map[string]bool{}
	for _, row := range before {
		had[row.ID] = true
	}
	checks := 0
	for _, row := range after {
		if had[row.ID] {
			continue
		}
		checks++
		if row.RevokedAt == nil {
			t.Errorf("check pass %s left live", row.ID)
		}
	}
	if checks != 2 {
		t.Errorf("%d check passes, want 2 (xiaoerge, ack)", checks)
	}
	if lines2, _ := cli.CredgateSvcCheck(t.Context(), time.Now(), SvcCheckOptions{}); len(lines2) != len(lines) {
		t.Errorf("a second run: %d lines, want %d", len(lines2), len(lines))
	}
}

// TestCredgateSvcCheckAsksSomeone: a check that asked no service FAILs —
// every service idle, disabled or without a live token is exactly the case
// where the switch would have gone through unasked — unless AllowNone says a
// hub with no service traffic is expected.
func TestCredgateSvcCheckAsksSomeone(t *testing.T) {
	w := svcRemoteWire(t)
	h := w.h
	svcStandingSetup(t, h, "idle", "pass:issue") // never used
	lines, err := h.srv.CredgateSvcCheck(t.Context(), time.Now(), SvcCheckOptions{})
	if err != nil {
		t.Fatal(err)
	}
	failed := 0
	for _, l := range lines {
		t.Log(l.String())
		if l.Failed() {
			failed++
		}
	}
	if failed != 1 {
		t.Fatalf("nobody asked: %d failed lines, want 1", failed)
	}
	lines, err = h.srv.CredgateSvcCheck(t.Context(), time.Now(), SvcCheckOptions{AllowNone: true})
	if err != nil {
		t.Fatal(err)
	}
	for _, l := range lines {
		if l.Failed() {
			t.Fatalf("--allow-none: %s", l)
		}
	}
}

// svcProxyRefuses waits out the proxy's answer cache, then expects a 403 for
// cred's Codex call.
func svcProxyRefuses(t *testing.T, w *svcWire, cred, what string) {
	t.Helper()
	deadline := time.Now().Add(cpCacheTTL + 5*time.Second)
	for {
		st, body := w.call(t, credvault.Codex, cred)
		if st == http.StatusForbidden {
			return
		}
		if time.Now().After(deadline) {
			t.Fatalf("%s through the proxy → %d %s after its cache", what, st, body)
		}
		time.Sleep(250 * time.Millisecond)
	}
}

// TestSvcDoorCoreDown: with the core on its own and not answering, the
// service door's three routes say 503 credgate_unavailable — never a 500
// with a bare error — and an admin revoke says the core was not told
// (credgate_not_told) instead of 200; "push" retries it once the core is
// back, and the revoked token's pass then ends there.
func TestSvcDoorCoreDown(t *testing.T) {
	w := svcRemoteWire(t)
	h := w.h
	a := svcStandingSetup(t, h, "downsvc", "pass:issue creds:lease")
	out := svcPassMint(t, h, a, nil)
	pa := out["cred"].(string)
	prefix, _ := svcTokenPrefix(a)

	coreDown(t, w.core.URL, true)
	for _, c := range []struct {
		path string
		body any
	}{{SvcPassPath, nil}, {SvcPassRenewPath, map[string]string{"cred": pa}}, {SvcCredentialsPath, nil}} {
		st, o := svcDo(t, h, http.MethodPost, c.path, a, c.body)
		if st != http.StatusServiceUnavailable || o["error_code"] != "credgate_unavailable" {
			t.Errorf("%s with the core down → %d %v; want 503 credgate_unavailable", c.path, st, o)
		}
	}
	if st, o := svcAdmin(t, h, SvcAdminRequest{Op: "revoke", Prefix: prefix, Reason: "core down"}); st != http.StatusServiceUnavailable || o["error_code"] != "credgate_not_told" {
		t.Fatalf("revoke with the core down → %d %v; want 503 credgate_not_told", st, o)
	}
	coreDown(t, w.core.URL, false)
	if st, o := svcAdmin(t, h, SvcAdminRequest{Op: "push", Principal: "downsvc"}); st != http.StatusOK {
		t.Fatalf("push with the core back → %d %v", st, o)
	}
	if v, _ := h.srv.verifySessionCred(pa, "", credvault.Codex, false, time.Now()); v.Valid {
		t.Fatal("pushed, the revoked token's pass still verifies on the core")
	}
}

// TestSvcStandingDocPrunes: the pushed document leaves out a token that ended
// longer than a pass lives before the service's latest token event — its
// passes are over, and a missing prefix is refused as an ended one is — and
// keeps a live one and one that ended lately (#5924 review).
func TestSvcStandingDocPrunes(t *testing.T) {
	h := newCPRig(t).h
	st := h.srv.Store
	if _, err := SvcCreate(st, "rotates", "pass:issue", "test", time.Now()); err != nil {
		t.Fatal(err)
	}
	long := time.Now().Add(-3 * SessionCredTTL)
	_, old, err := SvcIssue(st, "svc:rotates", 30, "test", long)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := st.RevokeSvcToken(old.Prefix, long.Add(time.Minute)); err != nil {
		t.Fatal(err)
	}
	_, lately, err := SvcIssue(st, "svc:rotates", 30, "test", time.Now().Add(-time.Hour))
	if err != nil {
		t.Fatal(err)
	}
	if _, err := st.RevokeSvcToken(lately.Prefix, time.Now().Add(-30*time.Minute)); err != nil {
		t.Fatal(err)
	}
	_, live, err := SvcIssue(st, "svc:rotates", 30, "test", time.Now())
	if err != nil {
		t.Fatal(err)
	}
	doc, err := h.srv.svcStandingDoc("svc:rotates")
	if err != nil || doc == nil {
		t.Fatal(doc, err)
	}
	if _, ok := doc.Tokens[old.Prefix]; ok {
		t.Error("a token that ended long ago is still in the document")
	}
	for _, p := range []string{lately.Prefix, live.Prefix} {
		if _, ok := doc.Tokens[p]; !ok {
			t.Errorf("token %s is missing", p)
		}
	}
	again, _ := h.srv.svcStandingDoc("svc:rotates")
	if jsonText(again) != jsonText(doc) {
		t.Error("the same rows gave another document")
	}
}
