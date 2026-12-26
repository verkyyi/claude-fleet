// Package credvault is the hub's credential vault (claude-fleet#1415).
//
// Every person's long-lived Claude / Codex credentials — the refresh tokens —
// live in the hub's database, sealed with a key that is NOT in the database
// (a separate k8s Secret). The hub alone refreshes them, one writer per
// account, and hands a node only the short-lived half: an access token and its
// expiry. Why the hub and not each machine: a refresh token rotates on use, so
// two machines refreshing the same account log each other out — and a machine
// that holds one is a machine whose theft is a long-lived compromise.
//
// What a node can do with the short-lived half was measured before any of
// this was written (issue #1415, first comment): a running Claude Code session
// re-reads a credentials FILE (not the env var) on its next request, and a
// running Codex re-reads auth.json on its first 401 — neither needs a refresh
// token to pick up a replacement.
package credvault

import (
	"context"
	"crypto/aes"
	"crypto/cipher"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"strings"
	"sync"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate/corestore"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/codex"
)

// Providers.
const (
	Claude = "claude"
	Codex  = "codex"
	GitHub = "github"
	// DeepSeek is an API key for DeepSeek's Anthropic-compatible API (task
	// J7BN, P0): stored like a setup token — the key IS the lease, never
	// refreshed — and handed only to the cluster credential proxy, never to a
	// node machine.
	DeepSeek = "deepseek"
)

// ValidProvider reports whether p is a provider the vault knows.
func ValidProvider(p string) bool { return p == Claude || p == Codex || p == GitHub || p == DeepSeek }

// Secret is the long-lived half, as the operator stores it. Which fields
// matter depends on the provider:
//
//	claude: refresh_token (+ scopes, subscription_type, carried to the node)
//	        — OR setup_token + expires_at (claude-fleet#1463): the long-lived
//	        OAuth token `claude setup-token` mints (~1 year, no refresh token).
//	        It cannot be refreshed and does not rotate, so the hub hands it
//	        down as is and several machines may hold one without logging
//	        each other out. The expiry is the operator's to state; the hub
//	        reminds them 30 days before it (findings) and refuses to lease
//	        one that has passed. A row stored with none keeps saying so —
//	        the hub cannot ask a token when it ends — and is leased all the
//	        same (a machine's lease states SetupTokenLife from the lease:
//	        credgate's LeaseForMachine); «connect by token» records one
//	        itself (ConnectedSetupToken).
//	codex:  refresh_token, account_id (+ id_token, kept current by refreshes)
//	github: token, user — phase one hands the person's existing token down as
//	        is (it has no refresh); R1 replaces it with a short-lived one.
//	deepseek: api_key only (task J7BN) — handed down as is, no expiry, no
//	        refresh; the cluster proxy puts it in front of DeepSeek's
//	        Anthropic-compatible API.
//
// account_uuid (optional, any provider) is the usage account the credential
// belongs to, as the importing login knows it (oauthAccount.accountUuid): a
// setup token cannot say whose it is (claude-fleet#2127). Not a secret — it
// rides in the sealed half only so a refresh carries it along unchanged.
type Secret struct {
	BrowserImportFingerprint string     `json:"browser_import_fingerprint,omitempty"`
	RefreshToken             string     `json:"refresh_token,omitempty"`
	SetupToken               string     `json:"setup_token,omitempty"`
	ExpiresAt                *time.Time `json:"expires_at,omitempty"`
	IDToken                  string     `json:"id_token,omitempty"`
	AccountID                string     `json:"account_id,omitempty"`
	Scopes                   []string   `json:"scopes,omitempty"`
	SubscriptionType         string     `json:"subscription_type,omitempty"`
	RateLimitTier            string     `json:"rate_limit_tier,omitempty"` // admin-supplied with SubscriptionType (claude-fleet EEJD)
	Token                    string     `json:"token,omitempty"`
	User                     string     `json:"user,omitempty"`
	AccountUUID              string     `json:"account_uuid,omitempty"`
	MeterID                  string     `json:"meter_id,omitempty"` // internal; Put overwrites caller input, refresh preserves it
	// An Amazon Bedrock key pair (task PNWW): a pool claude row of kind
	// bedrock, never leased to a machine or bound to a session — only the
	// cluster proxy's Bedrock fallback is handed it, one request at a time.
	AWSAccessKeyID     string `json:"aws_access_key_id,omitempty"`
	AWSSecretAccessKey string `json:"aws_secret_access_key,omitempty"`
	AWSRegion          string `json:"aws_region,omitempty"`
	// APIKey is a DeepSeek API key (task J7BN): provider deepseek only.
	APIKey string `json:"api_key,omitempty"`
	// Upstream names the upstream hub's Codex pool account this row borrows
	// (claude-fleet#5846): the row holds no refresh token, its "refresh"
	// leases the access from the upstream (Vault.Upstream), and the upstream
	// stays the only hub that refreshes the account.
	Upstream string `json:"upstream,omitempty"`
	// Remote is a source another credential gateway core lends this one
	// (docs/dev/CRED-GATEWAY.md §6.1, P1 ③c): the row holds no token of its
	// own, its "refresh" leases the access from that core (Vault.Remotes).
	Remote *RemoteSource `json:"remote,omitempty"`
}

// RemoteSource is where a remote source is leased from: the lending core,
// the caller key and claims key it gave this one, and its own name of the
// account. Sealed with the row like every secret.
type RemoteSource struct {
	URL      string `json:"url"`
	Key      string `json:"key"`
	SignKey  string `json:"sign_key"` // base64 Ed25519 seed
	CallerID string `json:"caller_id"`
	Audience string `json:"audience,omitempty"`
	Owner    string `json:"owner"`
	Account  string `json:"account"`
}

// RemoteLeaser leases a remote source's access from its lending core. A
// lender that no longer lends the account answers ErrUpstreamWithdrawn.
type RemoteLeaser interface {
	LeaseRemote(ctx context.Context, provider string, r RemoteSource) (Access, error)
}

