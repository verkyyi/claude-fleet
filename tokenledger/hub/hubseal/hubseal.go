// Package hubseal is the hub's own sealing (CRED-GATEWAY.md §7 ④, the
// guard's (c) group): a person's data the hub keeps at rest — the chat
// mirror, a LivePage key, a trial's kept conversation — sealed under a key
// derived for that principal and purpose. It is not the credential core:
// embedded, api hands the vault itself as the Sealer (the same key, the same
// ciphertext format, every existing blob opens); with the core on its own
// the hub seals under a key of its own, CCQUOTA_FLEET_HUB_SEAL_KEY. Moving
// existing blobs from one key to the other is P2's, not this package's.
package hubseal

import (
	"encoding/base64"
	"errors"
	"fmt"
	"os"
	"strings"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credvault"
)

// Sealer seals and opens a person's own data. *credvault.Vault is one.
type Sealer interface {
	SealPerson(data any, principal, purpose string) ([]byte, error)
	OpenPerson(blob []byte, data any, principal, purpose string) error
}

var _ Sealer = (*credvault.Vault)(nil)

// New is a Sealer under key (32 bytes): the vault's own person sealing —
// the same derivation and format — with no store and no credential.
func New(key []byte) (Sealer, error) {
	sl, err := credvault.NewSealer(key)
	if err != nil {
		return nil, err
	}
	return &credvault.Vault{Sealer: sl}, nil
}

// EnvKey names the hub's own sealing key (32 bytes base64; _FILE = a path).
const EnvKey = "CCQUOTA_FLEET_HUB_SEAL_KEY"

// Load reads the hub's own sealing key from getenv: ok false when unset. A
// key that is set but unreadable or not 32 bytes is an error.
func Load(getenv func(string) string) (Sealer, bool, error) {
	raw := strings.TrimSpace(getenv(EnvKey))
	if path := getenv(EnvKey + "_FILE"); path != "" {
		b, err := os.ReadFile(path)
		if err != nil {
			return nil, true, fmt.Errorf("%s_FILE: %w", EnvKey, err)
		}
		raw = strings.TrimSpace(string(b))
	}
	if raw == "" {
		return nil, false, nil
	}
	for _, enc := range []*base64.Encoding{base64.StdEncoding, base64.RawStdEncoding, base64.URLEncoding, base64.RawURLEncoding} {
		if k, err := enc.DecodeString(raw); err == nil && len(k) == 32 {
			if allZero(k) {
				// a placeholder, not a key (⑤b): every blob sealed under it
				// opens for anyone who guesses that
				return nil, true, errors.New(EnvKey + ": all zero bytes — not a key (openssl rand -base64 32)")
			}
			s, err := New(k)
			return s, true, err
		}
	}
	return nil, true, errors.New(EnvKey + ": must be 32 bytes, base64 encoded (openssl rand -base64 32)")
}

func allZero(k []byte) bool {
	for _, b := range k {
		if b != 0 {
			return false
		}
	}
	return true
}

// Fingerprint names s's key without giving it away (credvault's
// Sealer.Fingerprint); "" for a Sealer that is not a vault.
func Fingerprint(s Sealer) string {
	if v, ok := s.(*credvault.Vault); ok {
		return v.Fingerprint()
	}
	return ""
}

// SameAs is whether s seals under the vault v's key (⑤b): a probe sealed by
// s that v opens. The hub's own key must not be the vault's — the core on
// its own holds the vault key, the hub must not hold it too.
func SameAs(s Sealer, v *credvault.Vault) bool {
	if s == nil || v == nil || v.Sealer == nil {
		return false
	}
	const principal, purpose = "hubseal-probe", "hubseal-same-key"
	blob, err := s.SealPerson("probe", principal, purpose)
	if err != nil {
		return false
	}
	var got string
	return v.OpenPerson(blob, &got, principal, purpose) == nil && got == "probe"
}
