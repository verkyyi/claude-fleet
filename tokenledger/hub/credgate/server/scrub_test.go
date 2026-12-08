package server

import (
	"bytes"
	"context"
	"errors"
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
)

// The texts an error carries stay on the core (CRED-GATEWAY.md §7 ⑤b 第 2
// 条, BREAK-IT credgate-error-text-wire): the core's storage, a provider's
// token endpoint and the KMS each fail with a marker; every answer the core
// sends — the hub's routes and the proxy's callbacks — and every line the
// hub's client logs is scanned, and the marker is in none of them, only on
// the core's own log beside the reference the answer carried.

const errMarker = "MARKER-7f3a-secret-detail"

// failStore is the core's storage with a few of its methods failing with
// the marker's text.
type failStore struct{ storeDeps }

var errMarked = errors.New("db: " + errMarker + " at db.example:5432")

func (failStore) Credentials(string) ([]corestore.Credential, error) { return nil, errMarked }
func (failStore) Credential(string, string, string) (*corestore.Credential, error) {
	return nil, errMarked
}
func (failStore) PoolCredentials(string) (int, error) { return 0, errMarked }
func (failStore) PutCredential(string, string, string, []uint8, string, *time.Time, time.Time) error {
	return errMarked
}
func (failStore) AddPoolUsage(corestore.PoolUsage) error                       { return errMarked }
func (failStore) AddPersonUsage(string, string, int64, int64, time.Time) error { return errMarked }
func (failStore) Revocations() ([]corestore.CredRevocation, error)             { return nil, errMarked }
func (failStore) SessionBindFor(string, string) (corestore.SessionBind, error) {
	return corestore.SessionBind{}, errMarked
}
func (failStore) PickSessionBind(corestore.SessionBind, time.Time) (corestore.SessionBind, error) {
	return corestore.SessionBind{}, errMarked
}

// markRefresher is a provider's token endpoint: fine, refusing with the
// marker in its body, or failing with the marker as a transport error.
type markRefresher struct{ mode *atomic.Int32 }

func (m markRefresher) Refresh(ctx context.Context, provider string, s credvault.Secret) (credvault.Access, credvault.Secret, error) {
	switch m.mode.Load() {
	case 1:
		return credvault.Access{}, s, &credvault.ProviderRefusal{Status: 400, Code: "invalid_grant", Body: `{"error":"invalid_grant","detail":"` + errMarker + `"}`}
	case 2:
		return credvault.Access{}, s, errors.New("dial tcp upstream: " + errMarker)
	}
	return fakeRefresher{}.Refresh(ctx, provider, s)
}

// teeWriter keeps a copy of every byte an answer carries.
type teeWriter struct {
	http.ResponseWriter
	out *syncBuf
}

func (w teeWriter) Write(p []byte) (int, error) {
	_, _ = w.out.Write(p)
	return w.ResponseWriter.Write(p)
}