// Kinds — what the long-lived half IS, kept beside the row as metadata (the
// sealed blob cannot be asked). "" on a row predating the column means
// refresh_token for claude/codex and token for github.
const (
	KindRefreshToken = "refresh_token" // refreshed by the hub, rotates on use
	KindSetupToken   = "setup_token"   // claude setup-token: issued as is, never refreshed
	KindToken        = "token"         // github phase one: issued as is
	KindAPIKey       = "api_key"       // deepseek (task J7BN): issued as is, never refreshed
	// KindBedrock is an AWS key pair for the Bedrock fallback (task PNWW):
	// corestore.KindBedrock, kept out of every subscription list.
	KindBedrock = corestore.KindBedrock
)

// DefaultBedrockRegion is a Bedrock key's region when none is given.
const DefaultBedrockRegion = "us-west-2"

// Kind reports s's kind for provider (after Validate).
func (s Secret) Kind(provider string) string {
	switch {
	case provider == GitHub:
		return KindToken
	case provider == DeepSeek:
		return KindAPIKey
	case provider == Claude && s.SetupToken != "":
		return KindSetupToken
	case provider == Claude && s.AWSAccessKeyID != "":
		return KindBedrock
	}
	return KindRefreshToken
}

// SetupTokenLife is how long a `claude setup-token` token lives, counted from
// the day it is minted: one year. The hub never sees the mint — a token is
// minted before it is stored, and before every lease of it — so a year from
// any moment the hub holds the token is on or after its real end, never
// before it.
const SetupTokenLife = 365 * 24 * time.Hour

// ConnectedSetupToken is the secret a pasted `claude setup-token` token is
// kept as when the paste states no end (the pool page's «connect by token»):
// expires_at is one SetupTokenLife after now, the latest the token can end.
// The row then has what every reader of a setup token expects — the lease,
// the pool manifest, the 30-day reminder — and a token minted some time
// before the paste ends sooner, at the provider's refusal (RejectUpstream,
// the quota reader: reauth_required), as any setup token may.
func ConnectedSetupToken(token string, now time.Time) Secret {
	end := now.Add(SetupTokenLife).UTC().Truncate(time.Second)
	return Secret{SetupToken: token, ExpiresAt: &end}
}

// SecretExpiry is when the long-lived half itself runs out, when it has a
// known end: a setup token's expires_at (nil for one stored with none). Nil
// for a refresh token (it rotates) and for github phase one.
func (s Secret) SecretExpiry(provider string) *time.Time {
	if s.Kind(provider) == KindSetupToken {
		return s.ExpiresAt
	}
	return nil
}

// Validate checks that s carries what provider needs.
func (s Secret) Validate(provider string) error {
	if s.AccountUUID != "" && !validAccountUUID(s.AccountUUID) {
		return errors.New("account_uuid must be 1-128 of [A-Za-z0-9:._-]")
	}
	if provider != DeepSeek && s.APIKey != "" {
		return errors.New("api_key is for provider deepseek only")
	}
	if provider != Codex && s.Upstream != "" {
		return errors.New("upstream is for provider codex only")
	}
	if s.Remote != nil {
		return s.validateRemote(provider)
	}
	switch provider {
	case Claude:
		bedrock := s.AWSAccessKeyID != "" || s.AWSSecretAccessKey != "" || s.AWSRegion != ""
		switch {
		case bedrock && (s.RefreshToken != "" || s.SetupToken != ""):
			return errors.New("a Bedrock key (aws_access_key_id) takes no refresh_token or setup_token")
		case bedrock && (s.AWSAccessKeyID == "" || s.AWSSecretAccessKey == ""):
			return errors.New("a Bedrock key needs aws_access_key_id and aws_secret_access_key (aws_region optional, default " + DefaultBedrockRegion + ")")
		case bedrock && s.AWSRegion != "" && !validAWSRegion(s.AWSRegion):
			return errors.New("aws_region must look like us-west-2")
		case bedrock:
			return nil
		case s.RefreshToken != "" && s.SetupToken != "":
			return errors.New("claude takes refresh_token or setup_token, not both")
		case s.SetupToken != "" && !strings.HasPrefix(s.SetupToken, "sk-ant-oat01-"):
			return errors.New("claude setup_token must be the sk-ant-oat01-… token `claude setup-token` prints")
		case s.RefreshToken == "" && s.SetupToken == "":
			return errors.New("claude needs refresh_token or setup_token")
		}
	case Codex:
		if s.Upstream != "" {
			switch {
			case s.RefreshToken != "" || s.SetupToken != "" || s.APIKey != "" || s.Token != "":
				return errors.New("an upstream account (upstream) holds no token of its own: the upstream hub refreshes it")
			case !validUpstreamAccount(s.Upstream):
				return errors.New("upstream must be the upstream hub's account name: 1-64 of [A-Za-z0-9._-], not starting with '.'")
			}
			return nil
		}
		if s.RefreshToken == "" || s.AccountID == "" {
			return errors.New("codex needs refresh_token and account_id")
		}
	case GitHub:
		if s.Token == "" {
			return errors.New("github needs token")
		}
	case DeepSeek:
		switch {
		case s.RefreshToken != "" || s.SetupToken != "" || s.ExpiresAt != nil || s.IDToken != "" ||
			s.AccountID != "" || len(s.Scopes) != 0 || s.Token != "" || s.User != "" ||
			s.AWSAccessKeyID != "" || s.AWSSecretAccessKey != "" || s.AWSRegion != "":
			return errors.New("deepseek takes api_key only")
		case !validAPIKey(s.APIKey):
			return errors.New("deepseek needs api_key: 1-512 printable characters, no whitespace")
		}
	default:
		return fmt.Errorf("unknown provider %q", provider)
	}
	return nil
}

