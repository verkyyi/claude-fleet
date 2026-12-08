package main

import (
	"crypto/ed25519"
	"encoding/base64"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// TestCredgateRemoteOffByDefault: no CCQUOTA_FLEET_CREDGATE_URL, no remote
// core — the embedded one, as before.
func TestCredgateRemoteOffByDefault(t *testing.T) {
	t.Setenv("CCQUOTA_FLEET_CREDGATE_URL", "")
	t.Setenv("CCQUOTA_FLEET_OAUTH_REFRESH_VIA", "node") // embedded: still allowed
	rem, err := credgateRemote()
	if rem != nil || err != nil {
		t.Fatalf("unset URL: %v %v", rem, err)
	}
}

// TestCredgateRefreshViaNodeRefused (§5.6, BREAK-IT
// credgate-refresh-via-node-remote): remote + node refuses to start, on the
// hub and on the core.
func TestCredgateRefreshViaNodeRefused(t *testing.T) {
	dir := t.TempDir()
	_, priv, _ := ed25519.GenerateKey(nil)
	seedFile := filepath.Join(dir, "seed")
	os.WriteFile(seedFile, []byte(base64.StdEncoding.EncodeToString(priv.Seed())), 0o600)
	t.Setenv("CCQUOTA_FLEET_CREDGATE_URL", "http://127.0.0.1:1")
	t.Setenv("CCQUOTA_FLEET_CREDGATE_KEY", "fgk_abcdefgh_"+strings.Repeat("A", 43))
	t.Setenv("CCQUOTA_FLEET_CREDGATE_SIGN_KEY_FILE", seedFile)
	t.Setenv("CCQUOTA_FLEET_OAUTH_REFRESH_VIA", "node")
	if _, err := credgateRemote(); err == nil || !strings.Contains(err.Error(), "§5.6") {
		t.Fatalf("hub, remote + node: %v", err)
	}
	if err := credgateServe([]string{"--db", filepath.Join(dir, "core.db")}); err == nil || !strings.Contains(err.Error(), "§5.6") {
		t.Fatalf("core + node: %v", err)
	}
	t.Setenv("CCQUOTA_FLEET_OAUTH_REFRESH_VIA", "direct")
	rem, err := credgateRemote()
	if err != nil || rem == nil {
		t.Fatalf("remote + direct: %v %v", rem, err)
	}
}

// TestCredgateServeLoopbackOnly: a bind past loopback needs TLS.
func TestCredgateServeLoopbackOnly(t *testing.T) {
	t.Setenv("CCQUOTA_FLEET_OAUTH_REFRESH_VIA", "")
	err := credgateServe([]string{"--addr", "0.0.0.0:0", "--db", filepath.Join(t.TempDir(), "core.db")})
	if err == nil || !strings.Contains(err.Error(), "not loopback") {
		t.Fatalf("a public bind without TLS: %v", err)
	}
}
