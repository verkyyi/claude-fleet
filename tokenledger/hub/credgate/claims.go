package credgate

import (
	"bytes"
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"strings"
	"time"
)

// Claims is what a caller states about one request to the core
// (docs/dev/CRED-GATEWAY.md §3.1): who it is for, on which machine, at which
// trust, which policies and budgets bind it, and which task it is filed under.
//
// The JSON is the wire form step ③c signs (`fga1.<b64url(claims)>.<sig>`):
// the field names below are §3.1's, so a remote core reads exactly this
// struct. Embedded (③a, today) nothing is signed and nothing crosses a
// network — the hub fills a Claims in its own process and hands it to the
// core; the trust boundary is the process (§3.1 «内嵌接法»).
//
// Envelope fields (Iss, Aud, Iat, Exp, JTI, Act) are only meaningful once
// signed; embedded they are left empty and the core does not read them.
type Claims struct {
	// Envelope (③c): issuer = the caller's id, audience = this core
	// instance, issued / expires (≤ 120 s apart), a nonce the replay cache
	// keys on, and the action the claims were signed for.
	Iss string `json:"iss,omitempty"`
	Aud string `json:"aud,omitempty"`
	Iat int64  `json:"iat,omitempty"`
	Exp int64  `json:"exp,omitempty"`
	JTI string `json:"jti,omitempty"`
	Act string `json:"act,omitempty"`
	// BH binds the claims to one request (③c): the base64url sha256 of the
	// method, the path and the body (RequestHash). A claim lifted onto another
	// route or another body does not verify.
	BH string `json:"bh,omitempty"`

	// Sub is the subject the request is for: a person's principal id
	// ("gh:<id>"), a service ("svc:<name>"), the shared pool's sentinel.
	// Opaque to the core (§0 «主体»). The hub's p:<pid> prefix is the push's
	// key space (③c); embedded the bare principal id is used, as today.
	Sub string `json:"sub,omitempty"`
	// WorkerID is the session (<fleet uuid>/<fleet id>).
	WorkerID string `json:"worker_id,omitempty"`
	// WorkerKey is the session's readable key (fcs:<prefix> for a service's
	// standing pass); recorded on the pass row, never judged.
	WorkerKey string `json:"worker_key,omitempty"`
	// FleetID is the fleet the session runs in; recorded on the pass row.
	FleetID string `json:"fleet_id,omitempty"`

	// Machine / Endpoint / OSUser: where the request comes from. Machine is
	// the name the endpoint joined as; Endpoint its id; OSUser its login.
	Machine  string `json:"machine,omitempty"`
	Endpoint string `json:"endpoint,omitempty"`
	OSUser   string `json:"os_user,omitempty"`
	// Trust is "trusted" | "untrusted"; required "trusted" only for a lease
	// and a relay pass (§3.2).
	Trust string `json:"trust,omitempty"`
	// Separated: the login's newest heartbeat says its tokens are out of its
	// sessions' reach (credsep=separated) — required for a lease (§2.9). The
	// hub judges it (P1 ③b), as it judges Trust.
	Separated bool `json:"separated,omitempty"`
	// LeaseProviders narrows a lease to these providers (empty = every
	// provider, as before): a machine the operator put on the central route
	// (the hub's fleet.cred_route.<machine>) is leased only its person's
	// GitHub row. Set only then, so every other lease's claims are byte for
	// byte what they were — a core older than this field refuses claims that
	// carry it (unknown fields are malformed), so the hub sets the route only
	// when the core's /version names CapLeaseProviders (caps.go).
	LeaseProviders []string `json:"lease_providers,omitempty"`

	// Policies / Budgets are the keys of the pushed source policies and
	// budget rules that bind this request (§3.2, §4: "p:<pid>",
	// "m:<machine>", "org:<id>"). Embedded the core asks the host for the
	// policy instead (Hub.SourcePolicy) and the keys stay empty.
	Policies []string `json:"policies,omitempty"`
	Budgets  []string `json:"budgets,omitempty"`

	// Task / Repo / Issue: what the usage is filed under (§8 #7).
	Task  string `json:"task,omitempty"`
	Repo  string `json:"repo,omitempty"`
	Issue int    `json:"issue,omitempty"`

	// Trial: the subject is a trial identity (§3.2, replaces trialIdentity).
	Trial bool `json:"trial,omitempty"`

	// Svc / Tenant / Run: a service's pass — the service, the tenant its
	// usage is filed under and its run (claude-fleet#4006).
	Svc    string `json:"svc,omitempty"`
	Tenant string `json:"tenant,omitempty"`
	Run    string `json:"run,omitempty"`
}

