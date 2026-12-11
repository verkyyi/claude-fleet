package main

import (
	"bytes"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/api"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credvault"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/hubseal"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// TestCredgateResealCLI: `ccquota credgate reseal-hub` on the hub's database
// with both keys moves a vault-sealed blob to the hub's own key and --back
// moves it back; a dry run writes nothing; no hub key, no vault key, or the
// same key for both is refused before anything is read.
func TestCredgateResealCLI(t *testing.T) {
	t.Setenv("CCQUOTA_DB_URL", "")
	t.Setenv("CCQUOTA_FLEET_CRED_KMS_KEY_ID", "")
	vk, hk := make([]byte, 32), make([]byte, 32)
	_, _ = rand.Read(vk)
	_, _ = rand.Read(hk)
	db := filepath.Join(t.TempDir(), "hub.db")
	st, err := store.Open(db)
	if err != nil {
		t.Fatal(err)
	}
	if err := st.EnsureNodes(); err != nil {
		t.Fatal(err)
	}
	sl, _ := credvault.NewSealer(vk)
	vault := &credvault.Vault{Sealer: sl}
	own, _ := hubseal.New(hk)
	now := time.Now()
	blob, _ := vault.SealPerson(json.RawMessage(`{"m":1}`), "gh:3", "trial-convo")
	if err := st.PutTrialConvo("gh:3", blob, now.Add(time.Hour), now); err != nil {
		t.Fatal(err)
	}
	st.Close()
	opensUnder := func(s hubseal.Sealer) bool {
		t.Helper()
		st, err := store.Open(db)
		if err != nil {
			t.Fatal(err)
		}
		defer st.Close()
		c, _ := st.TrialConvo("gh:3", time.Now())
		var raw json.RawMessage
		return c != nil && s.OpenPerson(c.Sealed, &raw, "gh:3", "trial-convo") == nil
	}
	run := func(args ...string) (string, error) {
		var out bytes.Buffer
		err := credgateResealTo(append([]string{"--db", db, "--wait", "1s"}, args...), &out)
		return out.String(), err
	}
	b64 := base64.StdEncoding.EncodeToString

	t.Setenv("CCQUOTA_FLEET_CRED_KEY", b64(vk))
	t.Setenv(hubseal.EnvKey, "")
	if _, err := run(); err == nil || !strings.Contains(err.Error(), hubseal.EnvKey) {
		t.Fatalf("no hub key: %v", err)
	}
	t.Setenv(hubseal.EnvKey, b64(vk))
	if _, err := run(); err == nil || !strings.Contains(err.Error(), "IS the vault key") {
		t.Fatalf("the same key: %v", err)
	}
	t.Setenv(hubseal.EnvKey, b64(hk))
	t.Setenv("CCQUOTA_FLEET_CRED_KEY", "")
	if _, err := run(); err == nil || !strings.Contains(err.Error(), "no vault key") {
		t.Fatalf("no vault key: %v", err)
	}
	t.Setenv("CCQUOTA_FLEET_CRED_KEY", b64(vk))

	out, err := run("--dry-run")
	if err != nil || !strings.Contains(out, "hub_trial_convos   rows 1 · moved 1") || !opensUnder(vault) {
		t.Fatalf("dry run: %v\n%s", err, out)
	}
	if _, err = run(); err == nil || !strings.Contains(err.Error(), "--hub-stopped") || !opensUnder(vault) {
		t.Fatalf("wrote without --hub-stopped: %v", err)
	}
	live := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {}))
	defer live.Close()
	if _, err = run("--hub-stopped", "--hub-url", live.URL); err == nil || !strings.Contains(err.Error(), "a hub answers") {
		t.Fatalf("a live hub: %v", err)
	}
	// /healthz: an ingress's 404 is no hub; a 503 or no answer at all cannot tell
	front := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { w.WriteHeader(http.StatusNotFound) }))
	defer front.Close()
	if err := resealHubProbe(front.URL, false, &bytes.Buffer{}); err != nil {
		t.Fatalf("an ingress's 404 refused: %v", err)
	}
	busy := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { w.WriteHeader(http.StatusServiceUnavailable) }))
	defer busy.Close()
	if err := resealHubProbe(busy.URL, false, &bytes.Buffer{}); err == nil || !strings.Contains(err.Error(), "--hub-unsure-ok") {
		t.Fatalf("a 503 taken as stopped: %v", err)
	}
	gone := httptest.NewServer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) {}))
	goneURL := gone.URL
	gone.Close()
	if _, err = run("--hub-stopped", "--hub-url", goneURL); err == nil || !strings.Contains(err.Error(), "did not answer") || !opensUnder(vault) {
		t.Fatalf("no answer taken as stopped: %v", err)
	}
	if err := resealHubProbe(goneURL, true, &bytes.Buffer{}); err != nil {
		t.Fatalf("--hub-unsure-ok: %v", err)
	}
	// the target key's fingerprint: --fingerprint prints it, a wrong one refuses
	fpOut, err := run("--fingerprint")
	if err != nil || !strings.Contains(fpOut, hubseal.EnvKey+" fp ") || !strings.Contains(fpOut, "vault key fp ") {
		t.Fatalf("--fingerprint: %v\n%s", err, fpOut)
	}
	hfp := hubseal.Fingerprint(own)
	if len(hfp) != 16 || !strings.Contains(fpOut, hfp) || strings.Contains(fpOut, b64(hk)) {
		t.Fatalf("fingerprint %q\n%s", hfp, fpOut)
	}
	if _, err = run("--hub-stopped", "--expect-target-fp", "0123456789abcdef"); err == nil || !strings.Contains(err.Error(), "nothing written") || !opensUnder(vault) {
		t.Fatalf("a wrong target fingerprint: %v", err)
	}
	if out, err = run("--hub-stopped", "--expect-target-fp", hfp); err != nil || !opensUnder(own) || opensUnder(vault) || !strings.Contains(out, "nothing left to move") {
		t.Fatalf("move: %v\n%s", err, out)
	}
	if out, err = run("--hub-stopped"); err != nil || !strings.Contains(out, "moved 0 · already 1") {
		t.Fatalf("again: %v\n%s", err, out)
	}
	// keys that open nothing: a wrong key is an error, not a quiet 0
	other := make([]byte, 32)
	_, _ = rand.Read(other)
	t.Setenv(hubseal.EnvKey, b64(other))
	if _, err = run("--dry-run"); err == nil || !strings.Contains(err.Error(), "opens under neither key") {
		t.Fatalf("a wrong key passed: %v", err)
	}
	if _, err = run("--dry-run", "--force"); err != nil {
		t.Fatalf("--force: %v", err)
	}
	t.Setenv(hubseal.EnvKey, b64(hk))
	if out, err = run("--back", "--hub-stopped"); err != nil || !opensUnder(vault) || !strings.Contains(out, "→ vault key") {
		t.Fatalf("back: %v\n%s", err, out)
	}
	if strings.Contains(out, b64(vk)) || strings.Contains(out, b64(hk)) {
		t.Fatal("a key in the output")
	}
}

