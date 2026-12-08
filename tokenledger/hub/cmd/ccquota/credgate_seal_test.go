package main

import (
	"bytes"
	"crypto/rand"
	"encoding/base64"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credvault"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/hubseal"
)

// TestCredgateSealCheck (⑤b review): a hub that does not hold the vault key
// cannot tell its own key is the vault's; the probe it prints, opened by the
// core's vault, can — the same key is found, another key is not, and the
// probe carries nothing of the key.
func TestCredgateSealCheck(t *testing.T) {
	vaultKey := make([]byte, 32)
	other := make([]byte, 32)
	_, _ = rand.Read(vaultKey)
	_, _ = rand.Read(other)
	sealer, err := credvault.NewSealer(vaultKey)
	if err != nil {
		t.Fatal(err)
	}
	v := &credvault.Vault{Sealer: sealer}
	probe := func(key []byte) string {
		t.Helper()
		f, err := os.Create(filepath.Join(t.TempDir(), "probe"))
		if err != nil {
			t.Fatal(err)
		}
		env := map[string]string{hubseal.EnvKey: base64.StdEncoding.EncodeToString(key)}
		if err := credgateSealProbe(nil, func(k string) string { return env[k] }, f); err != nil {
			t.Fatal(err)
		}
		f.Close()
		b, _ := os.ReadFile(f.Name())
		if bytes.Contains(b, key) || strings.Contains(string(b), base64.StdEncoding.EncodeToString(key)) {
			t.Fatal("the probe carries the key")
		}
		return string(b)
	}
	if same, err := sealSame(v, probe(vaultKey)); err != nil || !same {
		t.Fatalf("the vault's own key: same=%v %v; want same", same, err)
	}
	if same, err := sealSame(v, probe(other)); err != nil || same {
		t.Fatalf("another key: same=%v %v; want different", same, err)
	}
	if _, err := sealSame(v, "not a probe!"); err == nil {
		t.Fatal("a garbage probe was read")
	}
	if err := credgateSealProbe(nil, func(string) string { return "" }, os.Stdout); err == nil {
		t.Fatal("a probe with no hub key")
	}
}