// Actions a Claims may be signed for (③c; §3.1 "act").
const (
	ActMint   = "mint"
	ActRenew  = "renew"
	ActLease  = "lease"
	ActUsage  = "usage"
	ActRelay  = "relay"
	ActBind   = "bind"
	ActRevoke = "revoke"
	// ActProxy: one of the central proxy's four callbacks to a core (§5.4,
	// ⑤a; credproxy.CoreActProxy writes the same word).
	ActProxy = "proxy"
)

// Trust levels (§3.1 "trust").
const (
	Trusted   = "trusted"
	Untrusted = "untrusted"
)

// Signed claims (docs/dev/CRED-GATEWAY.md §3.1, P1 ③c): a remote core's caller
// signs every request's Claims with its Ed25519 key; the core verifies them
// with the public key on the caller's record.
//
//	fga1.<b64url(claims JSON)>.<b64url Ed25519 signature over "fga1." + claims>
//
// Embedded nothing here runs: the hub hands the Claims struct over in-process.

// ClaimsPrefix is the signed claims' version word.
const ClaimsPrefix = "fga1."

// ClaimsHeader carries the signed claims on a request to a remote core.
const ClaimsHeader = "X-Credgate-Claims"

const (
	// MaxClaimsTTL is the longest a signed claim may live (exp − iat).
	MaxClaimsTTL = 120 * time.Second
	// ClaimsSkew is the clock difference tolerated on iat and exp.
	ClaimsSkew = 30 * time.Second
	// maxClaimsLen bounds a claims token before anything is decoded.
	maxClaimsLen = 16 << 10
	// maxJTILen bounds the nonce kept in the replay cache.
	maxJTILen = 128
)

// ClaimsError is a claim that does not verify. Code is the reason a refusal
// carries (401 unauthenticated, code in the message); the text never quotes
// the claim.
type ClaimsError struct{ Code string }

func (e *ClaimsError) Error() string { return "claims refused: " + e.Code }

// Claim refusal codes.
const (
	ClaimsMissing   = "claims_missing"
	ClaimsMalformed = "claims_malformed"
	ClaimsSignature = "claims_signature"
	ClaimsExpired   = "claims_expired"
	ClaimsTooLong   = "claims_ttl"
	ClaimsAudience  = "claims_audience"
	ClaimsIssuer    = "claims_issuer"
	ClaimsAction    = "claims_action"
	ClaimsBody      = "claims_body"
	ClaimsReplay    = "claims_replay"
	ClaimsSubject   = "claims_subject"
)

func claimsErr(code string) error { return &ClaimsError{Code: code} }

// ClaimsCode is err's claim refusal code, "" when err is no ClaimsError.
func ClaimsCode(err error) string {
	var ce *ClaimsError
	if errors.As(err, &ce) {
		return ce.Code
	}
	return ""
}

var b64 = base64.RawURLEncoding

// RequestHash is the BH a request's claims carry: method, path and body.
func RequestHash(method, path string, body []byte) string {
	h := sha256.New()
	h.Write([]byte(method))
	h.Write([]byte{0})
	h.Write([]byte(path))
	h.Write([]byte{0})
	h.Write(body)
	return b64.EncodeToString(h.Sum(nil))
}

// SignClaims signs c with key.
func SignClaims(key ed25519.PrivateKey, c Claims) (string, error) {
	if len(key) != ed25519.PrivateKeySize {
		return "", errors.New("credgate: no claims signing key")
	}
	body, err := json.Marshal(c)
	if err != nil {
		return "", err
	}
	msg := ClaimsPrefix + b64.EncodeToString(body)
	return msg + "." + b64.EncodeToString(ed25519.Sign(key, []byte(msg))), nil
}

