package credgate

import (
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"strings"
	"time"
)

// The relay pass frl2 (§2.17, P1 ③b): minted and verified by the core with
// the pass signing key (Deps.SignKey, the retiring SignPubPrev). Moved from
// hub/api (fleet_relay_frl2.go), byte for byte: the same claims JSON, the same
// signature, the same refusal words.
//
// What stays the hub's: which pass is a login's current one (the machine's
// `fleet.node_relay.` setting names its jti), the machine's trust and policy,
// frl1 (a random string whose hash the setting keeps) — ③c: the core's own
// relay pass rows, the trust a claim, the policy a pushed document.

const (
	RelayPass2Prefix = "frl2."
	// RelayPassTTL is an frl2 pass's life.
	RelayPassTTL = 4 * time.Hour
	// RelayPass2Word marks an frl2 jti in the machine's setting
	// (`<login>:frl2@<jti>`), beside frl1's bare hashes.
	RelayPass2Word = "frl2@"
)

// RelayPass2Claims is an frl2 pass's body.
type RelayPass2Claims struct {
	V         int    `json:"v"`
	JTI       string `json:"jti"`
	Machine   string `json:"machine"`
	Login     string `json:"login"`
	Principal string `json:"principal"`
	Iat       int64  `json:"iat"`
	Exp       int64  `json:"exp"`
}

// SignRelayPass2 is frl2.<base64url claims>.<base64url Ed25519 signature>.
func SignRelayPass2(c RelayPass2Claims, key ed25519.PrivateKey) string {
	raw, _ := json.Marshal(c)
	body := RelayPass2Prefix + base64.RawURLEncoding.EncodeToString(raw)
	return body + "." + base64.RawURLEncoding.EncodeToString(ed25519.Sign(key, []byte(body)))
}

// ParseRelayPass2 checks shape, signature and life under one key; the reason
// is what a refusal says.
func ParseRelayPass2(tok string, pub ed25519.PublicKey, now time.Time) (*RelayPass2Claims, string) {
	if !strings.HasPrefix(tok, RelayPass2Prefix) {
		return nil, "not a relay pass"
	}
	i := strings.LastIndexByte(tok, '.')
	if i <= len(RelayPass2Prefix) {
		return nil, "malformed relay pass"
	}
	sig, err := base64.RawURLEncoding.DecodeString(tok[i+1:])
	if err != nil || len(pub) != ed25519.PublicKeySize || !ed25519.Verify(pub, []byte(tok[:i]), sig) {
		return nil, "bad relay pass signature"
	}
	raw, err := base64.RawURLEncoding.DecodeString(tok[len(RelayPass2Prefix):i])
	if err != nil {
		return nil, "malformed relay pass"
	}
	var c RelayPass2Claims
	if json.Unmarshal(raw, &c) != nil || c.V != 2 || c.JTI == "" || c.Machine == "" || c.Login == "" {
		return nil, "malformed relay pass"
	}
	if now.Unix() >= c.Exp {
		return &c, "relay pass expired"
	}
	return &c, ""
}

// relayPubs are the keys an frl2 verifies under: the current one, then the
// retiring one.
func (e embedded) relayPubs() []ed25519.PublicKey {
	if len(e.d.SignKey) != ed25519.PrivateKeySize {
		return nil
	}
	out := []ed25519.PublicKey{e.d.SignKey.Public().(ed25519.PublicKey)}
	if len(e.d.SignPubPrev) == ed25519.PublicKeySize {
		out = append(out, e.d.SignPubPrev)
	}
	return out
}

// MintRelayPass2 is a new frl2 pass for login on machine, and the setting
// word that names it as the login's current one. The caller has checked
// that a signing key is set.
func (e embedded) MintRelayPass2(machine, login, principal string, now time.Time) (tok, word string, exp time.Time, err error) {
	var b [16]byte
	if _, err := rand.Read(b[:]); err != nil {
		return "", "", time.Time{}, err
	}
	jti := hex.EncodeToString(b[:])
	exp = now.Add(RelayPassTTL)
	tok = SignRelayPass2(RelayPass2Claims{V: 2, JTI: jti, Machine: machine, Login: login, Principal: principal,
		Iat: now.Unix(), Exp: exp.Unix()}, e.d.SignKey)
	return tok, RelayPass2Word + jti, exp, nil
}

// VerifyRelayPass2 is an frl2 pass's signature and life under the current
// key, then the retiring one; why "" = it holds (the hub still asks whether
// it is the login's current pass, and the machine's trust and policy).
func (e embedded) VerifyRelayPass2(tok string, now time.Time) (*RelayPass2Claims, string) {
	if len(e.d.SignKey) != ed25519.PrivateKeySize {
		return nil, "relay passes v2 are off on this hub"
	}
	var c *RelayPass2Claims
	why := "bad relay pass signature"
	for _, pub := range e.relayPubs() {
		if c, why = ParseRelayPass2(tok, pub, now); why != "bad relay pass signature" {
			break
		}
	}
	return c, why
}