func TestErrorTextStaysOnCore(t *testing.T) {
	r := newRig(t)
	mode := &atomic.Int32{}
	r.vault.Refresher = markRefresher{mode: mode}
	r.ts.Close()
	r.srv = New(Config{ID: coreID, Store: r.st, Vault: r.vault, SessionKey: make([]byte, 32), SignKey: nil,
		Logf: r.log.logf, Now: r.clk.now})
	bodies := &syncBuf{}
	r.ts = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, q *http.Request) {
		r.srv.ServeHTTP(teeWriter{w, bodies}, q)
	}))
	t.Cleanup(r.ts.Close)

	hub := r.caller(t, "hub", credgate.AllScopes, credgate.FullRangeSubjects, nil)
	proxy := r.caller(t, "proxy", []string{credgate.ScopeProxy}, nil, nil)
	hubLog := &syncBuf{}
	rem, err := credgate.NewRemote(credgate.RemoteConfig{URL: r.ts.URL, Key: hub.key, CallerID: hub.id, SignKey: hub.priv,
		Audience: coreID, Now: r.clk.now, Logf: hubLog.logf, Retries: -1})
	if err != nil {
		t.Fatal(err)
	}
	ctx := context.Background()
	push(t, rem, credgate.PolicyModeKey, map[string]bool{"strict": false}, 1)
	push(t, rem, "m:m1", credgate.MachinePolicy{Machine: "m1", Endpoints: []string{"ep1"}}, 1)
	if err := rem.Put("gh:1", credgate.Codex, "a-own", credgate.Secret{RefreshToken: "rt-a", AccountID: "id-a"}); err != nil {
		t.Fatal(err)
	}
	_, pass, err := rem.MintPass(credgate.Claims{Sub: "gh:1", WorkerID: "f/a", Machine: "m1", Endpoint: "ep1"},
		credgate.MintRequest{Providers: []string{credgate.Codex, credgate.Claude}, TTL: time.Hour}, r.clk.now())
	if err != nil {
		t.Fatal(err)
	}

	var errs []string
	var mu sync.Mutex
	note := func(what string, err error) {
		if err != nil {
			mu.Lock()
			errs = append(errs, what+": "+err.Error())
			mu.Unlock()
		}
	}
	// every road the hub and the proxy have into the core, once
	exercise := func(phase string) {
		_, err := rem.Lease(ctx, "gh:1", credgate.Codex, "a-own")
		note(phase+" lease", err)
		_, err = rem.Sources("gh:1", "ep1", credgate.Codex)
		note(phase+" sources", err)
		note(phase+" put", rem.Put("gh:1", credgate.Codex, "a-new", credgate.Secret{RefreshToken: "rt-n"}))
		_, err = rem.Bind("f/a", "gh:1", "ep1", credgate.Codex, r.clk.now())
		note(phase+" bind", err)
		_, _, err = rem.Refresh(ctx, credgate.Codex, credgate.Secret{RefreshToken: "rt-x"})
		note(phase+" refresh", err)
		note(phase+" usage", rem.RecordUsage(credgate.PoolUsage{Principal: "gh:1", Provider: credgate.Codex, In: 1, At: r.clk.now()}))
		_, err = rem.Revocations()
		note(phase+" revocations", err)
		if ls := rem.Locked(); ls != nil {
			note(phase+" locked", errors.New(ls.Reason))
		}
		r.proxyPost(t, proxy, ProxyResolvePath, map[string]any{"cred": pass, "provider": credgate.Codex}, true)
		r.proxyPost(t, proxy, ProxyRebindPath, map[string]any{"cred": pass, "provider": credgate.Codex, "owner": "gh:1", "account": "a-own"}, true)
		r.proxyPost(t, proxy, ProxyFallbackPath, map[string]any{"cred": pass, "provider": credgate.Claude}, true)
		r.proxyPost(t, proxy, ProxyUsagePath, map[string]any{"cred": pass, "provider": credgate.Codex, "in": 1, "out": 1}, true)
	}
	coreSaw := func(phase string) {
		t.Helper()
		if !strings.Contains(r.log.String(), errMarker) {
			t.Fatalf("%s: the marker never reached the core's log — the failure was not exercised", phase)
		}
		r.log.Reset()
	}

	// storage
	sc := r.srv.deps.(*scrubbedStore)
	healthy := sc.in
	sc.in = failStore{healthy}
	exercise("storage")
	coreSaw("storage")
	sc.in = healthy

	// a provider's token endpoint: a refusal, then a transport error
	for _, m := range []int32{1, 2} {
		mode.Store(m)
		exercise("upstream")
		coreSaw("upstream")
	}
	mode.Store(0)

	// the KMS
	r.vault.SetLocked("kms: AccessDenied "+errMarker, r.clk.now())
	exercise("kms")
	coreSaw("kms")

	if strings.Contains(bodies.String(), errMarker) {
		t.Errorf("an answer carried the marker:\n%s", bodies.String())
	}
	if strings.Contains(hubLog.String(), errMarker) {
		t.Errorf("the hub's log carried the marker:\n%s", hubLog.String())
	}
	for _, e := range errs {
		if strings.Contains(e, errMarker) {
			t.Errorf("an error the hub read carried the marker: %s", e)
		}
	}
	if !bytes.Contains([]byte(bodies.String()), []byte(`"ref":"`)) {
		t.Error("no answer carried a reference")
	}
}

func (s *syncBuf) Reset() {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.b.Reset()
}
