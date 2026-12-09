package main

import (
	"bytes"
	"encoding/base64"
	"log"
	"path/filepath"
	"strings"
	"testing"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// TestStartLinesSayTheTruth (P1 acceptance): the hub's start-up lines
// embedded are word for word what they were; a hub with the core on its own
// says the vault and the passes are the core's, not «off»; the core does not
// claim the hub's /v1/node/credentials.
func TestStartLinesSayTheTruth(t *testing.T) {
	st, err := store.Open(filepath.Join(t.TempDir(), "x.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	capture := func(f func()) string {
		var b bytes.Buffer
		prev := log.Writer()
		log.SetOutput(&b)
		defer log.SetOutput(prev)
		f()
		return b.String()
	}
	key := base64.StdEncoding.EncodeToString(bytes.Repeat([]byte{3}, 32))
	for _, k := range []string{"CCQUOTA_FLEET_CRED_KEY", "CCQUOTA_FLEET_CRED_KEY_FILE", "CCQUOTA_FLEET_CRED_KMS_KEY_ID", "CCQUOTA_FLEET_CREDGATE_URL"} {
		t.Setenv(k, "")
	}

	// embedded, no key: as before
	out := capture(func() { _, _ = fleetVault(true, st) })
	if !strings.Contains(out, "fleet: credential vault off (set CCQUOTA_FLEET_CRED_KMS_KEY_ID") {
		t.Errorf("embedded, no key: %q", out)
	}
	// embedded, a key: as before
	t.Setenv("CCQUOTA_FLEET_CRED_KEY", key)
	out = capture(func() { _, _ = fleetVault(true, st) })
	if !strings.Contains(out, "fleet: credential vault on — nodes lease at /v1/node/credentials, audit at /credentials") {
		t.Errorf("embedded, a key: %q", out)
	}
	// the core: no hub route claimed
	out = capture(func() { _, _ = fleetVaultFor(true, st, true) })
	if strings.Contains(out, "/v1/node/credentials") || !strings.Contains(out, "credgate: credential vault on") {
		t.Errorf("the core: %q", out)
	}
	// a remote hub with no key: the vault is the core's
	t.Setenv("CCQUOTA_FLEET_CRED_KEY", "")
	t.Setenv("CCQUOTA_FLEET_CREDGATE_URL", "http://127.0.0.1:1")
	out = capture(func() { _, _ = fleetVault(true, st) })
	if strings.Contains(out, "vault off") || !strings.Contains(out, "the credential vault is the credential gateway core's") {
		t.Errorf("a remote hub, no key: %q", out)
	}
}