// TestCredgateResealKMSNoKey: with KMS the vault's data key must already be in
// the database — the command never makes one (nor calls KMS for it).
func TestCredgateResealKMSNoKey(t *testing.T) {
	t.Setenv("CCQUOTA_DB_URL", "")
	t.Setenv("CCQUOTA_FLEET_CRED_KEY", "")
	t.Setenv("CCQUOTA_FLEET_CRED_KMS_KEY_ID", "alias/vault")
	t.Setenv("CCQUOTA_FLEET_CRED_KMS_ENDPOINT", "http://127.0.0.1:1")
	hk := make([]byte, 32)
	_, _ = rand.Read(hk)
	t.Setenv(hubseal.EnvKey, base64.StdEncoding.EncodeToString(hk))
	db := filepath.Join(t.TempDir(), "hub.db")
	st, err := store.Open(db)
	if err != nil {
		t.Fatal(err)
	}
	if err := st.EnsureNodes(); err != nil {
		t.Fatal(err)
	}
	st.Close()
	err = credgateResealTo([]string{"--db", db, "--dry-run"}, &bytes.Buffer{})
	if err == nil || !strings.Contains(err.Error(), "holds no wrapped data key") {
		t.Fatalf("%v", err)
	}
	st, _ = store.Open(db)
	defer st.Close()
	if _, err := st.VaultKey(); !errors.Is(err, store.ErrNoVaultKey) {
		t.Fatalf("a data key was installed: %v", err)
	}
}

// TestHubResealWrongKeyPartial: after a partial run the rows left all opening
// under neither key is still a wrong key; a run that moved some is not.
func TestHubResealWrongKeyPartial(t *testing.T) {
	for _, c := range []struct {
		t    api.HubResealTable
		want bool
	}{
		{api.HubResealTable{Rows: 3, Unopened: 3}, true},
		{api.HubResealTable{Rows: 3, Already: 2, Unopened: 1}, true},
		{api.HubResealTable{Rows: 3, Already: 1, Moved: 1, Unopened: 1}, false},
		{api.HubResealTable{Rows: 3, Already: 3}, false},
		{api.HubResealTable{}, false},
	} {
		if got := c.t.WrongKey(); got != c.want {
			t.Fatalf("%+v: %v", c.t, got)
		}
	}
}
