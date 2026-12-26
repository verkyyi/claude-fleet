// Package credgate is the hub's one doorway into the credential gateway core
// (凭据网关核心): custody of subscriptions and upstream keys, their renewal,
// the leases handed to a machine's proxy, and the login notes of a person's own
// subscription. docs/dev/CRED-GATEWAY.md is the design; this package is its
// first step (P1 ①): an interface, Core, and one implementation, Embed, that
// is today's credvault.Vault wrapped as is — every method forwards to the
// vault's method of the same name, so the hub behaves byte for byte as before.
//
// Step ② added the core's own storage interface (Store, store.go — the
// vault holds one), the PolicySource / BudgetSource readers and the core's
// own tables; later steps add a remote Core that talks HTTP to a core in its
// own process (③) and one suite run against both (④). Until then hub code
// reaches the core through Server.cred() — never the Vault field — and the
// vocabulary below (providers, kinds, errors, wire types) is re-exported so a
// hub file needs no credvault import. What still bypasses
// the seam is the exemption list in hub/api/cred_core_guard_test.go.
package credgate

import (
	"context"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credvault"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/credproxy"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/model"
)

// Core is everything the hub asks of the credential gateway core in-process.
// A credential is still named by Credential (the core's row, read by the
// hub today); step ② replaces it with a type of the core's own.
type Core interface {
	// On reports whether a core is configured at all. Off — no credential
	// key — every credential route answers 503 as before.
	On() bool
	// Locked is the KMS lock state; nil = usable.
	Locked() *LockState

	// Identity readers: pure functions of a stored credential.
	CredentialID(c Credential) string
	AccountUUID(c Credential) string
	PlanMetadata(c Credential) (plan, source string)
	PlanTier(c Credential) string
	PlanRegistration(c Credential) (registered, tier string)
	BedrockKey(c Credential) (BedrockKey, error)
	UpstreamPaused(c Credential) bool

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
		validate func() (Secret, Access, error)) (*Credential, bool, error)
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

	// The sign-in and the token import as one call each (§2.16, P2b): the
	// core mints the flow, exchanges the code and probes the token from its
	// own network, so with a remote core no verifier, code answer or token
	// crosses the hub. Who may sign in is the caller's to have judged.
	// LoginStart / LoginFinish take kind LoginOwn or LoginPool; ImportToken
	// is the pasted setup-token / refresh token; PutChecked is Put after the
	// provider was asked. Refusals carry the Code* words (login.go).
	LoginStart(kind, principal, provider, account string, again bool) (LoginStarted, error)
	LoginFinish(ctx context.Context, kind, principal, flow, paste string) (*Credential, bool, error)
	ImportToken(ctx context.Context, owner, provider, account, token string, again bool) (*Credential, bool, error)
	PutChecked(ctx context.Context, principal, provider, account string, s Secret) error

	// ── P1 ③a: the core's decisions, moved out of hub/api ──────────────────
	// (docs/dev/CRED-GATEWAY.md §2, §7 ③a). Embedded they read the core's
	// store, vault, policy source and memory, and ask the host only what
	// Hub names; a remote core (③c) answers the same calls over HTTP.

	// Source policy (§3.2): judge sources against an allowance the host built.
	Verdict(c Credential, p SourcePolicy) (uuid, why string)
	FilterByPolicy(rows []Credential, p SourcePolicy) []Credential
	Dedup(rows []Credential) []Credential

	// Selection (§2.3 / §2.6 / §2.7): the accounts a session may use, its
	// binding, an account's limit state and the Codex capacity order.
	Sources(principal, endpointID, provider string) ([]Credential, error)
	NoSourceWhy(principal, endpointID, provider string) string
	Bind(workerID, principal, endpointID, provider string, now time.Time, requestBoundary ...bool) (SessionBind, error)
	SvcYield(principal string, choices []Credential, now time.Time) []Credential
	AtLimit(c Credential, now time.Time) string
	Peak(c Credential, now time.Time) float64
	ByHeadroom(choices []Credential, now time.Time) []Credential
	CodexQuotaFor(c Credential, now time.Time) CodexQuotaInput
	CodexQuota(c Credential, now time.Time, cat PlanCapacityCatalog) CodexQuotaInput
	CodexInputs(choices []Credential, b SessionBind, now time.Time, cat PlanCapacityCatalog) []CodexQuotaInput
	CodexSelect(choices []Credential, b SessionBind, now time.Time, boundary bool) (Credential, string)
	AffinityChoice(principal, endpoint string, affinity CodexAffinity, now time.Time, route bool) (Credential, error)
	AffinityBind(worker, principal, endpoint string, route credproxy.CodexRoute, now time.Time) (SessionBind, CodexAffinity, error)
	LeaseIdentified(ctx context.Context, owner, provider, account string) (Access, string, error)

	// The central proxy (§2.3, §2.7) and a session's binding (§2.6).
	Resolve(ctx context.Context, req credproxy.ResolveRequest, now time.Time) (CredProxyResolve, error)
	Rebind(ctx context.Context, req RebindRequest, now time.Time) (CredProxyRebind, error)
	GetBind(workerID, endpointID string, now time.Time) (principal string, binds []SessionBind, err error)
	SetBind(workerID, endpointID, provider, account, owner, actor string, now time.Time) (SessionBind, error)

	// Session passes (§2.1 / §2.2 / §2.4 / §2.5).
	PassOn() bool
	PassPub() string
	PassPubPrev() string
	SignPass(c PassClaims) (string, error)
	ParsePass(tok string, now time.Time) (*PassClaims, string)
	VerifyPass(tok, wantPrincipal, wantProvider string, fresh bool, now time.Time) (PassView, *PassClaims)
	PassEndpoint(id string, now time.Time) string
	MintPass(cl Claims, req MintRequest, now time.Time) (PassClaims, string, error)
	RenewPass(cl Claims, tok string, now time.Time) (Renewal, error)
	RevokePass(id, endpointID, actor, reason string, now time.Time) (SessionCred, bool, error)
	// InspectPass: cl carries the endpoint and the person the hub judges the
	// login to be (Sub) — a remote core answers PrincipalForLease from it;
	// embedded reads its own Hub and ignores cl.
	InspectPass(cl Claims, req InspectRequest, endpointID string, now time.Time) (map[string]any, bool)
	Passes(liveOnly bool, now time.Time, limit int) ([]SessionCred, error)
	PassesSignedBefore(t, now time.Time) (int, error)
	ForgetPass(id string)
	Preflight(cl Claims, provider string) (verdict, reason string, accounts int)

	// ── P1 ③b: what was left in hub/api, moved behind the same door ────────

	// Custody (§2.15): the sources' rows, revocations, the audit.
	ListSources(principal string) ([]Credential, error)
	Source(owner, provider, account string) (*Credential, error)
	BedrockSources() ([]Credential, error)
	DeleteSource(owner, provider, account string) error
	SetSourceClass(owner, provider, account, class string, now time.Time) error
	Revoked(machine, principal string) (*CredRevocation, error)
	Revocations() ([]CredRevocation, error)
	Revoke(machine, principal, reason string, now time.Time) error
	Unrevoke(machine, principal string) (bool, error)
	Audit(a CredAudit) error
	AuditLog(principal string, limit int) ([]CredAudit, error)

	// A trusted, separated machine's lease (§2.9).
	LeaseForMachine(ctx context.Context, cl Claims, rejected []UpstreamRejected) (MachineLease, error)

	// Budgets (§4) and the ledger (§2.10, §2.14): the hub's rules, translated
	// into documents, evaluated over the core's ledger; the ledger's writes
	// and the reads a page shows beside a standing.
	EvalBudgets(docs []BudgetDoc, now time.Time) ([]BudgetEval, error)
	PersonUsage(principal string, since time.Time) ([]PersonUsageRow, error)
	PricedUsage(principal string, since time.Time) ([]PersonModelUsage, error)
	SvcUsage(principal, tenant string, since, until time.Time) ([]SvcUsageRow, error)
	RecordUsage(u PoolUsage) error
	RecordAggregate(principal, provider string, tokens, requests int64, now time.Time) error

	// A source's quota readings (§8 #6): filed under its credential identity,
	// with who filed them; the read bookkeeping; a node report's admission.
	FileLimits(snap *model.LimitsSnapshot, by string) error
	FileQuota(q model.QuotaSnapshot) error
	QuotaRead(id string) (*CredentialQuotaRead, error)
	NoteQuotaRead(id string, at time.Time, note string) error
	AcceptNodeReading(endpointID, person, provider, account string, at, since time.Time) (Credential, string, bool)
	CapacityCatalog() (PlanCapacityRevision, error)

	// The login flows' core half (§2.16): the «needs a new login» mark and a
	// browser login's one-time state.
	MarkReauth(owner, provider, account, credentialID, why, endpointID string, at time.Time) (bool, error)
	LiftReauth(owner, provider, account, endpointID, detail string, at time.Time) bool
	SpendLoginState(nonce string, expires, now time.Time) (bool, error)

	// The relay pass frl2 (§2.17): minted and verified with the pass key.
	MintRelayPass2(machine, login, principal string, now time.Time) (tok, word string, exp time.Time, err error)
	VerifyRelayPass2(tok string, now time.Time) (*RelayPass2Claims, string)

	// The Bedrock fallback's decision (§8 #10) and its month's spend.
	BedrockFallback(cr BedrockCaller, c *PassClaims, model string, now time.Time) (credproxy.Fallback, error)
	BedrockSpendUSD(now time.Time) (float64, error)

	// The plan capacity catalog and the chooser's preview (§2.15).
	Capacity() (current PlanCapacityRevision, history []PlanCapacityRevision, err error)
	SetCapacity(cat PlanCapacityCatalog, expected int64, actor string, now time.Time) (PlanCapacityRevision, error)
	CodexPreview(workerID string, newSession bool, now time.Time) (map[string]any, error)

	// The hub's own reads of the core's tables (④, the guard's (b) group):
	// the ledger by person, source, session and last use; a session's
	// bindings; an endpoint's passes, counted live or revoked. Embedded each
	// is the one store method the hub called before.
	UsageFor(principal string, since, until time.Time) ([]PoolUsage, error)
	UsageBySource(since time.Time) ([]SourceUsage, error)
	UsageByWorker(since time.Time) (map[string]int64, error)
	UsageLastAt(principal string, since time.Time) (time.Time, error)
	SessionBinds(workerID string) ([]SessionBind, error)
	LiveEndpointPasses(endpointID string, cutoff, now time.Time) (int, error)
	RevokeEndpointPasses(endpointID, by, reason string, now time.Time) (int, error)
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
	SetupTokenLife = credvault.SetupTokenLife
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
	ErrNotBedrock         = credvault.ErrNotBedrock
	ErrUpstreamWithdrawn  = credvault.ErrUpstreamWithdrawn
	ErrSetupTokenExpired  = credvault.ErrSetupTokenExpired
	ErrRefreshFailed      = credvault.ErrRefreshFailed
)

func ValidProvider(p string) bool           { return credvault.ValidProvider(p) }
func JWTExpiry(tok string) *time.Time       { return credvault.JWTExpiry(tok) }
func AccessFingerprint(token string) string { return credvault.AccessFingerprint(token) }

// ConnectedSetupToken is the secret a pasted Claude setup-token is kept as
// when the paste states no end: one SetupTokenLife from now.
func ConnectedSetupToken(token string, now time.Time) Secret {
	return credvault.ConnectedSetupToken(token, now)
}
