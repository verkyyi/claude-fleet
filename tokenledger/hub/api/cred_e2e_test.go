package api

import (
	"bufio"
	"bytes"
	"context"
	"crypto/ed25519"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate/corestore"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate/server"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credvault"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/control"
)

// The credential gateway core as its own process, end to end (③c, BREAK-IT
// credgate-down): this test binary re-runs itself as the core (TestMain,
// e2eCoreEnv) on a database of its own, and the hub under test reaches it
// over HTTP. Nothing leaves the loopback: the core's refresher is the test
// stub, the upstream and Bedrock are fakes.

const (
	e2eCoreEnv     = "CREDGATE_E2E_CORE_DB"
	e2eCoreAddrEnv = "CREDGATE_E2E_ADDR"
	e2eCoreKeyEnv  = "CREDGATE_E2E_SESSION_KEY"
	e2eCoreID      = "credgate-e2e"
)

// e2eSealKey is the core's vault key (the same bytes the harness's vault uses,
// but a different database: what the hub holds is not what the core leases).
var e2eSealKey = bytes.Repeat([]byte{7}, 32)

// runE2ECore is the child: a core on the database $CREDGATE_E2E_CORE_DB,
// listening on $CREDGATE_E2E_ADDR (127.0.0.1:0 = any), its address on the
// first stdout line; it ends when its stdin closes or it is killed.
func runE2ECore() int {
	st, err := store.Open(os.Getenv(e2eCoreEnv))
	if err != nil {
		os.Stderr.WriteString("core: " + err.Error() + "\n")
		return 2
	}
	defer st.Close()
	if err := st.EnsureNodes(); err != nil {
		os.Stderr.WriteString("core: " + err.Error() + "\n")
		return 2
	}
	sealer, _ := credvault.NewSealer(e2eSealKey)
	vault := &credvault.Vault{Store: st, Sealer: sealer, Refresher: &stubRefresher{}, Remotes: &credgate.RemoteSources{}}
	sk, _ := hex.DecodeString(os.Getenv(e2eCoreKeyEnv))
	ln, err := listenAgain(os.Getenv(e2eCoreAddrEnv))
	if err != nil {
		os.Stderr.WriteString("core: " + err.Error() + "\n")
		return 2
	}
	os.Stdout.WriteString(ln.Addr().String() + "\n")
	go func() { _, _ = io.Copy(io.Discard, os.Stdin); os.Exit(0) }()
	_ = http.Serve(ln, server.New(server.Config{ID: e2eCoreID, Store: st, Vault: vault, SessionKey: sk}))
	return 0
}

// e2eCore is the parent's handle on the child process.
type e2eCore struct {
	db, addr string
	key      []byte
	cmd      *exec.Cmd
	stdin    io.WriteCloser
}

func (c *e2eCore) start(t *testing.T) {
	t.Helper()
	addr := c.addr
	if addr == "" {
		addr = "127.0.0.1:0"
	}
	cmd := exec.Command(os.Args[0], "-test.run=^$")
	env := []string{e2eCoreEnv + "=" + c.db, e2eCoreAddrEnv + "=" + addr, e2eCoreKeyEnv + "=" + hex.EncodeToString(c.key)}
	for _, kv := range os.Environ() {
		if !strings.HasPrefix(kv, "CCQUOTA_") {
			env = append(env, kv)
		}
	}
	// On the Postgres leg the file is a schema of the parent's: the child has
	// no leg of its own, so it gets the very connection string e2eSetup wrote.
	if u := store.TestDBURL(c.db); u != "" {
		env = append(env, "CCQUOTA_DB_URL="+u)
	}
	cmd.Env = env
	cmd.Stderr = os.Stderr
	out, _ := cmd.StdoutPipe()
	c.stdin, _ = cmd.StdinPipe()
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	c.cmd = cmd
	line := make(chan string, 1)
	go func() {
		s, _ := bufio.NewReader(out).ReadString('\n')
		line <- strings.TrimSpace(s)
		_, _ = io.Copy(io.Discard, out)
	}()
	select {
	case a := <-line:
		if a == "" {
			t.Fatal("the core process said no address")
		}
		c.addr = a
	case <-time.After(20 * time.Second):
		t.Fatal("the core process did not start")
	}
	t.Cleanup(c.kill)
}

// kill is a crash: SIGKILL, no shutdown.
func (c *e2eCore) kill() {
	if c.cmd != nil && c.cmd.Process != nil {
		_ = c.cmd.Process.Kill()
		_ = c.cmd.Wait()
		c.cmd = nil
	}
}