// validAPIKey: 1-512 printable ASCII, no whitespace.
func validAPIKey(k string) bool {
	if k == "" || len(k) > 512 {
		return false
	}
	for i := 0; i < len(k); i++ {
		if k[i] <= ' ' || k[i] > '~' {
			return false
		}
	}
	return true
}

func validAWSRegion(r string) bool {
	if len(r) < 9 || len(r) > 32 {
		return false
	}
	for _, c := range r {
		if !(c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || c == '-') {
			return false
		}
	}
	return strings.Count(r, "-") >= 2
}

// BedrockKey is a Bedrock row's key, for the cluster proxy's fallback only.
type BedrockKey struct {
	AccessKeyID, SecretAccessKey, Region string
}

// ErrNotBedrock refuses to read a Bedrock key off any other row, and to
// lease a Bedrock row as a subscription.
var ErrNotBedrock = errors.New("not a Bedrock key")

// BedrockKey opens a Bedrock row's key pair (task PNWW).
func (v *Vault) BedrockKey(c corestore.Credential) (BedrockKey, error) {
	if c.Kind != KindBedrock || c.Provider != Claude {
		return BedrockKey{}, ErrNotBedrock
	}
	sl, err := v.sealer()
	if err != nil {
		return BedrockKey{}, err
	}
	var s Secret
	if err := sl.Open(c.SecretSealed, &s, c.PrincipalID, c.Provider, c.Account, "secret"); err != nil {
		return BedrockKey{}, err
	}
	if s.AWSAccessKeyID == "" || s.AWSSecretAccessKey == "" {
		return BedrockKey{}, ErrNotBedrock
	}
	region := s.AWSRegion
	if region == "" {
		region = DefaultBedrockRegion
	}
	return BedrockKey{AccessKeyID: s.AWSAccessKeyID, SecretAccessKey: s.AWSSecretAccessKey, Region: region}, nil
}

func validAccountUUID(u string) bool {
	if len(u) > 128 {
		return false
	}
	for _, r := range u {
		if !(r >= 'a' && r <= 'z' || r >= 'A' && r <= 'Z' || r >= '0' && r <= '9' || strings.ContainsRune(":._-", r)) {
			return false
		}
	}
	return true
}

// Access is the short-lived half: everything a node writes to disk, and
// nothing it could use to mint more. ExpiresAt nil means the credential has
// no expiry of its own (GitHub phase one).
type Access struct {
	AccessToken      string     `json:"access_token,omitempty"`
	IDToken          string     `json:"id_token,omitempty"`
	AccountID        string     `json:"account_id,omitempty"`
	Scopes           []string   `json:"scopes,omitempty"`
	SubscriptionType string     `json:"subscription_type,omitempty"`
	Token            string     `json:"token,omitempty"`
	User             string     `json:"user,omitempty"`
	ExpiresAt        *time.Time `json:"expires_at,omitempty"`
}

// --- sealing -----------------------------------------------------------------

// sealVersion is the first byte of every sealed blob, so a future key or
// cipher change can tell old blobs from new ones.
const sealVersion = 1

// Sealer encrypts the vault's blobs with AES-256-GCM. The additional data
// binds a blob to its row and half, so a blob copied onto another person's
// row — or the access half pasted over the secret half — fails to open.
type Sealer struct {
	aead cipher.AEAD
	key  []byte
}

// NewSealer builds a Sealer from a 32-byte key.
func NewSealer(key []byte) (*Sealer, error) {
	if len(key) != 32 {
		return nil, fmt.Errorf("credential key must be 32 bytes, got %d", len(key))
	}
	block, err := aes.NewCipher(key)
	if err != nil {
		return nil, err
	}
	aead, err := cipher.NewGCM(block)
	if err != nil {
		return nil, err
	}
	return &Sealer{aead: aead, key: append([]byte(nil), key...)}, nil
}

// Fingerprint names the key without giving it away: the first 8 bytes of
// HMAC-SHA256(key, "fleet-key-fingerprint"), hex — two places holding the
// same key print the same 16 characters, and nothing of the key follows.
func (s *Sealer) Fingerprint() string {
	if s == nil {
		return ""
	}
	m := hmac.New(sha256.New, s.key)
	m.Write([]byte("fleet-key-fingerprint"))
	return fmt.Sprintf("%x", m.Sum(nil)[:8])
}

// Fingerprint is the vault key's (Sealer.Fingerprint); "" without one.
func (v *Vault) Fingerprint() string {
	if v == nil {
		return ""
	}
	return v.Sealer.Fingerprint()
}

// forPerson is a Sealer under a key of principal's own, derived from this one
// (HMAC-SHA256 over the purpose and the principal): what it seals opens only
// under the same principal and purpose, whatever additional data says.
func (s *Sealer) forPerson(principal, purpose string) (*Sealer, error) {
	m := hmac.New(sha256.New, s.key)
	m.Write([]byte("fleet-person-seal\x00" + purpose + "\x00" + principal))
	return NewSealer(m.Sum(nil))
}

// LoadKey reads the vault key: CCQUOTA_FLEET_CRED_KEY_FILE (a path — the k8s
// Secret mount) wins over CCQUOTA_FLEET_CRED_KEY (the value). Either holds 32
// bytes, base64 encoded. ok is false when neither is set: the vault is off,
// and the rest of the fleet module runs without it.
func LoadKey(getenv func(string) string) (key []byte, ok bool, err error) {
	raw := strings.TrimSpace(getenv("CCQUOTA_FLEET_CRED_KEY"))
	if path := getenv("CCQUOTA_FLEET_CRED_KEY_FILE"); path != "" {
		b, err := os.ReadFile(path)
		if err != nil {
			return nil, true, fmt.Errorf("read credential key: %w", err)
		}
		raw = strings.TrimSpace(string(b))
	}
	if raw == "" {
		return nil, false, nil
	}
	for _, enc := range []*base64.Encoding{base64.StdEncoding, base64.RawStdEncoding, base64.URLEncoding, base64.RawURLEncoding} {
		if k, err := enc.DecodeString(raw); err == nil && len(k) == 32 {
			return k, true, nil
		}
	}
	return nil, true, errors.New("credential key must be 32 bytes, base64 encoded (openssl rand -base64 32)")
}

