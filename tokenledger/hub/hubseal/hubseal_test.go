package hubseal

import (
	"encoding/base64"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credvault"
)

// TestSameFormatAsTheVault: a blob the vault sealed opens under New with the
// same key and the other way round — the hub's own sealing is the vault's
// person sealing, nothing else; another key or another person opens nothing.
func TestSameFormatAsTheVault(t *testing.T) {
	key := make([]byte, 32)
	key[0] = 9
	sl, err := credvault.NewSealer(key)
	if err != nil {
		t.Fatal(err)
	}
	vault := &credvault.Vault{Sealer: sl}
	hub, err := New(key)
	if err != nil {
		t.Fatal(err)
	}
	blob, err := vault.SealPerson(map[string]string{"a": "b"}, "gh:1", "chat")
	if err != nil {
		t.Fatal(err)
	}
	var got map[string]string
	if err := hub.OpenPerson(blob, &got, "gh:1", "chat"); err != nil || got["a"] != "b" {
		t.Fatalf("the vault's blob under the hub's sealer: %v %v", got, err)
	}
	blob2, _ := hub.SealPerson("x", "gh:1", "chat")
	var s string
	if err := vault.OpenPerson(blob2, &s, "gh:1", "chat"); err != nil || s != "x" {
		t.Fatalf("the hub's blob under the vault: %q %v", s, err)
	}
	if err := hub.OpenPerson(blob, &got, "gh:2", "chat"); err == nil {
		t.Fatal("another person's blob opened")
	}
	other, _ := New(make([]byte, 32))
	if err := other.OpenPerson(blob, &got, "gh:1", "chat"); err == nil {
		t.Fatal("another key opened the blob")
	}
}

func TestLoad(t *testing.T) {
	env := map[string]string{}
	get := func(k string) string { return env[k] }
	if _, ok, err := Load(get); ok || err != nil {
		t.Fatalf("unset: %v %v", ok, err)
	}
	env[EnvKey] = "short"
	if _, ok, err := Load(get); !ok || err == nil {
		t.Fatalf("a bad key: %v %v", ok, err)
	}
	env[EnvKey] = base64.StdEncoding.EncodeToString(make([]byte, 32))
	if _, ok, err := Load(get); !ok || err == nil || !strings.Contains(err.Error(), "all zero") {
		t.Fatalf("an all-zero key (⑤b): %v %v", ok, err)
	}
	raw := make([]byte, 32)
	raw[31] = 1
	k := base64.StdEncoding.EncodeToString(raw)
	p := filepath.Join(t.TempDir(), "k")
	if err := os.WriteFile(p, []byte(k+"\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	env[EnvKey], env[EnvKey+"_FILE"] = "", p
	if s, ok, err := Load(get); !ok || err != nil || s == nil {
		t.Fatalf("from a file: %v %v", ok, err)
	}
}

// TestSameAs (⑤b): a hub key equal to the vault's is seen; another is not.
func TestSameAs(t *testing.T) {
	key := make([]byte, 32)
	key[0] = 7
	sl, err := credvault.NewSealer(key)
	if err != nil {
		t.Fatal(err)
	}
	vault := &credvault.Vault{Sealer: sl}
	same, _ := New(key)
	other := make([]byte, 32)
	other[0] = 8
	diff, _ := New(other)
	if !SameAs(same, vault) {
		t.Fatal("the vault's own key not seen")
	}
	if SameAs(diff, vault) || SameAs(same, nil) || SameAs(same, &credvault.Vault{}) {
		t.Fatal("another key, or no vault key, read as the same")
	}
}
