package main

import (
	"bytes"
	"crypto/rand"
	"encoding/base64"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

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
	if same, err := sealSame(v, nil, probe(vaultKey), 0); err != nil || !same {
		t.Fatalf("the vault's own key: same=%v %v; want same", same, err)
	}
	if same, err := sealSame(v, nil, probe(other), 0); err != nil || same {
		t.Fatalf("another key: same=%v %v; want different", same, err)
	}
	// the pre-KMS key still set beside KMS: the hub's key may be that one
	if same, err := sealSame(v, other, probe(other), 0); err != nil || !same {
		t.Fatalf("the legacy key: same=%v %v; want same", same, err)
	}
	// verification: a KMS vault still locked compares nothing — an error, never "different"
	locked := &credvault.Vault{}
	locked.SetLocked("unwrapping the data key from KMS", time.Now())
	if same, err := sealSame(locked, nil, probe(other), 200*time.Millisecond); err == nil || same || !strings.Contains(err.Error(), "没比成") {
		t.Fatalf("a locked vault: same=%v %v; want 没比成", same, err)
	}
	// unlocked while waiting: compared
	late := &credvault.Vault{}
	late.SetLocked("unwrapping the data key from KMS", time.Now())
	go func() { time.Sleep(150 * time.Millisecond); late.Unlock(sealer) }()
	if same, err := sealSame(late, nil, probe(vaultKey), 5*time.Second); err != nil || !same {
		t.Fatalf("unlocked within the wait: same=%v %v; want same", same, err)
	}
	if _, err := sealSame(v, nil, "not a probe!", 0); err == nil {
		t.Fatal("a garbage probe was read")
	}
	if err := credgateSealProbe(nil, func(string) string { return "" }, os.Stdout); err == nil {
		t.Fatal("a probe with no hub key")
	}
}
