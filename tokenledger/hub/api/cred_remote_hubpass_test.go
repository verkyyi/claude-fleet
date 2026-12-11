package api

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"encoding/base64"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate/corestore"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate/server"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credvault"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/control"
)

// remoteCoreVault is remoteCore with a vault (a core that holds sources): the
// hub as its full-range caller, seed run on the core's vault before the hub
// pushes its documents.
func remoteCoreVault(t *testing.T, h *harness, seed func(v *credvault.Vault)) *store.Store {
	t.Helper()
	st, _ := remoteCoreVaultSrv(t, h, seed)
	return st
}

// remoteCoreVaultSrv is remoteCoreVault with the core's server (to stop it).
func remoteCoreVaultSrv(t *testing.T, h *harness, seed func(v *credvault.Vault)) (*store.Store, *httptest.Server) {
	t.Helper()
	st, err := store.Open(filepath.Join(t.TempDir(), "core.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { st.Close() })
	if err := st.EnsureNodes(); err != nil {
		t.Fatal(err)
	}
	pub, priv, _ := ed25519.GenerateKey(nil)
	now := time.Now()
	if err := st.PutCredgateCaller(corestore.Caller{ID: "hub", PublicKey: base64.StdEncoding.EncodeToString(pub),
		Scopes: credgate.AllScopes, Subjects: credgate.FullRangeSubjects, Enabled: true}, now); err != nil {
		t.Fatal(err)
	}
	key, _, err := credgate.MintCallerKey(st, "hub", nil, now)
	if err != nil {
		t.Fatal(err)
	}
	sealer, _ := credvault.NewSealer(e2eSealKey)
	vault := &credvault.Vault{Store: st, Sealer: sealer, Refresher: &stubRefresher{}}
	if seed != nil {
		seed(vault)
	}
	gate := &coreGate{next: server.New(server.Config{ID: "credgate-test", Store: st, Vault: vault,
		SessionKey: h.srv.SessionCredKey, Logf: t.Logf})}
	core := httptest.NewServer(gate)
	coreGates.Store(core.URL, gate)
	t.Cleanup(func() { coreGates.Delete(core.URL); core.Close() })
	rem, err := credgate.NewRemote(credgate.RemoteConfig{URL: core.URL, Key: key, CallerID: "hub", SignKey: priv, Audience: "credgate-test",
		Retries: -1, Timeout: 2 * time.Second, Logf: t.Logf})
	if err != nil {
		t.Fatal(err)
	}
	h.http.Close()
	h.srv.CredRemote = rem
	h.http = httptest.NewServer(h.srv.Handler())
	if err := h.srv.PushCredDocs(context.Background()); err != nil {
		t.Fatal(err)
	}
	return st, core
}

// TestRemoteHubPass (CRED-GATEWAY.md §5.8's blocker, closed in ⑤a): with a
// remote core the task runner's turn pass and a service run's pass are the
// core's — minted by MintPass (the row in the core's database, none in the
// hub's), on the core's clock, verified, read back and revoked through the
// Core; a service run's pass carries its service, tenant and run. Both are
// used too: the proxy's resolve, asked of the hub, is the core's — the turn on
// the person's source, the run on the service's, held to p:svc:livepage and
// svc:livepage's budget as the hub pushed them (a write on the hub reaches the
// core before its 200), refused once revoked.
func TestRemoteHubPass(t *testing.T) {
	h, ops, tok := svcEnvRig(t)
	ref, tk := svcStarted(t, h, ops, tok, "space:ws:1", "e1")
	core := remoteCoreVault(t, h, func(v *credvault.Vault) {
		exp := time.Now().Add(365 * 24 * time.Hour)
		if err := v.Put("svc:livepage", credvault.Claude, "test-account", credvault.Secret{SetupToken: "sk-ant-oat01-core", ExpiresAt: &exp}); err != nil {
			t.Fatal(err)
		}
		if err := v.Put("gh:1005", credvault.Claude, "own", credvault.Secret{SetupToken: "sk-ant-oat01-core-own", ExpiresAt: &exp}); err != nil {
			t.Fatal(err)
		}
	})
	now := time.Now()
	h.srv.CredProxyToken = cpToken

	// the task runner's turn: the core's row, the hub's table untouched
	deadline := now.Add(10 * time.Minute)
	pass, id, err := h.srv.runnerPass(store.RunnerTask{ID: 1, Principal: "gh:1005", Agent: "claude", DeadlineAt: &deadline}, now)
	if err != nil || pass == "" || id == "" {
		t.Fatalf("runner pass with a remote core: %q %q %v", pass, id, err)
	}
	if _, err := h.srv.Store.SessionCredByID(id); err == nil {
		t.Fatal("the hub wrote the runner pass's row")
	}
	row, err := core.SessionCredByID(id)
	if err != nil || row.PrincipalID != "gh:1005" || row.Machine != taskRunnerMachine || row.WorkerID != taskRunnerWorkerPrefix+(store.RunnerTask{ID: 1}).Ref() ||
		strings.Join(row.Providers, ",") != "claude" {
		t.Fatalf("the core's row: %+v %v", row, err)
	}
	if max := deadline.Add(taskRunnerPassGrace + 2*time.Second); row.ExpiresAt.After(max) {
		t.Errorf("the runner pass outlives the turn: %s > %s", row.ExpiresAt, max)
	}
	if v, _ := h.srv.cred().VerifyPass(pass, "", credvault.Claude, true, time.Now()); !v.Valid || v.Principal != "gh:1005" {
		t.Fatalf("the runner pass does not verify: %+v", v)
	}
	if ep := h.srv.cred().PassEndpoint(id, time.Now()); ep != credgate.TaskRunnerEndpoint {
		t.Errorf("the runner pass's policy endpoint: %q", ep)
	}
	// used: the proxy's resolve of the turn's pass is the core's, on the
	// person's own source
	var ro map[string]any
	if code := cpPost(t, h, map[string]any{"cred": pass, "provider": "claude"}, &ro); code != http.StatusOK || ro["valid"] != true ||
		ro["principal"] != "gh:1005" || ro["access_token"] != "sk-ant-oat01-core-own" {
		t.Fatalf("resolve of the runner pass through the core: %d %v", code, ro)
	}
	h.srv.runnerPassEnd(id, "turn ended", time.Now())
	if code := cpPost(t, h, map[string]any{"cred": pass, "provider": "claude"}, &ro); code != http.StatusOK || ro["valid"] == true {
		t.Fatalf("resolve of the ended runner pass: %d %v", code, ro)
	}
	if v, _ := h.srv.cred().VerifyPass(pass, "", credvault.Claude, true, time.Now()); v.Valid || !v.Revoked {
		t.Fatalf("the runner pass after its end: %+v", v)
	}
	// a deadline already past is a one-second pass, never the longest
	past := now.Add(-time.Hour)
	_, id2, err := h.srv.runnerPass(store.RunnerTask{ID: 2, Principal: "gh:1005", Agent: "claude", DeadlineAt: &past}, now)
	if err != nil {
		t.Fatal(err)
	}
	if r2, _ := core.SessionCredByID(id2); r2.ExpiresAt.After(time.Now().Add(time.Minute)) {
		t.Errorf("a past deadline minted a pass until %s", r2.ExpiresAt)
	}

	// a service run's spec: the core mints its pass, with tenant and run
	spec := NodeSvcRunsPath + "/" + ref + "/spec?attempt=1"
	st, out := svcDo(t, h, http.MethodGet, spec, tk.Token, nil)
	sp, _ := out["pass"].(string)
	if st != http.StatusOK || sp == "" {
		t.Fatalf("a service run's spec with a remote core: %d %v", st, out)
	}
	v, pc := h.srv.cred().VerifyPass(sp, "", credvault.Claude, true, time.Now())
	if !v.Valid || pc == nil || pc.Principal != "svc:livepage" || pc.Svc != "livepage" || pc.Tenant != "space:ws:1" || pc.Run != ref ||
		pc.Machine != "svc-run" || !strings.Contains(pc.WorkerID, ref) {
		t.Fatalf("the run's pass: %+v %+v", v, pc)
	}
	if v.Exp > time.Now().Add(900*time.Second+svcPassGrace+time.Minute).Unix() {
		t.Errorf("the pass outlives the run's deadline: exp %d", v.Exp)
	}
	if srow, err := core.SessionCredByID(pc.ID); err != nil || srow.Tenant != "space:ws:1" {
		t.Errorf("the core's row of the run's pass: %+v %v", srow, err)
	}
	if _, err := h.srv.Store.SessionCredByID(pc.ID); err == nil {
		t.Fatal("the hub wrote the run's pass row")
	}
	if st, _ := svcDo(t, h, http.MethodGet, spec, tk.Token, nil); st != http.StatusConflict {
		t.Errorf("a second spec read: %d", st)
	}
	// used: the proxy's resolve of the run's pass, through the hub, is the
	// core's — the svc source, judged by p:svc:livepage and svc:livepage's
	// budget as the hub pushed them
	resolve := func() map[string]any {
		t.Helper()
		var out map[string]any
		if code := cpPost(t, h, map[string]any{"cred": sp, "provider": "claude"}, &out); code != http.StatusOK {
			t.Fatalf("resolve of the run's pass: %d %v", code, out)
		}
		return out
	}
	if out := resolve(); out["valid"] != true || out["principal"] != "svc:livepage" || out["account"] != "test-account" ||
		out["access_token"] != "sk-ant-oat01-core" {
		t.Fatalf("resolve of the run's pass through the core: %v", out)
	}
	if err := core.AddPoolUsage(store.PoolUsage{Principal: "svc:livepage", Provider: "claude", In: 500, Out: 500, Requests: 1,
		Tenant: "space:ws:1", At: time.Now()}); err != nil {
		t.Fatal(err)
	}
	putSetting(t, h, SvcBudgetPrefix+"livepage", "day=100", http.StatusOK) // pushed before the 200
	if out := resolve(); out["valid"] == true || out["error"] != PersonBudgetExceeded {
		t.Fatalf("the service over its budget on the core: %v; want %s", out, PersonBudgetExceeded)
	}
	putSetting(t, h, SvcBudgetPrefix+"livepage", "day=1M", http.StatusOK)
	if out := resolve(); out["valid"] != true {
		t.Fatalf("the budget lifted, resolve: %v", out)
	}
	// the service's subscription policy (p:svc:livepage) closed on the hub:
	// written, pushed before the 200, refused by the core
	if st, out := h.post(t, CredPolicyPath, map[string]any{"scope": "user", "id": "svc:livepage", "all": false}); st != http.StatusOK {
		t.Fatalf("close the service's policy: %d %v", st, out)
	}
	if out := resolve(); out["valid"] == true {
		t.Fatalf("the service's policy closed (p:svc:livepage), resolve still valid: %v", out)
	} else {
		t.Logf("policy closed: %v", out["reason"])
	}
	if st, out := h.post(t, CredPolicyPath, map[string]any{"scope": "user", "id": "svc:livepage", "all": true}); st != http.StatusOK {
		t.Fatalf("open the service's policy: %d %v", st, out)
	}
	if out := resolve(); out["valid"] != true {
		t.Fatalf("the policy open again, resolve: %v", out)
	}
	run, _ := h.srv.Store.SvcRun(store.ParseSvcRunRef(ref))
	h.srv.svcEnvEnd(run.ID, 1, "run ended", time.Now())
	if v, _ := h.srv.cred().VerifyPass(sp, "", credvault.Claude, true, time.Now()); v.Valid || !v.Revoked {
		t.Fatalf("the run's pass after its end: %+v", v)
	}
	if out := resolve(); out["valid"] == true {
		t.Fatalf("the run's pass revoked, resolve still valid: %v", out)
	}
}

// TestRemoteHubPassRefused: a core that answers no pass is said, never an
// empty token handed out; a core that refuses the person refuses the turn.
func TestRemoteHubPassRefused(t *testing.T) {
	h, _, _ := svcEnvRig(t)
	core := remoteCoreVault(t, h, nil)
	if err := core.Revoke("", "gh:1005", "a drill", time.Now()); err != nil {
		t.Fatal(err)
	}
	pass, id, err := h.srv.runnerPass(store.RunnerTask{ID: 3, Principal: "gh:1005", Agent: "claude"}, time.Now())
	var rf *credgate.Refusal
	if !errors.As(err, &rf) || rf.Code != credgate.RefuseRevoked || pass != "" || id != "" {
		t.Fatalf("a revoked person's runner pass: %q %q %v", pass, id, err)
	}
}

// TestRemoteSvcPassMintFails (BREAK-IT credgate-remote-svc-mint, #5881
// review B6): a pass the remote core REFUSES ends the attempt with the
// refusal's own code (credential_refused, never infra_error, not retried); a
// core that does not ANSWER is not the run failing — the attempt goes back in
// the queue unspent, a one-engine run too, attempt after attempt, without
// spending its retry or its fallback; while the pusher cannot reach the core
// the dispatcher starts nothing.
func TestRemoteSvcPassMintFails(t *testing.T) {
	t.Run("refused", func(t *testing.T) {
		h, ops, tok := svcEnvRig(t)
		ref, tk := svcStarted(t, h, ops, tok, "space:ws:1", "e1")
		core, _ := remoteCoreVaultSrv(t, h, svcCoreAccount(t))
		if err := core.Revoke("", "svc:livepage", "a drill", time.Now()); err != nil {
			t.Fatal(err)
		}
		st, out := svcDo(t, h, http.MethodGet, NodeSvcRunsPath+"/"+ref+"/spec?attempt=1", tk.Token, nil)
		if st != http.StatusForbidden {
			t.Fatalf("spec: %d %v; want 403", st, out)
		}
		run, _ := h.srv.Store.SvcRun(store.ParseSvcRunRef(ref))
		if run.State != store.SvcRunFailed || run.ErrorCode != svcErrCoreRefused {
			t.Fatalf("a refused pass: %s %s; want failed %s", run.State, run.ErrorCode, svcErrCoreRefused)
		}
	})
	for _, pref := range []string{"", "claude"} {
		t.Run("unreachable/engines="+pref, func(t *testing.T) {
			h, ops, tok := svcEnvRig(t)
			req := svcReq("space:ws:1", "e1")
			if pref != "" {
				req.EnginePref, req.EngineTemplates = pref, map[string]string{"claude": svcTestDigest}
			}
			ref := svcSubmit(t, h, tok, req)["run_id"].(string)
			tk := ops.expect(control.ClusterCreateSvcRun)
			_, srv := remoteCoreVaultSrv(t, h, svcCoreAccount(t))
			srv.Close()
			id := store.ParseSvcRunRef(ref)
			for attempt := 1; attempt <= 3; attempt++ {
				st, out := svcDo(t, h, http.MethodGet, NodeSvcRunsPath+"/"+ref+"/spec?attempt="+strconv.Itoa(attempt), tk.Token, nil)
				if st != http.StatusServiceUnavailable || out["error"] != credgate.UnavailableReason {
					t.Fatalf("attempt %d spec with the core gone: %d %v; want 503", attempt, st, out)
				}
				run, _ := h.srv.Store.SvcRun(id)
				if run.State != store.SvcRunQueued || svcSpent(run) != 0 || run.EnginePref != pref {
					t.Fatalf("attempt %d: %s, %d spent, engines %q; want queued with nothing spent (one engine)", attempt, run.State, svcSpent(run), run.EnginePref)
				}
				if !strings.Contains(run.AttemptsJSON, svcCoreReturned) {
					t.Fatalf("attempt %d not marked returned: %s", attempt, run.AttemptsJSON)
				}
				h.srv.svcDispatch(context.Background(), time.Now())
				tk = ops.expect(control.ClusterCreateSvcRun)
				if tk.Attempt != attempt+1 {
					t.Fatalf("restart: attempt %d; want %d", tk.Attempt, attempt+1)
				}
			}
			// the pusher says the core is down: nothing more is started
			h.srv.credPushed.outcome(nil, &credDown{&credgate.Unavailable{Why: "drill"}}, time.Now(), time.Now(), 0, 0)
			if st, _ := svcDo(t, h, http.MethodGet, NodeSvcRunsPath+"/"+ref+"/spec?attempt=4", tk.Token, nil); st != http.StatusServiceUnavailable {
				t.Fatalf("attempt 4: %d", st)
			}
			h.srv.svcDispatch(context.Background(), time.Now())
			ops.quiet(300 * time.Millisecond)
			if run, _ := h.srv.Store.SvcRun(id); run.State != store.SvcRunQueued {
				t.Fatalf("held: %s", run.State)
			}
		})
	}
}

// TestRemoteSvcReturnedToTheLast (#5881 review round 4, N6): a run whose
// every attempt the core left unanswered ends at attempt 9 as infra_error —
// never requeued for a 10th attempt no Job can carry.
func TestRemoteSvcReturnedToTheLast(t *testing.T) {
	h, ops, tok := svcEnvRig(t)
	ref := svcSubmit(t, h, tok, svcReq("space:ws:1", "e1"))["run_id"].(string)
	tk := ops.expect(control.ClusterCreateSvcRun)
	_, srv := remoteCoreVaultSrv(t, h, svcCoreAccount(t))
	srv.Close()
	id := store.ParseSvcRunRef(ref)
	for attempt := 1; attempt <= svcLastAttempt; attempt++ {
		if tk.Attempt != attempt {
			t.Fatalf("start: attempt %d; want %d", tk.Attempt, attempt)
		}
		if st, out := svcDo(t, h, http.MethodGet, NodeSvcRunsPath+"/"+ref+"/spec?attempt="+strconv.Itoa(attempt), tk.Token, nil); st != http.StatusServiceUnavailable {
			t.Fatalf("attempt %d spec with the core gone: %d %v", attempt, st, out)
		}
		if attempt == svcLastAttempt {
			break
		}
		h.srv.svcDispatch(context.Background(), time.Now())
		tk = ops.expect(control.ClusterCreateSvcRun)
	}
	run, _ := h.srv.Store.SvcRun(id)
	if run.State != store.SvcRunFailed || run.ErrorCode != SvcErrInfra || run.Attempt != svcLastAttempt {
		t.Fatalf("after the last attempt: %s %s attempt %d; want failed %s at %d", run.State, run.ErrorCode, run.Attempt, SvcErrInfra, svcLastAttempt)
	}
	h.srv.svcDispatch(context.Background(), time.Now())
	ops.quiet(300 * time.Millisecond)
}

// svcCoreAccount puts svcEnvRig's service account into the core's vault.
func svcCoreAccount(t *testing.T) func(v *credvault.Vault) {
	return func(v *credvault.Vault) {
		exp := time.Now().Add(365 * 24 * time.Hour)
		if err := v.Put("svc:livepage", credvault.Claude, "test-account", credvault.Secret{SetupToken: "sk-ant-oat01-core", ExpiresAt: &exp}); err != nil {
			t.Fatal(err)
		}
	}
}

// cpPost is the cluster credential proxy's resolve, asked of the hub with its
// token.
func cpPost(t *testing.T, h *harness, body map[string]any, out *map[string]any) int {
	t.Helper()
	b, _ := json.Marshal(body)
	req, _ := http.NewRequest(http.MethodPost, h.http.URL+CredProxyResolvePath, bytes.NewReader(b))
	req.Header.Set("Authorization", "Bearer "+cpToken)
	req.Header.Set("Content-Type", "application/json")
	res, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer res.Body.Close()
	_ = json.NewDecoder(res.Body).Decode(out)
	return res.StatusCode
}

// coreGate is a test core's front: down, every request's connection is
// dropped unanswered — a core nothing reaches (coreDown).
type coreGate struct {
	next http.Handler
	down atomic.Bool
}

func (g *coreGate) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	if g.down.Load() {
		if hj, ok := w.(http.Hijacker); ok {
			if c, _, err := hj.Hijack(); err == nil {
				c.Close()
				return
			}
		}
		panic(http.ErrAbortHandler)
	}
	g.next.ServeHTTP(w, r)
}

var coreGates sync.Map // core URL → *coreGate

// coreDown takes the test core at url down (true) or back up (false).
func coreDown(t *testing.T, url string, down bool) {
	t.Helper()
	g, ok := coreGates.Load(url)
	if !ok {
		t.Fatalf("no test core at %s", url)
	}
	g.(*coreGate).down.Store(down)
}
