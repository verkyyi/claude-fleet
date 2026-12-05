// Package credgate is the hub's one doorway into the credential gateway core
// (凭据网关核心): custody of subscriptions and upstream keys, their renewal,
// the leases handed to a machine's proxy, and the login notes of a person's own
// subscription. docs/dev/CRED-GATEWAY.md is the design; this package is its
// first step (P1 ①): an interface, Core, and one implementation, Embed, that
// is today's credvault.Vault wrapped as is — every method forwards to the
// vault's method of the same name, so the hub behaves byte for byte as before.
//
// Later steps add a store interface of the core's own (②), a remote Core that
// talks HTTP to a core in its own process (③), and one suite run against both
// (④). Until then hub code reaches the core through Server.cred() — never the
// Vault field — and the vocabulary below (providers, kinds, errors, wire types)
// is re-exported so a hub file needs no credvault import. What still bypasses
// the seam is the exemption list in hub/api/cred_core_guard_test.go.
package credgate

import (
	"context"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credvault"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// Core is everything the hub asks of the credential gateway core in-process.
// A credential is still named by store.Credential (the core's row, read by the
// hub today); step ② replaces it with a type of the core's own.
type Core interface {
	// On reports whether a core is configured at all. Off — no credential
	// key — every credential route answers 503 as before.
	On() bool
	// Locked is the KMS lock state; nil = usable.
	Locked() *LockState

	// Identity readers: pure functions of a stored credential.
	CredentialID(c store.Credential) string
	AccountUUID(c store.Credential) string
	PlanMetadata(c store.Credential) (plan, source string)
	PlanTier(c store.Credential) string
	PlanRegistration(c store.Credential) (registered, tier string)
	BedrockKey(c store.Credential) (BedrockKey, error)
	UpstreamPaused(c store.Credential) bool

	// Lease is a short-lived access token for one account, renewed first
	// when its remaining life is short. LeaseProbe is the reader's variant
	// that may try a credential marked for re-login.
	Lease(ctx context.Context, principal, provider, account string) (Access, error)
	LeaseProbe(ctx context.Context, principal, provider, account string) (Access, error)

	// Custody writes.
	Put(principal, provider, account string, s Secret) error
	BindAccountUUID(principal, provider, account, uuid string) error
	SetPlan(principal, provider, account, plan, tier string) error
	ImportBrowser(ctx context.Context, owner, provider, account, token string, again bool,
		validate func() (Secret, Access, error)) (*store.Credential, bool, error)
	RejectUpstream(principal, provider, account, fingerprint, code, by string) (dropped bool, err error)

	// Login notes: the sealed state a browser carries between the two halves
	// of a subscription login (a person's own, or an admin's pool import).
	SealNote(note any, principal, kind string) ([]byte, error)
	OpenNote(blob []byte, note any, principal, kind string) error

	// CanRefresh / Refresh validate a refresh token against its provider
	// without storing it (an admin's pool import). Refresh is called only
	// after CanRefresh answered true.
	CanRefresh() bool
	Refresh(ctx context.Context, provider string, s Secret) (Access, Secret, error)
}

// Embed is the in-process core: the vault itself. A nil vault is a core that
// is off, exactly as a nil Server.Vault was.
func Embed(v *credvault.Vault) Core { return embedded{v: v} }

type embedded struct{ v *credvault.Vault }

func (e embedded) On() bool           { return e.v != nil }
func (e embedded) Locked() *LockState { return e.v.Locked() }

func (e embedded) CredentialID(c store.Credential) string { return e.v.CredentialID(c) }
func (e embedded) AccountUUID(c store.Credential) string  { return e.v.AccountUUID(c) }
func (e embedded) PlanMetadata(c store.Credential) (string, string) {
	return e.v.PlanMetadata(c)
}
func (e embedded) PlanTier(c store.Credential) string { return e.v.PlanTier(c) }
func (e embedded) PlanRegistration(c store.Credential) (string, string) {
	return e.v.PlanRegistration(c)
}
func (e embedded) BedrockKey(c store.Credential) (BedrockKey, error) { return e.v.BedrockKey(c) }
func (e embedded) UpstreamPaused(c store.Credential) bool            { return e.v.UpstreamPaused(c) }

func (e embedded) Lease(ctx context.Context, principal, provider, account string) (Access, error) {
	return e.v.Lease(ctx, principal, provider, account)
}
func (e embedded) LeaseProbe(ctx context.Context, principal, provider, account string) (Access, error) {
	return e.v.LeaseProbe(ctx, principal, provider, account)
}

func (e embedded) Put(principal, provider, account string, s Secret) error {
	return e.v.Put(principal, provider, account, s)
}
func (e embedded) BindAccountUUID(principal, provider, account, uuid string) error {
	return e.v.BindAccountUUID(principal, provider, account, uuid)
}
func (e embedded) SetPlan(principal, provider, account, plan, tier string) error {
	return e.v.SetPlan(principal, provider, account, plan, tier)
}
func (e embedded) ImportBrowser(ctx context.Context, owner, provider, account, token string, again bool,
	validate func() (Secret, Access, error)) (*store.Credential, bool, error) {
	return e.v.ImportBrowser(ctx, owner, provider, account, token, again, validate)
}
func (e embedded) RejectUpstream(principal, provider, account, fingerprint, code, by string) (bool, error) {
	return e.v.RejectUpstream(principal, provider, account, fingerprint, code, by)
}

func (e embedded) SealNote(note any, principal, kind string) ([]byte, error) {
	return e.v.SealNote(note, principal, kind)
}
func (e embedded) OpenNote(blob []byte, note any, principal, kind string) error {
	return e.v.OpenNote(blob, note, principal, kind)
}

func (e embedded) CanRefresh() bool { return e.v.Refresher != nil }
func (e embedded) Refresh(ctx context.Context, provider string, s Secret) (Access, Secret, error) {
	return e.v.Refresher.Refresh(ctx, provider, s)
}

// The core's vocabulary, re-exported so a hub file names it without importing
// the vault. Aliases and the same values: errors.Is / errors.As and every
// comparison behave exactly as with the credvault names.
type (
	Vault                = credvault.Vault
	Access               = credvault.Access
	Secret               = credvault.Secret
	LockState            = credvault.LockState
	BedrockKey           = credvault.BedrockKey
	ProxyAnswer          = credvault.ProxyAnswer
	ProxyRefresher       = credvault.ProxyRefresher
	RelayRefresher       = credvault.RelayRefresher
	ProviderRefusal      = credvault.ProviderRefusal
	UpstreamLeaseRequest = credvault.UpstreamLeaseRequest
)

const (
	Claude   = credvault.Claude
	Codex    = credvault.Codex
	GitHub   = credvault.GitHub
	DeepSeek = credvault.DeepSeek

	KindSetupToken = credvault.KindSetupToken
	KindAPIKey     = credvault.KindAPIKey
	KindBedrock    = credvault.KindBedrock

	ClaudeClientID = credvault.ClaudeClientID
	CodexClientID  = credvault.CodexClientID

	QuotaReauthPrefix       = credvault.QuotaReauthPrefix
	RelayPassHeader         = credvault.RelayPassHeader
	UpstreamCredentialsPath = credvault.UpstreamCredentialsPath
)

var (
	ErrLocked             = credvault.ErrLocked
	ErrReauthRequired     = credvault.ErrReauthRequired
	ErrRefreshUnavailable = credvault.ErrRefreshUnavailable
	ErrImportExists       = credvault.ErrImportExists
	ErrImportMissing      = credvault.ErrImportMissing
)

func ValidProvider(p string) bool           { return credvault.ValidProvider(p) }
func JWTExpiry(tok string) *time.Time       { return credvault.JWTExpiry(tok) }
func AccessFingerprint(token string) string { return credvault.AccessFingerprint(token) }