func aad(principal, provider, account, half string) []byte {
	return []byte(principal + "\x00" + provider + "\x00" + account + "\x00" + half)
}

// Seal encrypts v (JSON) for one row's half.
func (s *Sealer) Seal(v any, principal, provider, account, half string) ([]byte, error) {
	plain, err := json.Marshal(v)
	if err != nil {
		return nil, err
	}
	nonce := make([]byte, s.aead.NonceSize())
	if _, err := rand.Read(nonce); err != nil {
		return nil, err
	}
	out := append([]byte{sealVersion}, nonce...)
	return s.aead.Seal(out, nonce, plain, aad(principal, provider, account, half)), nil
}

// Open decrypts a blob sealed for one row's half into v.
func (s *Sealer) Open(blob []byte, v any, principal, provider, account, half string) error {
	ns := s.aead.NonceSize()
	if len(blob) < 1+ns || blob[0] != sealVersion {
		return errors.New("sealed blob is malformed or from an unknown version")
	}
	plain, err := s.aead.Open(nil, blob[1:1+ns], blob[1+ns:], aad(principal, provider, account, half))
	if err != nil {
		return errors.New("sealed blob does not open with this key")
	}
	return json.Unmarshal(plain, v)
}

// --- the vault -----------------------------------------------------------------

// Refresher turns a long-lived secret into a fresh short-lived Access — and,
// since refresh tokens rotate, the secret to keep from now on.
type Refresher interface {
	Refresh(ctx context.Context, provider string, s Secret) (Access, Secret, error)
}

// Vault is the hub's credential store.
type Vault struct {
	Store     corestore.Store
	Sealer    *Sealer
	Refresher Refresher
	// MinTTL is how long an issued access token must still have to run: a
	// cached one with less is refreshed first. Nodes renew well before
	// expiry, so with an 8h Claude token each account refreshes about every
	// (8h - MinTTL), however many machines lease it.
	MinTTL time.Duration
	Now    func() time.Time

	// CrossLock, when set, holds an account's refresh across hub replicas
	// (claude-fleet#2123): two hubs on one Postgres each have their own row
	// mutex, and an account refreshed by both at once gets its whole grant
	// revoked upstream. nil — a single hub — is the row mutex alone.
	CrossLock func(ctx context.Context, name string) (unlock func(), err error)
	// Replica names this hub in the refresh audit when set (claude-fleet#2123).
	Replica string
	// Upstream is the hub this one borrows Codex pool accounts from
	// (claude-fleet#5846); nil — no row may name an upstream account.
	Upstream *Upstream
	// Remotes leases remote sources (§6.1); nil — no row may be one (every
	// embedded hub: the kind is a remote core's until P2).
	Remotes RemoteLeaser
	// Exchange and ProbeSetup are a remote core's half of the browser sign-in
	// and the setup-token import (docs/dev/CRED-GATEWAY.md §2.16, P2b): the
	// authorization_code exchange posted from the core's own network, and the
	// probe that tells a good Claude setup-token from a bad one. nil — the
	// hub does both itself (every embedded hub): the core's LoginFinish /
	// ImportToken / PutChecked answer «not configured».
	Exchange   Exchanger
	ProbeSetup SetupProbe

	mu    sync.Mutex
	locks map[string]*sync.Mutex

	// keyMu guards Sealer and locked once the hub unlocks the vault at run
	// time, from KMS (claude-fleet#1417). Under KMS the vault starts LOCKED
	// and stays locked until a Decrypt succeeds — there is no other key to
	// fall back to, by design.
	keyMu  sync.RWMutex
	locked *LockState
}

// LockState says why the vault holds no key, and since when.
type LockState struct {
	Reason string
	Since  time.Time
}

// ErrLocked is returned by every vault operation while the vault has no key.
var ErrLocked = errors.New("credential vault is locked: its key could not be unwrapped from KMS")

// SetLocked marks the vault keyless; reason is what the last unlock attempt
// hit. A vault already locked keeps its Since.
func (v *Vault) SetLocked(reason string, at time.Time) {
	v.keyMu.Lock()
	defer v.keyMu.Unlock()
	v.Sealer = nil
	if v.locked != nil {
		v.locked.Reason = reason
		return
	}
	v.locked = &LockState{Reason: reason, Since: at}
}

// Unlock hands the vault its key.
func (v *Vault) Unlock(s *Sealer) {
	v.keyMu.Lock()
	defer v.keyMu.Unlock()
	v.Sealer, v.locked = s, nil
}

// Locked reports the lock, or nil when the vault can seal and open.
func (v *Vault) Locked() *LockState {
	v.keyMu.RLock()
	defer v.keyMu.RUnlock()
	if v.locked == nil && v.Sealer != nil {
		return nil
	}
	if v.locked == nil {
		return &LockState{Reason: "no key"}
	}
	l := *v.locked
	return &l
}

func (v *Vault) sealer() (*Sealer, error) {
	v.keyMu.RLock()
	defer v.keyMu.RUnlock()
	if v.Sealer == nil {
		return nil, ErrLocked
	}
	return v.Sealer, nil
}

// crossLockWait bounds the wait for another replica's refresh of the same
// account: one refresh round-trip, with room.
const crossLockWait = 45 * time.Second

// DefaultMinTTL is Vault.MinTTL when unset.
const DefaultMinTTL = 3 * time.Hour

func (v *Vault) now() time.Time {
	if v.Now != nil {
		return v.Now()
	}
	return time.Now()
}

func (v *Vault) minTTL() time.Duration {
	if v.MinTTL > 0 {
		return v.MinTTL
	}
	return DefaultMinTTL
}

