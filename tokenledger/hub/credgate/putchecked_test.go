package credgate

import (
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"sync/atomic"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate/corestore"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credvault"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// putFails is a core store whose credential writes fail while on.
type putFails struct {
	corestore.Store
	on atomic.Bool
}

func (p *putFails) PutCredential(principal, provider, account string, secret []byte, kind string, exp *time.Time, at time.Time) error {
	if p.on.Load() {
		return errors.New("disk I/O error")
	}
	return p.Store.PutCredential(principal, provider, account, secret, kind, exp, at)
}

type rotating struct{ n atomic.Int64 }

func (r *rotating) Refresh(_ context.Context, _ string, s Secret) (Access, Secret, error) {
	r.n.Add(1)
	next := s
	next.RefreshToken = s.RefreshToken + "-next"
	exp := time.Now().Add(time.Hour)
	return Access{AccessToken: "AT", ExpiresAt: &exp}, next, nil
}

// PutChecked's answers when the core's own store fails (P2b review): a
// probed setup-token not stored is store_failed (503, nothing changed), a
// refresh token rotated and not stored is token_unsaved (503); a secret Put
// would refuse is secret_bad (400, Validate's own words) — never a 400 for the
// core's store, never the internal word.
func TestPutCheckedStoreAnswers(t *testing.T) {
	st, err := store.Open(filepath.Join(t.TempDir(), "core.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { st.Close() })
	if err := st.EnsureNodes(); err != nil {
		t.Fatal(err)
	}
	sealer, err := credvault.NewSealer(make([]byte, 32))
	if err != nil {
		t.Fatal(err)
	}
	ps := &putFails{Store: st}
	v := &credvault.Vault{Store: ps, Sealer: sealer, Refresher: &rotating{},
		ProbeSetup: func(context.Context, string) error { return nil }}
	core := Embed(v)
	ctx := context.Background()
	refusal(t, core.PutChecked(ctx, "pool", Claude, "x", Secret{SetupToken: "nope"}), 400, CodeSecretBad)
	ps.on.Store(true)
	refusal(t, core.PutChecked(ctx, "pool", Claude, "st", Secret{SetupToken: "sk-ant-oat01-GOOD"}), 503, CodeStoreFailed)
	refusal(t, core.PutChecked(ctx, "pool", Codex, "rt", Secret{RefreshToken: "rt-1", AccountID: "a"}), 503, CodeTokenUnsaved)
	ps.on.Store(false)
	if err := core.PutChecked(ctx, "pool", Codex, "rt2", Secret{RefreshToken: "rt-2", AccountID: "a"}); err != nil {
		t.Fatal(err)
	}
	// the same token again: rotated already, so refused — never a 200 that kept nothing
	refusal(t, core.PutChecked(ctx, "pool", Codex, "rt2", Secret{RefreshToken: "rt-2", AccountID: "a"}), 409, CodeTokenSpent)
	// a row the core's key cannot open: store_failed before the refresh, the token unused
	other, err := credvault.NewSealer(append(make([]byte, 31), 9))
	if err != nil {
		t.Fatal(err)
	}
	blob, err := other.Seal(Secret{RefreshToken: "rt-x", AccountID: "a"}, "pool", Codex, "sealed-elsewhere", "secret")
	if err != nil {
		t.Fatal(err)
	}
	if err := st.PutCredential("pool", Codex, "sealed-elsewhere", blob, "oauth", nil, time.Now()); err != nil {
		t.Fatal(err)
	}
	r := v.Refresher.(*rotating)
	before := r.n.Load()
	refusal(t, core.PutChecked(ctx, "pool", Codex, "rt3", Secret{RefreshToken: "rt-3", AccountID: "a"}), 503, CodeStoreFailed)
	if r.n.Load() != before {
		t.Fatal("the pasted token was refreshed on a put that could not store")
	}
}

// The setup-token probe: 401 is a refused token; a 403 — a region, an
// organisation's policy, a WAF, it cannot tell — could not be checked, never
// token_invalid; 200 / 429 are good.
func TestClaudeSetupProbeStatuses(t *testing.T) {
	status := atomic.Int64{}
	body := atomic.Value{}
	body.Store("")
	up := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(int(status.Load()))
		_, _ = w.Write([]byte(body.Load().(string)))
	}))
	t.Cleanup(up.Close)
	probe := ClaudeSetupProbe(nil, up.URL+"/v1/messages")
	for _, c := range []struct {
		status  int
		body    string
		invalid bool
		ok      bool
	}{
		{200, "{}", false, true},
		{429, "{}", false, true},
		{401, `{"error":{"type":"authentication_error"}}`, true, false},
		{403, `{"error":{"type":"permission_error","message":"organization disabled"}}`, false, false},
		{403, `{"error":{"type":"forbidden","message":"unsupported_country"}}`, false, false},
		{500, "{}", false, false},
	} {
		status.Store(int64(c.status))
		body.Store(c.body)
		err := probe(context.Background(), "sk-ant-oat01-X")
		if (err == nil) != c.ok || errors.Is(err, ErrTokenInvalid) != c.invalid {
			t.Fatalf("%d %s: %v", c.status, c.body, err)
		}
	}
}
