package api

import (
	"context"
	"crypto/ed25519"
	"encoding/base64"
	"errors"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate/corestore"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate/server"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credvault"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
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
	core := httptest.NewServer(server.New(server.Config{ID: "credgate-test", Store: st, Vault: vault,
		SessionKey: h.srv.SessionCredKey, Logf: t.Logf}))
	t.Cleanup(core.Close)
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
// Core; a service run's pass carries its service, tenant and run.
func TestRemoteHubPass(t *testing.T) {
	h, ops, tok := svcEnvRig(t)
	ref, tk := svcStarted(t, h, ops, tok, "space:ws:1", "e1")
	core := remoteCoreVault(t, h, func(v *credvault.Vault) {
		exp := time.Now().Add(365 * 24 * time.Hour)
		if err := v.Put("svc:livepage", credvault.Claude, "test-account", credvault.Secret{SetupToken: "sk-ant-oat01-core", ExpiresAt: &exp}); err != nil {
			t.Fatal(err)
		}
	})
	now := time.Now()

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
	h.srv.runnerPassEnd(id, "turn ended", time.Now())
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
	run, _ := h.srv.Store.SvcRun(store.ParseSvcRunRef(ref))
	h.srv.svcEnvEnd(run.ID, 1, "run ended", time.Now())
	if v, _ := h.srv.cred().VerifyPass(sp, "", credvault.Claude, true, time.Now()); v.Valid || !v.Revoked {
		t.Fatalf("the run's pass after its end: %+v", v)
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

// TestRemoteSvcPassMintFails (BREAK-IT credgate-remote-svc-mint): with a remote
// core, a service run whose pass the core will not mint — it refuses the
// service, or cannot be reached — is ended there and then (retried once when
// the reason may pass, as any back-end failure), never left running until its
// deadline; the runner is told why.
func TestRemoteSvcPassMintFails(t *testing.T) {
	for _, tc := range []struct {
		name  string
		break_ func(core *store.Store, srv *httptest.Server)
		want  int
	}{
		{"refused", func(core *store.Store, _ *httptest.Server) {
			if err := core.Revoke("", "svc:livepage", "a drill", time.Now()); err != nil {
				t.Fatal(err)
			}
		}, http.StatusForbidden},
		// unreachable: the engine pick asks the core first and ends the run (409)
		{"unreachable", func(_ *store.Store, srv *httptest.Server) { srv.Close() }, http.StatusConflict},
	} {
		t.Run(tc.name, func(t *testing.T) {
			h, ops, tok := svcEnvRig(t)
			ref, tk := svcStarted(t, h, ops, tok, "space:ws:1", "e1")
			core, srv := remoteCoreVaultSrv(t, h, func(v *credvault.Vault) {
				exp := time.Now().Add(365 * 24 * time.Hour)
				if err := v.Put("svc:livepage", credvault.Claude, "test-account", credvault.Secret{SetupToken: "sk-ant-oat01-core", ExpiresAt: &exp}); err != nil {
					t.Fatal(err)
				}
			})
			tc.break_(core, srv)
			st, out := svcDo(t, h, http.MethodGet, NodeSvcRunsPath+"/"+ref+"/spec?attempt=1", tk.Token, nil)
			if st != tc.want {
				t.Fatalf("spec: %d %v; want %d", st, out, tc.want)
			}
			run, err := h.srv.Store.SvcRun(store.ParseSvcRunRef(ref))
			if err != nil {
				t.Fatal(err)
			}
			if run.State == store.SvcRunRunning {
				t.Fatalf("the run is still running after its pass was not minted: %+v", run)
			}
		})
	}
}