// lock returns the one mutex for a row. On a single hub (SQLite, Recreate) an
// in-process lock IS the single writer; with replicas CrossLock is taken under
// it. The version check in SaveRefresh is the belt to its braces.
func (v *Vault) lock(principal, provider, account string) *sync.Mutex {
	v.mu.Lock()
	defer v.mu.Unlock()
	if v.locks == nil {
		v.locks = map[string]*sync.Mutex{}
	}
	k := principal + "\x00" + provider + "\x00" + account
	m := v.locks[k]
	if m == nil {
		m = &sync.Mutex{}
		v.locks[k] = m
	}
	return m
}

// ErrSetupTokenExpired is returned for a setup token past its stated expiry:
// nothing can be issued from it, the operator must mint a new one.
var ErrSetupTokenExpired = errors.New("setup token has expired; run `claude setup-token` and import it again")

// Put seals and stores a credential's long-lived half. A setup token already
// past its expires_at is refused: storing it could only ever issue a dead
// token.
func (v *Vault) Put(principal, provider, account string, s Secret) error {
	if s.Remote != nil && v.Remotes == nil {
		// embedded the remote kind does not exist (§6.1: a remote core's):
		// the field is ignored, as the unknown field it was before ③c
		s.Remote = nil
	}
	if err := s.Validate(provider); err != nil {
		return err
	}
	if exp := s.SecretExpiry(provider); exp != nil && !exp.After(v.now()) {
		return fmt.Errorf("%w (expires_at %s)", ErrSetupTokenExpired, exp.UTC().Format(time.RFC3339))
	}
	sl, err := v.sealer()
	if err != nil {
		return err
	}
	l := v.lock(principal, provider, account)
	l.Lock()
	defer l.Unlock()
	return v.putLocked(sl, principal, provider, account, s)
}

// putLocked is Put's store, under the row's lock (Put, PutRefreshed).
func (v *Vault) putLocked(sl *Sealer, principal, provider, account string, s Secret) error {
	return v.putLockedAs(sl, principal, provider, account, s, "")
}

// putLockedAs is putLocked; a non-empty lineage is the identity the row
// keeps — PutRefreshed's, whose rotated token began from the pasted one, as
// a lease's refresh keeps its row's (never a caller's own MeterID).
func (v *Vault) putLockedAs(sl *Sealer, principal, provider, account string, s Secret, lineage string) error {
	s.MeterID = credentialID(principal, provider, s)
	if lineage != "" {
		s.MeterID = lineage
	}
	// Re-importing the currently rotated refresh token keeps its original
	// identity, even under another label. A different token never inherits it.
	if lineage == "" && s.SetupToken == "" && s.RefreshToken != "" {
		rows, err := v.Store.Credentials(principal)
		if err != nil {
			return err
		}
		for _, c := range rows {
			if c.Provider != provider {
				continue
			}
			var old Secret
			if err := sl.Open(c.SecretSealed, &old, principal, provider, c.Account, "secret"); err != nil {
				return err
			}
			if old.RefreshToken == s.RefreshToken && old.MeterID != "" {
				s.MeterID = old.MeterID
				break
			}
		}
	}
	blob, err := sl.Seal(s, principal, provider, account, "secret")
	if err != nil {
		return err
	}
	return v.Store.PutCredential(principal, provider, account, blob, s.Kind(provider), s.SecretExpiry(provider), v.now())
}

// AccountUUID is the usage account a stored credential belongs to, as the
// usage side names it — a Codex credential's codex:account:<…> from its
// account_id and id_token, else the account_uuid recorded at import (a Claude
// setup token's) — or "" when it cannot say (GitHub, a locked vault, an
// older import). Nothing secret leaves here.
func (v *Vault) AccountUUID(c corestore.Credential) string {
	if c.Provider == GitHub || len(c.SecretSealed) == 0 {
		return ""
	}
	sl, err := v.sealer()
	if err != nil {
		return ""
	}
	var s Secret
	if sl.Open(c.SecretSealed, &s, c.PrincipalID, c.Provider, c.Account, "secret") != nil {
		return ""
	}
	if c.Provider == Codex && s.IDToken != "" {
		if u := codex.AccountUUIDFromIDToken(s.IDToken, s.AccountID); u != "" {
			return u
		}
	}
	return s.AccountUUID
}

// BindAccountUUID records which usage account an EXISTING credential belongs
// to (claude-fleet#2169): a Claude setup token imported before account_uuid
// was recorded cannot say, and the hub's own quota reading files it under
// this. The sealed secret is opened, the field set, and sealed back at the
// same version — the token itself is untouched and never leaves here.
func (v *Vault) BindAccountUUID(principal, provider, account, uuid string) error {
	if provider == GitHub {
		return errors.New("a GitHub credential has no usage account")
	}
	return v.editSecret(principal, provider, account, func(s *Secret) { s.AccountUUID = uuid })
}

// SetPlan records what subscription an EXISTING credential is on, as an admin
// says (claude-fleet EEJD): a Claude setup token carries no plan and cannot be
// asked for one, so the pool page would otherwise show it as unknown and its
// price could not be read. PlanMetadata reports it as "admin"; a plan the
// provider itself reports (a Codex id_token) still wins. "" clears it.
func (v *Vault) SetPlan(principal, provider, account, plan, tier string) error {
	if provider == GitHub {
		return errors.New("a GitHub credential has no subscription plan")
	}
	return v.editSecret(principal, provider, account, func(s *Secret) { s.SubscriptionType, s.RateLimitTier = plan, tier })
}

// editSecret opens a credential's sealed secret, lets edit change its
// non-secret fields, and seals it back at the same version — the token itself
// is untouched and never leaves here.
func (v *Vault) editSecret(principal, provider, account string, edit func(*Secret)) error {
	sl, err := v.sealer()
	if err != nil {
		return err
	}
	l := v.lock(principal, provider, account)
	l.Lock()
	defer l.Unlock()
	c, err := v.Store.Credential(principal, provider, account)
	if err != nil {
		return err
	}
	var s Secret
	if err := sl.Open(c.SecretSealed, &s, principal, provider, account, "secret"); err != nil {
		return err
	}
	edit(&s)
	blob, err := sl.Seal(s, principal, provider, account, "secret")
	if err != nil {
		return err
	}
	return v.Store.RewriteSecret(principal, provider, account, c.Version, blob, v.now())
}