// PeekIssuer is a token's iss, read without verifying anything — only to find
// which caller's key verifies it. Never trust what it returns.
func PeekIssuer(tok string) (string, error) {
	c, _, _, err := splitClaims(tok)
	if err != nil {
		return "", err
	}
	return c.Iss, nil
}

func splitClaims(tok string) (Claims, string, []byte, error) {
	var c Claims
	if tok == "" {
		return c, "", nil, claimsErr(ClaimsMissing)
	}
	if len(tok) > maxClaimsLen || !strings.HasPrefix(tok, ClaimsPrefix) {
		return c, "", nil, claimsErr(ClaimsMalformed)
	}
	i := strings.LastIndexByte(tok, '.')
	if i <= len(ClaimsPrefix) {
		return c, "", nil, claimsErr(ClaimsMalformed)
	}
	msg, sigPart := tok[:i], tok[i+1:]
	body, err := b64.DecodeString(msg[len(ClaimsPrefix):])
	if err != nil {
		return c, "", nil, claimsErr(ClaimsMalformed)
	}
	sig, err := b64.DecodeString(sigPart)
	if err != nil || len(sig) != ed25519.SignatureSize {
		return c, "", nil, claimsErr(ClaimsMalformed)
	}
	dec := json.NewDecoder(bytes.NewReader(body))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&c); err != nil {
		return c, "", nil, claimsErr(ClaimsMalformed)
	}
	return c, msg, sig, nil
}

// ClaimsCheck is what one request's claims must say.
type ClaimsCheck struct {
	// Pub is the caller's public key; Iss its id.
	Pub ed25519.PublicKey
	Iss string
	// Aud is this core instance's id; Act the route's action; BH the
	// request's hash (RequestHash).
	Aud, Act, BH string
	Now          time.Time
}

// VerifyClaims verifies tok against want (§3.1 steps 1–3, 5 and the request
// binding): signature, issuer, audience, the time window and its length, the
// action and the request hash. The replay check (step 4) is the caller's —
// Replay.Spend — once everything else holds; the subjects (step 6) are judged
// against the caller's record (Caller.MaySign).
func VerifyClaims(tok string, want ClaimsCheck) (Claims, error) {
	c, msg, sig, err := splitClaims(tok)
	if err != nil {
		return Claims{}, err
	}
	if len(want.Pub) != ed25519.PublicKeySize || !ed25519.Verify(want.Pub, []byte(msg), sig) {
		return Claims{}, claimsErr(ClaimsSignature)
	}
	switch {
	case want.Iss == "" || c.Iss != want.Iss:
		return Claims{}, claimsErr(ClaimsIssuer)
	case want.Aud == "" || c.Aud != want.Aud:
		return Claims{}, claimsErr(ClaimsAudience)
	case c.Iat == 0 || c.Exp == 0 || c.Exp < c.Iat || time.Duration(c.Exp-c.Iat)*time.Second > MaxClaimsTTL:
		return Claims{}, claimsErr(ClaimsTooLong)
	}
	now := want.Now.Unix()
	skew := int64(ClaimsSkew / time.Second)
	if now+skew < c.Iat || now-skew > c.Exp {
		return Claims{}, claimsErr(ClaimsExpired)
	}
	switch {
	case want.Act == "" || c.Act != want.Act:
		return Claims{}, claimsErr(ClaimsAction)
	case want.BH == "" || c.BH != want.BH:
		return Claims{}, claimsErr(ClaimsBody)
	case c.JTI == "" || len(c.JTI) > maxJTILen:
		return Claims{}, claimsErr(ClaimsMalformed)
	}
	return c, nil
}

// ReplayUntil is how long a spent claim's nonce is kept (§3.1 step 4): until
// the claim could no longer verify (exp + skew), and at least twice the
// longest TTL. The cache itself is the core's own table (credgate_seen,
// CRED-GATEWAY.md §7 ⑤b): one jti per issuer, across a restart and every
// replica on the same database, each caller bounded on its own.
func ReplayUntil(c Claims, now time.Time) time.Time {
	until := time.Unix(c.Exp, 0).Add(ClaimsSkew)
	if min := now.Add(2 * MaxClaimsTTL); until.Before(min) {
		until = min
	}
	return until
}
