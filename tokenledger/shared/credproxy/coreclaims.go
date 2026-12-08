package credproxy

import (
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"net/http"
	"time"
)

// The proxy as a caller of the credential gateway core (docs/dev/CRED-GATEWAY.md
// §5.4, P1 ⑤a). Pointed at the core instead of the hub, the proxy is a narrow
// caller — scope proxy, no subjects — and its four callbacks pass the same four
// gates as the core's /v1/gw/ routes: its key, the scope, signed claims bound
// to the method, path and body, and the replay cache. CoreSigner writes those
// claims. Pointed at the hub (no CoreSigner, the default) nothing here runs:
// the callbacks carry the bearer alone, byte for byte as before.
//
// The format is the core's (hub/credgate/claims.go, `fga1.`): this module
// cannot import the hub's, so the few lines are written here and the core's
// server tests sign with this one (TestProxySignerInterop).

// CoreClaimsHeader carries the signed claims (credgate.ClaimsHeader).
const CoreClaimsHeader = "X-Credgate-Claims"

// CoreActProxy is the action a callback's claims are signed for
// (credgate.ActProxy).
const CoreActProxy = "proxy"

const (
	coreClaimsPrefix = "fga1."
	coreClaimsLife   = 60 * time.Second
)

// CoreSigner signs the proxy's callbacks to a core: Caller is its caller id
// on the core (the issuer), Audience the core's id, Key its Ed25519 claims key.
type CoreSigner struct {
	Caller   string
	Audience string
	Key      ed25519.PrivateKey
	Now      func() time.Time
}

// coreClaims is the envelope of credgate.Claims — the proxy states nothing
// else: no subject, no machine; the session pass in the body is its own proof.
type coreClaims struct {
	Iss string `json:"iss"`
	Aud string `json:"aud"`
	Iat int64  `json:"iat"`
	Exp int64  `json:"exp"`
	JTI string `json:"jti"`
	Act string `json:"act"`
	BH  string `json:"bh"`
}

// Sign is the claims for one request: method, path and body bound (bh),
// living coreClaimsLife, a fresh nonce.
func (s *CoreSigner) Sign(method, path string, body []byte) (string, error) {
	if len(s.Key) != ed25519.PrivateKeySize || s.Caller == "" || s.Audience == "" {
		return "", errors.New("credproxy: the core signer needs its caller id, the core's id and a claims key")
	}
	now := time.Now
	if s.Now != nil {
		now = s.Now
	}
	var n [16]byte
	if _, err := rand.Read(n[:]); err != nil {
		return "", err
	}
	h := sha256.New()
	h.Write([]byte(method))
	h.Write([]byte{0})
	h.Write([]byte(path))
	h.Write([]byte{0})
	h.Write(body)
	t := now()
	c := coreClaims{Iss: s.Caller, Aud: s.Audience, Iat: t.Unix(), Exp: t.Add(coreClaimsLife).Unix(),
		JTI: hex.EncodeToString(n[:]), Act: CoreActProxy, BH: base64.RawURLEncoding.EncodeToString(h.Sum(nil))}
	b, err := json.Marshal(c)
	if err != nil {
		return "", err
	}
	msg := coreClaimsPrefix + base64.RawURLEncoding.EncodeToString(b)
	return msg + "." + base64.RawURLEncoding.EncodeToString(ed25519.Sign(s.Key, []byte(msg))), nil
}

// ParseCoreClaimsKey reads a claims key as `ccquota credgate keygen` writes
// it: the base64 32-byte seed (a 64-byte private key is taken too).
func ParseCoreClaimsKey(s string) (ed25519.PrivateKey, error) {
	b, err := base64.StdEncoding.DecodeString(s)
	if err != nil {
		return nil, errors.New("not base64")
	}
	switch len(b) {
	case ed25519.SeedSize:
		return ed25519.NewKeyFromSeed(b), nil
	case ed25519.PrivateKeySize:
		return ed25519.PrivateKey(b), nil
	}
	return nil, errors.New("not an Ed25519 seed (32 bytes) or private key (64 bytes)")
}

// authorize puts the proxy's credentials on one callback: the bearer always;
// with a core signer the signed claims over this very request.
func (h *HubResolver) authorize(req *http.Request, body []byte) error {
	req.Header.Set("Authorization", "Bearer "+h.Token)
	req.Header.Set("Content-Type", "application/json")
	if h.Signer == nil {
		return nil
	}
	tok, err := h.Signer.Sign(req.Method, req.URL.Path, body)
	if err != nil {
		return err
	}
	req.Header.Set(CoreClaimsHeader, tok)
	return nil
}