// e2eSetup writes the core's database before its first start: the hub as a
// caller with every scope, the person's two Claude accounts and the pool's
// Codex account and Bedrock key — what the core, not the hub, holds.
func e2eSetup(t *testing.T, db string) (key string, priv ed25519.PrivateKey) {
	t.Helper()
	st, err := store.Open(db)
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	if err := st.EnsureNodes(); err != nil {
		t.Fatal(err)
	}
	pub, priv, _ := ed25519.GenerateKey(nil)
	now := time.Now()
	if err := st.PutCredgateCaller(corestore.Caller{ID: "hub", Name: "the hub", PublicKey: base64.StdEncoding.EncodeToString(pub),
		Scopes: credgate.AllScopes, Subjects: []string{"p:*", "svc:*", "m:*", "org:*"}, Enabled: true}, now); err != nil {
		t.Fatal(err)
	}
	if key, _, err = credgate.MintCallerKey(st, "hub", nil, now); err != nil {
		t.Fatal(err)
	}
	sealer, _ := credvault.NewSealer(e2eSealKey)
	v := &credvault.Vault{Store: st, Sealer: sealer, Refresher: &stubRefresher{}}
	exp := now.Add(365 * 24 * time.Hour)
	for _, acct := range []string{"acct1", "acct2"} {
		if err := v.Put("gh:1005", credvault.Claude, acct, credvault.Secret{SetupToken: "sk-ant-oat01-core-" + acct, ExpiresAt: &exp}); err != nil {
			t.Fatal(err)
		}
	}
	if err := v.Put(store.PoolPrincipal, credvault.Codex, "poolcx", credvault.Secret{RefreshToken: "rt-core-cx", AccountID: "aid-pool"}); err != nil {
		t.Fatal(err)
	}
	if err := v.Put(store.PoolPrincipal, credvault.Claude, "bedrock1", credvault.Secret{AWSAccessKeyID: "AKIDCORE", AWSSecretAccessKey: "sekrit"}); err != nil {
		t.Fatal(err)
	}
	return key, priv
}

