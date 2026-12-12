package main

import (
	"crypto/ed25519"
	"encoding/base64"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/api"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// TestSvcTellCore: ccquota svc revoke / disable / enable tell a core that runs
// on its own, as the admin route does — embedded (no URL) nothing is asked
// and nothing changes; a core that cannot be told is an error that says the
// write stands in the database and how to retry (#5924 review).
func TestSvcTellCore(t *testing.T) {
	st, err := store.Open(filepath.Join(t.TempDir(), "hub.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	if err := st.EnsureSvc(); err != nil {
		t.Fatal(err)
	}
	if _, err := api.SvcCreate(st, "tellme", "pass:issue", "test", time.Now()); err != nil {
		t.Fatal(err)
	}
	t.Setenv("CCQUOTA_FLEET_CREDGATE_URL", "")
	if err := svcTellCore(st, "svc:tellme", "disable of svc:tellme"); err != nil {
		t.Fatalf("embedded: %v", err)
	}
	seed := ed25519.NewKeyFromSeed(make([]byte, ed25519.SeedSize)).Seed()
	t.Setenv("CCQUOTA_FLEET_CREDGATE_URL", "http://127.0.0.1:1")
	t.Setenv("CCQUOTA_FLEET_CREDGATE_KEY", "fgk_test")
	t.Setenv("CCQUOTA_FLEET_CREDGATE_SIGN_KEY", base64.StdEncoding.EncodeToString(seed))
	err = svcTellCore(st, "svc:tellme", "disable of svc:tellme")
	if err == nil || !strings.Contains(err.Error(), "was not told") || !strings.Contains(err.Error(), "ccquota svc push tellme") {
		t.Fatalf("a core nobody reaches: %v", err)
	}
}
