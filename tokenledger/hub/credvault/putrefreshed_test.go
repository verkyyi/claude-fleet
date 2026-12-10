package credvault

import (
	"context"
	"errors"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate/corestore"
)

// failingPuts is a store whose next fails PutCredential calls fail.
type failingPuts struct {
	corestore.Store
	fails atomic.Int64
}

func (f *failingPuts) PutCredential(principal, provider, account string, secret []byte, kind string, exp *time.Time, at time.Time) error {
	if f.fails.Add(-1) >= 0 {
		return errors.New("disk I/O error")
	}
	return f.Store.PutCredential(principal, provider, account, secret, kind, exp, at)
}

func storedRefresh(t *testing.T, v *Vault, principal, provider, account string) string {
	t.Helper()
	c, err := v.Store.Credential(principal, provider, account)
	if err != nil {
		return ""
	}
	var s Secret
	if err := v.Sealer.Open(c.SecretSealed, &s, principal, provider, account, "secret"); err != nil {
		t.Fatal(err)
	}
	return s.RefreshToken
}

// A pasted refresh token is refreshed once and the rotated one is what is
// stored; a refused one stores nothing.
func TestPutRefreshedStoresRotated(t *testing.T) {
	r := &countingRefresher{ttl: time.Hour}
	v := newVault(t, r)
	rotated, err := v.PutRefreshed(context.Background(), "pool", Claude, "main", Secret{RefreshToken: "RT-pasted"}, nil)
	if err != nil || !rotated || r.n.Load() != 1 {
		t.Fatalf("put: rotated=%v err=%v refreshes=%d", rotated, err, r.n.Load())
	}
	if got := storedRefresh(t, v, "pool", Claude, "main"); got != "RT-1" {
		t.Fatalf("stored %q, want the rotated RT-1", got)
	}
	// pasted again (here or under another label): spent, not refreshed twice
	for _, acct := range []string{"main", "again"} {
		if _, err := v.PutRefreshed(context.Background(), "pool", Claude, acct, Secret{RefreshToken: "RT-pasted"}, nil); !errors.Is(err, ErrTokenSpent) || r.n.Load() != 1 {
			t.Fatalf("the pasted token again as %s: err=%v refreshes=%d; want ErrTokenSpent after one", acct, err, r.n.Load())
		}
	}
	r.fail.Store(true)
	if _, err := v.PutRefreshed(context.Background(), "pool", Claude, "other", Secret{RefreshToken: "RT-bad"}, nil); err == nil {
		t.Fatal("a refused refresh token was stored")
	}
	if got := storedRefresh(t, v, "pool", Claude, "other"); got != "" {
		t.Fatalf("a refused token left a row: %q", got)
	}
}

// The store failing right after the provider rotated the token: retried, so
// a store that comes back keeps the rotated token; one that never does says
// ErrRotatedUnsaved (the account must be signed in again), never "unchecked".
func TestPutRefreshedStoreFails(t *testing.T) {
	r := &countingRefresher{ttl: time.Hour}
	v := newVault(t, r)
	fs := &failingPuts{Store: v.Store}
	v.Store = fs
	putRetryWait = time.Millisecond
	t.Cleanup(func() { putRetryWait = 250 * time.Millisecond })

	fs.fails.Store(int64(putRetries - 1))
	if rotated, err := v.PutRefreshed(context.Background(), "pool", Codex, "a", Secret{RefreshToken: "RT-pasted", AccountID: "acct"}, nil); err != nil || !rotated {
		t.Fatalf("a store that comes back: rotated=%v err=%v", rotated, err)
	}
	if got := storedRefresh(t, v, "pool", Codex, "a"); got != "RT-1" || r.n.Load() != 1 {
		t.Fatalf("stored %q after %d refreshes; want RT-1 after one", got, r.n.Load())
	}

	fs.fails.Store(int64(putRetries))
	_, err := v.PutRefreshed(context.Background(), "pool", Codex, "b", Secret{RefreshToken: "RT-other", AccountID: "acct"}, nil)
	if !errors.Is(err, ErrRotatedUnsaved) {
		t.Fatalf("a store that never comes back: %v; want ErrRotatedUnsaved", err)
	}

	// the hub giving up mid-call does not cut the store after the rotation
	fs.fails.Store(1)
	ctx, cancel := context.WithCancel(context.Background())
	r.delay = 30 * time.Millisecond
	go func() { time.Sleep(10 * time.Millisecond); cancel() }()
	if _, err := v.PutRefreshed(ctx, "pool", Codex, "c", Secret{RefreshToken: "RT-third", AccountID: "acct"}, nil); err != nil {
		t.Fatalf("cancelled during the refresh: %v", err)
	}
	if got := storedRefresh(t, v, "pool", Codex, "c"); got == "" || got == "RT-third" {
		t.Fatalf("the rotated token was lost to the caller's cancel: %q", got)
	}
}