// TestCredgateE2E: a core process and a hub — a pass minted, resolved to the
// core's account, rebound, leased by a node, used and metered, held to a
// budget, fallen back to Bedrock, revoked; the core killed: the node lease
// answers 503 and takes nothing back, the central proxy rides on its cache, no
// pass is revoked; the core back on its database: the same pass works.
func TestCredgateE2E(t *testing.T) {
	b := newBedrockHubRig(t)
	r := b.cpRig
	dir := t.TempDir()
	core := &e2eCore{db: filepath.Join(dir, "core.db"), key: r.h.srv.SessionCredKey}
	key, priv := e2eSetup(t, core.db)
	core.start(t)
	rem, err := credgate.NewRemote(credgate.RemoteConfig{URL: "http://" + core.addr, Key: key, CallerID: "hub", SignKey: priv,
		Audience: e2eCoreID, Timeout: 3 * time.Second, Retries: -1, Logf: t.Logf})
	if err != nil {
		t.Fatal(err)
	}
	rehandle(t, r.h, func() { r.h.srv.CredRemote = rem })
	ctx := context.Background()
	if err := r.h.srv.PushCredDocs(ctx); err != nil {
		t.Fatal(err)
	}
	core1, core2 := "Bearer sk-ant-oat01-core-acct1", "Bearer sk-ant-oat01-core-acct2"

	// a pass, minted by the core: the hub's route, the core's signature
	credA, widA := r.issue(t, fidA)
	if ps, err := rem.Passes(true, time.Now(), 10); err != nil || len(ps) != 1 || ps[0].WorkerID != widA {
		t.Fatalf("the core holds %+v %v", ps, err)
	}
	if ps, _ := r.h.srv.Store.SessionCredsForWorker(widA, time.Now()); len(ps) != 0 {
		t.Fatal("the hub minted the pass itself")
	}
	// resolve: the core's account reaches the upstream
	if st, body := r.call(t, credvault.Claude, credA); st != 200 || !strings.Contains(body, "PONG") {
		t.Fatalf("resolve → %d %s", st, body)
	}
	if got := r.lastAuth(); got != core1 {
		t.Fatalf("upstream got %q; want the core's acct1", got)
	}
	// rebind
	if st, out := sessDo(t, r.h, http.MethodPut, "/v1/fleet/session-cred/bind", r.tok5, "",
		map[string]any{"worker_id": widA, "provider": "claude", "account": "acct2"}); st != 200 {
		t.Fatalf("rebind: %d %v", st, out)
	}
	r.pastCache()
	r.call(t, credvault.Claude, credA)
	if got := r.lastAuth(); got != core2 {
		t.Fatalf("after the rebind the upstream got %q; want acct2", got)
	}
	// renew, inspect and preflight: the hub names the login's person to the
	// core (claims' Sub) — a hub call site that leaves a fact out is red here
	if st, out := sessDo(t, r.h, http.MethodPost, "/v1/fleet/session-cred/renew", r.tok5, "", map[string]any{"cred": credA}); st != 200 || out["cred"] == nil {
		t.Fatalf("renew through the core: %d %v", st, out)
	}
	if st, out := sessDo(t, r.h, http.MethodPost, "/v1/fleet/session-cred/inspect", r.tok5, "",
		map[string]any{"original": credA, "effective": credA, "worker_id": widA, "provider": "codex"}); st != 200 || out["worker_id"] != widA {
		t.Fatalf("inspect through the core: %d %v", st, out)
	}
	if st, out := sessDo(t, r.h, http.MethodGet, "/v1/fleet/session-cred/target?provider=claude", r.tok5, "", nil); st != 200 || out["verdict"] != "ok" {
		t.Fatalf("preflight through the core: %d %v", st, out)
	}
	// lease: the node (a separated login) gets the core's accounts
	e2eSeparated(t, r.h, r.tok5, "mac-d", "frank")
	st, raw := e2eLease(t, r.h, r.tok5)
	if st != 200 || !strings.Contains(raw, "sk-ant-oat01-core-acct1") {
		t.Fatalf("node lease: %d %s", st, raw)
	}
	// usage: metered by the core, copied to the hub's ledger
	waitFor(t, 5*time.Second, "usage on the core", func() bool { rows, _ := rem.Ledger(ctx, 0, 100); return len(rows) >= 2 })
	r.h.srv.CredgateLedgerTick(ctx)
	if got := len(poolRows(t, r.h, "gh:1005")); got < 2 {
		t.Fatalf("the hub's ledger has %d rows", got)
	}
	// budget exceeded: written on the hub, pushed, judged by the core
	putSetting(t, r.h, PersonBudgetPrefix+"gh:1005", "5h=300", http.StatusOK)
	r.pastCache()
	if st, body := r.call(t, credvault.Claude, credA); st != http.StatusForbidden || !strings.Contains(body, PersonBudgetExceeded) {
		t.Fatalf("over budget → %d %s", st, body)
	}
	putSetting(t, r.h, PersonBudgetPrefix+"gh:1005", "5h=100000000", http.StatusOK)
	r.pastCache()
	// fallback: both accounts full, Bedrock on — the core's Bedrock key
	r.mu.Lock()
	r.full = map[string]string{core1: weekly429, core2: weekly429}
	r.mu.Unlock()
	putSetting(t, r.h, BedrockFallbackKey, "on", http.StatusOK)
	r.pastCache()
	if st, body := b.stream(t, credA); st != 200 || !strings.Contains(body, "FROM BEDROCK") {
		t.Fatalf("fallback → %d %s", st, body)
	}
	b.mu.Lock()
	c := b.calls[len(b.calls)-1]
	b.mu.Unlock()
	if !strings.Contains(c, "Credential=AKIDCORE") {
		t.Fatalf("Bedrock was called with %q; want the core's key", c)
	}
	r.mu.Lock()
	r.full = nil
	r.mu.Unlock()

	// a second pass, revoked through the hub
	credB, widB := r.issue(t, fidB)
	ps, err := rem.Passes(true, time.Now(), 10)
	idB := ""
	for _, p := range ps {
		if p.WorkerID == widB {
			idB = p.ID
		}
	}
	if err != nil || idB == "" {
		t.Fatalf("the second pass on the core: %+v %v", ps, err)
	}
	if st, out := sessDo(t, r.h, http.MethodDelete, "/v1/fleet/session-cred/"+idB, r.tok5, "", nil); st != 200 {
		t.Fatalf("revoke: %d %v", st, out)
	}
	r.pastCache()
	if st, body := r.call(t, credvault.Claude, credB); st != http.StatusForbidden || !strings.Contains(body, "revoked") {
		t.Fatalf("revoked → %d %s", st, body)
	}

	// the core dies
	r.pastCache()
	if st, _ := r.call(t, credvault.Claude, credA); st != 200 { // fresh verdict while up
		t.Fatalf("before the crash → %d", st)
	}
	core.kill()
	if st, raw := e2eLease(t, r.h, r.tok5); st != http.StatusServiceUnavailable {
		t.Fatalf("node lease with the core down: %d %s; want 503", st, raw)
	}
	// preflight and a credential write say the core is down (503), never an
	// empty verdict or a bad request
	if st, out := sessDo(t, r.h, http.MethodGet, "/v1/fleet/session-cred/target?provider=claude", r.tok5, "", nil); st != http.StatusServiceUnavailable || out["error"] != credgate.UnavailableReason {
		t.Fatalf("preflight with the core down: %d %v; want 503 %s", st, out, credgate.UnavailableReason)
	}
	if code, out := r.h.post(t, "/v1/fleet/credentials", map[string]any{"action": "put", "principal_id": "pool", "provider": "claude",
		"account": "down", "secret": map[string]any{"setup_token": "sk-ant-oat01-down"}}); code != http.StatusServiceUnavailable {
		t.Fatalf("a credential put with the core down: %d %v; want 503", code, out)
	}
	r.pastCache() // past the cache, within StaleFor
	if st, body := r.call(t, credvault.Claude, credA); st != 200 {
		t.Fatalf("proxy with the core down → %d %s; want its cache", st, body)
	}
	// back on the same address and database: nothing revoked but the one
	// revoked on purpose, and the same pass resolves
	core.start(t)
	if ps, err := rem.Passes(true, time.Now(), 10); err != nil || len(ps) != 1 || ps[0].WorkerID != widA {
		t.Fatalf("live passes after the crash: %+v %v", ps, err)
	}
	r.pastCache()
	if st, body := r.call(t, credvault.Claude, credA); st != 200 {
		t.Fatalf("the core back → %d %s", st, body)
	}
	if st, _ := e2eLease(t, r.h, r.tok5); st != 200 {
		t.Fatalf("node lease with the core back: %d", st)
	}
}