// ErrRefreshFailed wraps a refresh that failed with no usable token left.
var ErrRefreshFailed = errors.New("credential refresh failed")

// Lease returns a short-lived Access for one credential with at least MinTTL
// left, refreshing first if the cached one has less. Concurrent leases of one
// account wait on its lock, so the account is refreshed ONCE and the waiters
// get the result; the refresh is saved before anyone receives it.
func (v *Vault) Lease(ctx context.Context, principal, provider, account string) (Access, error) {
	return v.lease(ctx, principal, provider, account, false)
}

// QuotaReauthPrefix starts the refresh_error of a reauth_required mark the
// hub's quota reader set (claude-fleet FKS6): the upstream kept refusing the
// credential's reads, not its refresh token.
const QuotaReauthPrefix = "quota reads refused: "

// LeaseProbe is Lease for the hub's own quota reader (claude-fleet FKS6): a
// setup token, or a credential its quota reads marked reauth_required, is
// still leased so the next read can prove it works again. A refresh token the
// provider itself refused stays refused.
func (v *Vault) LeaseProbe(ctx context.Context, principal, provider, account string) (Access, error) {
	return v.lease(ctx, principal, provider, account, true)
}

// probeThrough: a probe may lease past c's reauth mark.
func probeThrough(c *corestore.Credential) bool {
	return c.Kind == KindSetupToken || c.Kind == KindAPIKey || strings.HasPrefix(c.RefreshError, QuotaReauthPrefix)
}

func (v *Vault) lease(ctx context.Context, principal, provider, account string, probe bool) (Access, error) {
	sl, err := v.sealer()
	if err != nil {
		return Access{}, err
	}
	c, err := v.Store.Credential(principal, provider, account)
	if err != nil {
		return Access{}, err
	}
	if c.Kind == KindBedrock {
		return Access{}, fmt.Errorf("%w: a Bedrock key is never leased", ErrNotBedrock)
	}
	if c.ReauthRequired && provider != GitHub && (c.Kind == KindSetupToken || provider == DeepSeek) && !probe {
		return Access{}, reauthErr(c)
	}
	if provider == GitHub || provider == DeepSeek || c.Kind == KindSetupToken {
		// No refresh: the stored token IS the lease. Nothing is written, so
		// no row lock — any number of machines read the same token.
		var s Secret
		if err := sl.Open(c.SecretSealed, &s, principal, provider, account, "secret"); err != nil {
			return Access{}, err
		}
		if provider == GitHub {
			return Access{Token: s.Token, User: s.User}, nil
		}
		if provider == DeepSeek {
			if s.APIKey == "" {
				return Access{}, errors.New("deepseek credential carries no api_key")
			}
			return Access{AccessToken: s.APIKey, SubscriptionType: s.SubscriptionType}, nil
		}
		if s.ExpiresAt != nil && !s.ExpiresAt.After(v.now()) {
			at := ""
			if s.ExpiresAt != nil {
				at = " at " + s.ExpiresAt.UTC().Format(time.RFC3339)
			}
			return Access{}, fmt.Errorf("%w%s", ErrSetupTokenExpired, at)
		}
		scopes := s.Scopes
		if len(scopes) == 0 {
			scopes = []string{"user:inference"}
		}
		return Access{AccessToken: s.SetupToken, Scopes: scopes, SubscriptionType: s.SubscriptionType, ExpiresAt: s.ExpiresAt}, nil
	}

	identity := v.CredentialID(*c)
	l := v.lock(principal, provider, "\x00identity:"+identity)
	l.Lock()
	defer l.Unlock()
	// Keep Put/Bind/Reject on this label serialized with its refresh too.
	rowLock := v.lock(principal, provider, account)
	rowLock.Lock()
	defer rowLock.Unlock()

	if v.CrossLock != nil {
		// Serialize token aliases across replicas. Keep the old label lock too
		// so a previous-version hub still serializes the same stored row.
		ictx, icancel := context.WithTimeout(ctx, crossLockWait)
		iunlock, ierr := v.CrossLock(ictx, "credential-identity/"+principal+"/"+provider+"/"+identity)
		icancel()
		if ierr != nil {
			return Access{}, ierr
		}
		defer iunlock()
		// The other replica may be refreshing this account right now: wait
		// for it, then read the row it saved like any other waiter.
		lctx, cancel := context.WithTimeout(ctx, crossLockWait)
		unlock, err := v.CrossLock(lctx, principal+"/"+provider+"/"+account)
		cancel()
		if err != nil {
			return Access{}, fmt.Errorf("credential lock across hub replicas: %w", err)
		}
		defer unlock()
	}

	if err := v.syncAlias(principal, provider, account, identity); err != nil {
		return Access{}, err
	}

	for attempt := 0; attempt < 2; attempt++ {
		c, err := v.Store.Credential(principal, provider, account)
		if err != nil {
			return Access{}, err
		}
		if v.CredentialID(*c) != identity {
			return Access{}, corestore.ErrCredConflict
		}
		var cached Access
		haveCached := len(c.AccessSealed) > 0 &&
			sl.Open(c.AccessSealed, &cached, principal, provider, account, "access") == nil
		if haveCached && cached.ExpiresAt != nil && cached.ExpiresAt.Sub(v.now()) >= v.minTTL() &&
			!v.upstreamDue(sl, c) {
			return cached, nil
		}
		if c.ReauthRequired && !(probe && probeThrough(c)) {
			// The refresh token is dead; asking again only fails again. What
			// is still cached was never refused (a refused one was dropped),
			// so it runs out on its own — then nothing more is issued.
			if haveCached && cached.ExpiresAt != nil && cached.ExpiresAt.After(v.now()) {
				return cached, nil
			}
			return Access{}, reauthErr(c)
		}

		var s Secret
		if err := sl.Open(c.SecretSealed, &s, principal, provider, account, "secret"); err != nil {
			return Access{}, err
		}
		if s.MeterID == "" {
			s.MeterID = credentialID(principal, provider, s)
		}
		acc, next, via, rerr := v.refresh(ctx, provider, s)
		next.MeterID = s.MeterID
		at := v.now()
		// The audit says where the refresh ran when a node carried it
		// (claude-fleet#1490): refresh_via=<login>@<host>.
		viaNote := ""
		if via != "" {
			viaNote = " · refresh_via=" + via
		}
		if v.Replica != "" {
			viaNote += " · replica=" + v.Replica
		}
		if rerr != nil {
			reauth := NeedsReauth(rerr)
			if reauth {
				// The provider refused the refresh token itself
				// (claude-fleet#2007): only a new login helps. Say so on the
				// row, so the pages and the next lease read it.
				_ = v.Store.MarkReauthRequired(principal, provider, account, truncate(rerr.Error(), 300), false, at)
			} else {
				_ = v.Store.NoteRefreshError(principal, provider, account, truncate(rerr.Error(), 300), at)
			}
			_ = v.Store.AddCredAudit(corestore.CredAudit{At: at, Action: corestore.CredRefresh, PrincipalID: principal,
				Provider: provider, Account: account, Detail: "failed: " + truncate(rerr.Error(), 300) + viaNote})
			if reauth {
				_ = v.Store.AddCredAudit(corestore.CredAudit{At: at, Action: corestore.CredReauth, PrincipalID: principal,
					Provider: provider, Account: account, Detail: "the provider refused the refresh token: " + truncate(rerr.Error(), 300)})
			}
			if errors.Is(rerr, ErrUpstreamWithdrawn) {
				// The upstream no longer lends this account (claude-fleet#5846):
				// what is cached here stops with it.
				if haveCached {
					_ = v.Store.DropAccess(principal, provider, account, c.Version, at)
				}
				return Access{}, rerr
			}
			// A still-valid cached token beats nothing: the node gets a
			// shorter lease and asks again sooner.
			if haveCached && cached.ExpiresAt != nil && cached.ExpiresAt.After(at) {
				return cached, nil
			}
			if reauth {
				return Access{}, fmt.Errorf("%w (%v)", ErrReauthRequired, rerr)
			}
			return Access{}, fmt.Errorf("%w: %v", ErrRefreshFailed, rerr)
		}
		secretBlob, err := sl.Seal(next, principal, provider, account, "secret")
		if err != nil {
			return Access{}, err
		}
		accessBlob, err := sl.Seal(acc, principal, provider, account, "access")
		if err != nil {
			return Access{}, err
		}
		err = v.Store.SaveRefresh(principal, provider, account, c.Version, secretBlob, accessBlob, acc.ExpiresAt, at)
		if errors.Is(err, corestore.ErrCredConflict) {
			// The operator replaced the secret mid-refresh. What we just
			// minted came from the old one; read again and redo it.
			continue
		}
		if err != nil {
			// The refresh token has already rotated at the provider; losing
			// the new one here would strand the account. Say so loudly.
			return Access{}, fmt.Errorf("save refreshed credential (the rotated refresh token is lost; re-store this credential): %w", err)
		}
		if err := v.shareRefresh(*c, next, acc, at); err != nil {
			return Access{}, err
		}
		_ = v.Store.AddCredAudit(corestore.CredAudit{At: at, Action: corestore.CredRefresh, PrincipalID: principal,
			Provider: provider, Account: account, ExpiresAt: acc.ExpiresAt, Detail: "ok" + viaNote})
		return acc, nil
	}
	return Access{}, corestore.ErrCredConflict
}