// A token the vault already stores is never refreshed by a put alongside a
// lease of it (two refreshes of one refresh token read as reuse): the lease's
// refresh is the only one, and the put of the token it rotated meanwhile is
// refused as spent (ErrTokenSpent) — never answered as stored.
func TestPutRefreshedBesideLease(t *testing.T) {
	r := &countingRefresher{ttl: time.Hour, delay: 50 * time.Millisecond}
	v := newVault(t, r)
	if err := v.Put("pool", Claude, "main", Secret{RefreshToken: "RT-0"}); err != nil {
		t.Fatal(err)
	}
	var wg sync.WaitGroup
	var leaseErr, putErr error
	wg.Add(2)
	go func() { defer wg.Done(); _, leaseErr = v.Lease(context.Background(), "pool", Claude, "main") }()
	go func() {
		defer wg.Done()
		time.Sleep(10 * time.Millisecond) // the lease is refreshing
		_, putErr = v.PutRefreshed(context.Background(), "pool", Claude, "main", Secret{RefreshToken: "RT-0"}, nil)
	}()
	wg.Wait()
	if leaseErr != nil {
		t.Fatalf("lease: %v", leaseErr)
	}
	if r.n.Load() != 1 {
		t.Fatalf("%d refreshes of one token; want the lease's alone", r.n.Load())
	}
	if !errors.Is(putErr, ErrTokenSpent) {
		t.Fatalf("the put of the token the lease rotated meanwhile: %v; want ErrTokenSpent", putErr)
	}
	if got := storedRefresh(t, v, "pool", Claude, "main"); got != "RT-1" {
		t.Fatalf("the put stored the spent token over its successor: %q", got)
	}
	r.n.Store(0)
	if rotated, err := v.PutRefreshed(context.Background(), "pool", Claude, "alias", Secret{RefreshToken: storedRefresh(t, v, "pool", Claude, "main")}, nil); err != nil || rotated || r.n.Load() != 0 {
		t.Fatalf("a token already stored under another label: rotated=%v err=%v refreshes=%d", rotated, err, r.n.Load())
	}
}

// A stored row this key cannot open (sealed under an older key): putLocked
// would refuse to store beside it, so the put fails BEFORE the refresh —
// the pasted token is not used (ErrPutNotStarted), nothing is stored.
func TestPutRefreshedUnopenableRowSpendsNothing(t *testing.T) {
	r := &countingRefresher{ttl: time.Hour}
	v := newVault(t, r)
	oldKey := make([]byte, 32)
	for i := range oldKey {
		oldKey[i] = byte(200 - i)
	}
	old, err := NewSealer(oldKey)
	if err != nil {
		t.Fatal(err)
	}
	blob, err := old.Seal(Secret{RefreshToken: "RT-elsewhere"}, "pool", Claude, "stale", "secret")
	if err != nil {
		t.Fatal(err)
	}
	if err := v.Store.PutCredential("pool", Claude, "stale", blob, "oauth", nil, time.Now()); err != nil {
		t.Fatal(err)
	}
	_, err = v.PutRefreshed(context.Background(), "pool", Claude, "main", Secret{RefreshToken: "RT-pasted"}, nil)
	if !errors.Is(err, ErrPutNotStarted) {
		t.Fatalf("beside a row the key cannot open: %v; want ErrPutNotStarted", err)
	}
	if r.n.Load() != 0 {
		t.Fatalf("the pasted token was refreshed %d time(s) on a put that cannot store", r.n.Load())
	}
	if got := storedRefresh(t, v, "pool", Claude, "main"); got != "" {
		t.Fatalf("a row was stored: %q", got)
	}
}

// The in-process locks are waited for within putLockWait, never without end:
// a lease holding the row past the budget makes the put ErrPutNotStarted,
// the token unused.
func TestPutRefreshedLockBudget(t *testing.T) {
	r := &countingRefresher{ttl: time.Hour}
	v := newVault(t, r)
	putLockWait = 50 * time.Millisecond
	t.Cleanup(func() { putLockWait = 3 * time.Second })
	m := v.lock("pool", Claude, "main")
	m.Lock()
	start := time.Now()
	_, err := v.PutRefreshed(context.Background(), "pool", Claude, "main", Secret{RefreshToken: "RT-pasted"}, nil)
	m.Unlock()
	if !errors.Is(err, ErrPutNotStarted) || r.n.Load() != 0 {
		t.Fatalf("a held row lock: err=%v refreshes=%d; want ErrPutNotStarted, none", err, r.n.Load())
	}
	if d := time.Since(start); d > time.Second {
		t.Fatalf("waited %v for a lock budgeted at %v", d, putLockWait)
	}
}