func e2eSeparated(t *testing.T, h *harness, tok, host, login string) {
	t.Helper()
	ep, err := h.srv.Store.EndpointByTokenHash(HashToken(tok))
	if err != nil {
		t.Fatal(err)
	}
	now := time.Now()
	if err := h.srv.Store.NodeConnected(ep.ID, host, login, "test", control.Proto, 60000, now); err != nil {
		t.Fatal(err)
	}
	raw, _ := json.Marshal(control.Heartbeat{Hostname: host, OSUser: login, Credsep: control.CredsepSeparated, ObservedAt: now})
	if err := h.srv.Store.NodeHeartbeat(ep.ID, host, login, "", control.Proto, string(raw), now); err != nil {
		t.Fatal(err)
	}
}

func e2eLease(t *testing.T, h *harness, tok string) (int, string) {
	t.Helper()
	req, _ := http.NewRequest(http.MethodPost, h.http.URL+"/v1/node/credentials", nil)
	req.Header.Set("Authorization", "Bearer "+tok)
	res, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer res.Body.Close()
	b, _ := io.ReadAll(res.Body)
	return res.StatusCode, string(b)
}

// rehandle rebuilds the harness's hub on the same address, so the remote-mode
// gates (built by Handler) are in its chain and the proxy's resolver URL holds.
func rehandle(t *testing.T, h *harness, between func()) {
	t.Helper()
	addr := h.http.Listener.Addr().String()
	h.http.Close()
	// the server is gone: what the handler reads may change without a race
	if between != nil {
		between()
	}
	ln, err := listenAgain(addr)
	if err != nil {
		t.Fatal(err)
	}
	s := httptest.NewUnstartedServer(h.srv.Handler())
	s.Listener.Close()
	s.Listener = ln
	s.Start()
	h.http = s
	t.Cleanup(s.Close)
}

// listenAgain listens on addr, asking again for up to 5 s: the address was
// just let go (a restarted core, a rebuilt hub), and the system may not have
// released it at the first ask.
func listenAgain(addr string) (net.Listener, error) {
	deadline := time.Now().Add(5 * time.Second)
	for {
		ln, err := net.Listen("tcp", addr)
		if err == nil || time.Now().After(deadline) {
			return ln, err
		}
		time.Sleep(50 * time.Millisecond)
	}
}