// ErrReauthRequired: the provider has refused this account's refresh token
// (or a setup token was revoked upstream) — nothing is leased from it until
// the operator logs in again and stores the new credential. Its leading word
// is the status word the node, the pages and the doctor read.
var ErrReauthRequired = errors.New("reauth_required: the provider refused this account's credential; log in again and store the new one")

func reauthErr(c *corestore.Credential) error {
	since := ""
	if c.ReauthRequiredAt != nil {
		since = " since " + c.ReauthRequiredAt.UTC().Format(time.RFC3339)
	}
	return fmt.Errorf("%w%s", ErrReauthRequired, since)
}

// AccessFingerprint names one access token without carrying it: the hex
// SHA-256 of the token. A node reports an upstream refusal by it
// (upstream_rejected.fingerprint, claude-fleet#2007) and the vault compares it
// with what it has cached, so neither side sends a token back.
func AccessFingerprint(token string) string {
	return codex.AccessFingerprint(token)
}

// RejectUpstream records that the upstream refused the access token
// fingerprint names, for one credential (claude-fleet#2007): a revoked
// authorization (token_revoked — a logout, a revocation, or a refresh token
// reused after it rotated elsewhere) keeps its exp, so the clock alone would
// hand the dead token out for days. When fingerprint is the cached access,
// the cache is dropped — the next Lease refreshes from the stored refresh
// token, and a refresh the provider refuses marks the account
// reauth_required. A setup token (it cannot be refreshed) refused upstream is
// marked reauth_required at once. A fingerprint that matches nothing the
// vault holds — a report about a token already replaced — changes nothing:
// dropped is false. by names who reported it, for the audit.
func (v *Vault) RejectUpstream(principal, provider, account, fingerprint, code, by string) (dropped bool, err error) {
	if provider == GitHub || fingerprint == "" {
		return false, nil
	}
	sl, err := v.sealer()
	if err != nil {
		return false, err
	}
	l := v.lock(principal, provider, account)
	l.Lock()
	defer l.Unlock()
	c, err := v.Store.Credential(principal, provider, account)
	if err != nil {
		return false, err
	}
	at := v.now()
	detail := optionalCode(code) + optionalBy(by)
	if c.Kind == KindSetupToken || provider == DeepSeek {
		var s Secret
		if err := sl.Open(c.SecretSealed, &s, principal, provider, account, "secret"); err != nil {
			return false, err
		}
		token, what := s.SetupToken, "setup token"
		if provider == DeepSeek {
			token, what = s.APIKey, "api key"
		}
		if AccessFingerprint(token) != fingerprint || c.ReauthRequired {
			return false, nil
		}
		if err := v.Store.MarkReauthRequired(principal, provider, account, "upstream rejected the "+what+": "+code, false, at); err != nil {
			return false, err
		}
		_ = v.Store.AddCredAudit(corestore.CredAudit{At: at, Action: corestore.CredUpstreamRejected, PrincipalID: principal,
			Provider: provider, Account: account, Detail: detail + " · " + what + ": reauth_required"})
		return true, nil
	}
	if v.Upstream != nil {
		// A borrowed account's refusal is the upstream's to act on
		// (claude-fleet#5846): it goes up with the next upstream lease.
		var s Secret
		if sl.Open(c.SecretSealed, &s, principal, provider, account, "secret") == nil && s.Upstream != "" {
			v.Upstream.Reject(provider, s.Upstream, fingerprint, code)
		}
	}
	var cached Access
	if len(c.AccessSealed) == 0 || sl.Open(c.AccessSealed, &cached, principal, provider, account, "access") != nil ||
		AccessFingerprint(cached.AccessToken) != fingerprint {
		return false, nil
	}
	if err := v.Store.DropAccess(principal, provider, account, c.Version, at); err != nil {
		if errors.Is(err, corestore.ErrCredConflict) {
			return false, nil // refreshed meanwhile: the refused token is already gone
		}
		return false, err
	}
	_ = v.Store.AddCredAudit(corestore.CredAudit{At: at, Action: corestore.CredUpstreamRejected, PrincipalID: principal,
		Provider: provider, Account: account, ExpiresAt: cached.ExpiresAt, Detail: detail + " · cached access dropped"})
	return true, nil
}

func optionalCode(code string) string {
	if code == "" {
		return "rejected"
	}
	return truncate(code, 64)
}

func optionalBy(by string) string {
	if by == "" {
		return ""
	}
	return " · by " + truncate(by, 128)
}

// refresh runs the Refresher, asking a RefresherVia where it ran.
func (v *Vault) refresh(ctx context.Context, provider string, s Secret) (Access, Secret, string, error) {
	if provider == DeepSeek || provider == GitHub || s.SetupToken != "" {
		return Access{}, s, "", fmt.Errorf("%w: a %s credential is never refreshed", ErrRefreshFailed, provider)
	}
	if s.Remote != nil {
		// Lent by another core (§6.1): asked of it, never refreshed here.
		if v.Remotes == nil {
			return Access{}, s, "", fmt.Errorf("%w: a remote source needs a core that leases them", ErrRefreshFailed)
		}
		acc, err := v.Remotes.LeaseRemote(ctx, provider, *s.Remote)
		return acc, s, "remote", err
	}
	if s.Upstream != "" {
		// Borrowed (claude-fleet#5846): asked of the upstream, never refreshed here.
		if v.Upstream == nil {
			return Access{}, s, "", fmt.Errorf("%w: account %s is borrowed from an upstream hub, and none is configured (CCQUOTA_FLEET_CRED_UPSTREAM_URL)", ErrRefreshFailed, s.Upstream)
		}
		acc, err := v.Upstream.Lease(ctx, provider, s.Upstream)
		next := s
		if err == nil {
			if acc.IDToken != "" {
				next.IDToken = acc.IDToken
			}
			if acc.AccountID != "" {
				next.AccountID = acc.AccountID
			}
		}
		return acc, next, "upstream", err
	}
	if rv, ok := v.Refresher.(RefresherVia); ok {
		return rv.RefreshVia(ctx, provider, s)
	}
	acc, next, err := v.Refresher.Refresh(ctx, provider, s)
	return acc, next, "", err
}

func truncate(s string, n int) string {
	if len(s) <= n {
		return s
	}
	return s[:n] + "…"
}

// SealNote / OpenNote seal a short-lived note to one principal under a kind —
// never a credential: a member's own sign-in carries its PKCE half through
// the browser this way (claude-fleet#4035), so any replica can finish it and
// no table holds a half-done login. The kind is in the additional data, so a
// note sealed for one purpose or person does not open as another.
func (v *Vault) SealNote(note any, principal, kind string) ([]byte, error) {
	sl, err := v.sealer()
	if err != nil {
		return nil, err
	}
	return sl.Seal(note, principal, "note", kind, "note")
}

func (v *Vault) OpenNote(blob []byte, note any, principal, kind string) error {
	sl, err := v.sealer()
	if err != nil {
		return err
	}
	return sl.Open(blob, note, principal, "note", kind, "note")
}

// SealPerson / OpenPerson seal a person's own data at rest under a key
// derived for that principal and purpose (claude-fleet#4060: a trial's kept
// conversation). A blob sealed for one principal never opens as another's —
// neither the key nor the additional data match.
func (v *Vault) SealPerson(data any, principal, purpose string) ([]byte, error) {
	sl, err := v.sealer()
	if err != nil {
		return nil, err
	}
	ps, err := sl.forPerson(principal, purpose)
	if err != nil {
		return nil, err
	}
	return ps.Seal(data, principal, "person", purpose, "data")
}

func (v *Vault) OpenPerson(blob []byte, data any, principal, purpose string) error {
	sl, err := v.sealer()
	if err != nil {
		return err
	}
	ps, err := sl.forPerson(principal, purpose)
	if err != nil {
		return err
	}
	return ps.Open(blob, data, principal, "person", purpose, "data")
}
