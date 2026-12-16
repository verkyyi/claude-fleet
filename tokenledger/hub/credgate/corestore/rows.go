package corestore

// The rows of the tables the credential gateway core owns
// (docs/dev/CRED-GATEWAY.md §1.4), moved here from hub/store in P1 ②. hub/store
// keeps every name as an alias (type X = corestore.X), so its callers are
// untouched; the vault (hub/credvault) names them here and so needs no
// hub/store import.

import (
	"errors"
	"math"
	"regexp"
	"strings"
	"time"
)

// ---- store: credential_quota.go

// CredentialQuotaRead persists the last attempt separately from successful
// snapshots, so a restart cannot hide a failed read or erase its last good data.
type CredentialQuotaRead struct {
	At    time.Time `json:"at"`
	Error string    `json:"error,omitempty"`
}

// ---- store: fleet_codex_affinity.go

type CodexAffinity struct {
	Owner, Account, CredentialID, AccountKey string
}

// A continuation's verdicts: what the recorded references say about a
// request, not a failing database. Each crosses the core's wire as itself
// (credgate wireSentinels), so the session sees the verdict — never "the
// core's storage failed" for a reference it simply never recorded.
var (
	// ErrUnknownReference: a reference no recorded response produced.
	ErrUnknownReference = errors.New("unknown_reference")
	// ErrExpiredReference: a reference past its retention.
	ErrExpiredReference = errors.New("expired_reference")
	// ErrAmbiguousReference: a reference recorded under two identities.
	ErrAmbiguousReference = errors.New("ambiguous_reference")
	// ErrMixedAccounts: the references name more than one account.
	ErrMixedAccounts = errors.New("mixed_accounts")
)

// ---- store: fleet_cred_key.go

// CredUnlock is the audit action for the vault's key being unwrapped (or
// failing to be): one row per attempt outcome, carrying the KMS request id.
const CredUnlock = "unlock"

// VaultKey is the wrapped data key. KMSKeyID is the master key it was wrapped
// under, as the hub was configured to name it (an id or an alias).
type VaultKey struct {
	KMSKeyID    string
	Wrapped     string // KMS CiphertextBlob
	CreatedAt   time.Time
	RewrappedAt *time.Time
}

// ErrNoVaultKey is returned before the first KMS-mode start has wrapped a key.
var ErrNoVaultKey = errors.New("no wrapped vault key yet")

// ---- store: fleet_creds.go

// Audit actions.
const (
	CredIssue    = "issue"    // a node received a lease
	CredDeny     = "deny"     // a node asked and was refused
	CredRefresh  = "refresh"  // the hub refreshed an account (ok or failed: see detail)
	CredPut      = "put"      // the operator stored or replaced a credential
	CredDelete   = "delete"   // the operator removed a credential
	CredRevoke   = "revoke"   // a node / person was revoked
	CredUnrevoke = "unrevoke" // a revocation was lifted
	// CredUpstreamRejected: a node reported that the upstream refused the
	// access token it was leased (claude-fleet#2007); the hub dropped its
	// cached copy. Detail names the code (token_revoked, …) and who said so.
	CredUpstreamRejected = "upstream_rejected"
	// CredReauth: the provider refused the stored refresh token itself
	// (invalid_grant and kin) — nothing more is leased from this account
	// until the operator logs in again and stores the new one.
	CredReauth = "reauth_required"
	// CredBind: the operator recorded which usage account an existing
	// credential belongs to (claude-fleet#2169) — no secret changed hands.
	// Detail names the account_uuid, never anything sealed.
	CredBind = "bind"
	// CredPlan: an admin recorded which subscription plan (and tier) an
	// existing credential is on (claude-fleet EEJD). Detail names the plan.
	CredPlan = "plan"
	// CredSource: an admin recorded a pool subscription's source class
	// (WACK C1). Detail names the class.
	CredSource = "source"
	// CredPolicy: an admin set or cleared a subscription allowlist
	// (claude-fleet#3043) — a machine's or a person's. Detail names the
	// scope and the subscription IDs, never a secret.
	CredPolicy = "policy"
	// CredPool: a subscription moved into another pool (task PNWW). Detail
	// names the pools, never a secret.
	CredPool = "pool"
)

// PoolPrincipal is the principal_id of a SHARED-POOL credential
// (claude-fleet#1463): an account that belongs to the machine's pool rather
// than to one person (docs/SHARED-MACHINE.md 2b). A node's lease is answered
// with its own person's rows AND every pool row — still only for a login that
// IS some active principal, and still subject to that person's / machine's
// revocation. It is a sentinel, never a row in fleet_principals
// (insertPrincipal refuses it).
const PoolPrincipal = "pool"

// Credential is one stored (principal, provider, account) row. The sealed
// blobs are opaque here. Kind and SecretExpiresAt are metadata about the
// long-lived half (credvault.Kind*): "" on a row from before the column means
// the provider's original kind (refresh_token; token for github).
type Credential struct {
	PrincipalID     string     `json:"principal_id"`
	Provider        string     `json:"provider"`
	Account         string     `json:"account"`
	Kind            string     `json:"kind,omitempty"`
	SecretExpiresAt *time.Time `json:"secret_expires_at,omitempty"`
	SecretSealed    []byte     `json:"-"`
	AccessSealed    []byte     `json:"-"`
	AccessExpiresAt *time.Time `json:"access_expires_at,omitempty"`
	Version         int64      `json:"version"`
	RefreshedAt     *time.Time `json:"refreshed_at,omitempty"`
	RefreshError    string     `json:"refresh_error,omitempty"`
	// ReauthRequiredAt: since when the provider has refused this account's
	// refresh token (claude-fleet#2007). Set, nothing is refreshed or
	// leased from the row until a put replaces the secret; ReauthRequired
	// is the same fact as the status word the pages and the agent read.
	ReauthRequiredAt *time.Time `json:"reauth_required_at,omitempty"`
	ReauthRequired   bool       `json:"reauth_required,omitempty"`
	// SourceClass is what an admin recorded a POOL row as (WACK C1):
	// SourceSubscription or SourceAPI; "" = not recorded (read as a
	// subscription). A person's own row is always SourceBYO — see
	// Credential.Source.
	SourceClass string `json:"source_class,omitempty"`
	// PoolID is the subscription pool the row sits in (task PNWW, hub_pools);
	// "" = its default: platform-default for a shared row, the owner's
	// personal pool for a person's own — see EffectivePoolID.
	PoolID    string    `json:"pool_id,omitempty"`
	CreatedAt time.Time `json:"created_at"`
	UpdatedAt time.Time `json:"updated_at"`
}

// Source classes (WACK C1): where a subscription's quota comes from — the
// shared pool's personal subscriptions, the pool's commercial API keys, or a
// person's own (自带).
const (
	SourceSubscription = "subscription"
	SourceAPI          = "api"
	SourceBYO          = "byo"
)

// ValidPoolSource says whether v may be recorded on a pool row.
func ValidPoolSource(v string) bool { return v == SourceSubscription || v == SourceAPI }

// Source is c's class: a person's own row is byo; a pool row is what was
// recorded, else a subscription.
func (c Credential) Source() string {
	if c.PrincipalID != PoolPrincipal {
		return SourceBYO
	}
	if ValidPoolSource(c.SourceClass) {
		return c.SourceClass
	}
	return SourceSubscription
}

// CredAudit is one audit row.
type CredAudit struct {
	ID          int64      `json:"id"`
	At          time.Time  `json:"at"`
	Action      string     `json:"action"`
	PrincipalID string     `json:"principal_id,omitempty"`
	Provider    string     `json:"provider,omitempty"`
	Account     string     `json:"account,omitempty"`
	Hostname    string     `json:"hostname,omitempty"`
	OSUser      string     `json:"os_user,omitempty"`
	EndpointID  string     `json:"endpoint_id,omitempty"`
	ExpiresAt   *time.Time `json:"expires_at,omitempty"`
	Detail      string     `json:"detail,omitempty"`
}

// CredRevocation stops leases: a hostname alone revokes the node, a principal
// alone revokes the person everywhere, both revoke the person on that node.
type CredRevocation struct {
	Hostname    string    `json:"hostname,omitempty"`
	PrincipalID string    `json:"principal_id,omitempty"`
	RevokedAt   time.Time `json:"revoked_at"`
	Reason      string    `json:"reason,omitempty"`
}

// ErrCredConflict is returned when a credential changed under a writer that
// read an older version.
var ErrCredConflict = errors.New("credential changed concurrently")

// ErrNoCredential is returned for an unknown (principal, provider, account).
var ErrNoCredential = errors.New("no such credential")

// KindBedrock is a Bedrock key pair's kind (task PNWW, credvault.KindBedrock).
// Such a row is never a subscription: Credentials leaves it out, so no lease,
// binding, quota read or pool page sees it; BedrockCredentials lists them.
const KindBedrock = "bedrock"

// ---- store: fleet_person_usage.go

// PersonUsageRow is one bucket of one person's usage, every provider summed.
type PersonUsageRow struct {
	Principal string
	Bucket    int64
	Tokens    int64
	Requests  int64
}

// PersonModelUsage is one person's pool usage for one model, by kind.
type PersonModelUsage struct {
	Provider, Model                string
	In, CacheWrite, CacheRead, Out int64
}

// ---- store: fleet_session_binds.go

// SessionBind is one session's account for one provider. Owner is the
// principal the credential row belongs to — the person, or PoolPrincipal for
// a shared-pool account. Rev counts the binding's changes (1 = first pick).
type SessionBind struct {
	WorkerID  string    `json:"worker_id"`
	Provider  string    `json:"provider"`
	Owner     string    `json:"owner"`
	Account   string    `json:"account"`
	SetBy     string    `json:"set_by,omitempty"`
	Rev       int64     `json:"rev"`
	UpdatedAt time.Time `json:"updated_at"`
}

// ErrNoSessionBind is returned when a session has no binding yet.
var ErrNoSessionBind = errors.New("no account binding for this session")

// ---- store: fleet_session_creds.go

// SessionCred is one pass's row.
type SessionCred struct {
	ID          string     `json:"id"`
	PrincipalID string     `json:"principal_id"`
	Tenant      string     `json:"tenant,omitempty"`
	WorkerID    string     `json:"worker_id"`
	WorkerKey   string     `json:"worker_key,omitempty"`
	FleetID     string     `json:"fleet_id,omitempty"`
	Machine     string     `json:"machine"`
	OSUser      string     `json:"os_user,omitempty"`
	EndpointID  string     `json:"endpoint_id"`
	Providers   []string   `json:"providers"`
	IssuedAt    time.Time  `json:"issued_at"`
	ExpiresAt   time.Time  `json:"expires_at"`
	RenewedAt   *time.Time `json:"renewed_at,omitempty"`
	RevokedAt   *time.Time `json:"revoked_at,omitempty"`
	RevokedBy   string     `json:"revoked_by,omitempty"`
	Reason      string     `json:"reason,omitempty"`
}

// ErrNoSessionCred is returned for an unknown pass id.
var ErrNoSessionCred = errors.New("no such session pass")

// ---- store: plans_capacity.go

type PlanCapacityWindow struct {
	Minutes int64   `json:"minutes"`
	Units   float64 `json:"units"`
}

type PlanCapacityProfile struct {
	Plan          string               `json:"plan"`
	Tier          string               `json:"tier"`
	Pool          string               `json:"pool"`
	Unit          string               `json:"unit"`
	Basis         string               `json:"basis"`
	Source        string               `json:"source"`
	Version       string               `json:"version"`
	Confidence    string               `json:"confidence"`
	EffectiveFrom time.Time            `json:"effective_from"`
	EffectiveTo   *time.Time           `json:"effective_to,omitempty"`
	Windows       []PlanCapacityWindow `json:"windows"`
}

type PlanCapacityCatalog struct {
	Mode     string                `json:"mode"` // off, shadow (preview only), active
	Profiles []PlanCapacityProfile `json:"profiles"`
}

type PlanCapacityRevision struct {
	Revision int64               `json:"revision"`
	Catalog  PlanCapacityCatalog `json:"catalog"`
	Actor    string              `json:"actor"`
	At       time.Time           `json:"at"`
}

var capacityName = regexp.MustCompile(`^[a-zA-Z0-9][a-zA-Z0-9._:-]{0,95}$`)
var ErrCapacityConflict = errors.New("capacity catalog changed; reload before saving")

func (c PlanCapacityCatalog) Validate() error {
	if c.Mode != "off" && c.Mode != "shadow" && c.Mode != "active" {
		return errors.New("mode must be off, shadow or active")
	}
	if len(c.Profiles) > 100 {
		return errors.New("at most 100 capacity profiles")
	}
	seen := map[string]bool{}
	for _, p := range c.Profiles {
		key := p.Plan + "\x00" + p.Tier
		if !capacityName.MatchString(p.Plan) || (p.Tier != "" && !capacityName.MatchString(p.Tier)) || seen[key] {
			return errors.New("profiles require unique exact plan/tier names")
		}
		seen[key] = true
		// Only the observed general Codex pool is supported. Adding a model pool
		// needs a request-to-pool resolver, not an administrator guessing its size.
		if p.Pool != "codex" || !capacityName.MatchString(p.Unit) || !CapacityText(p.Basis, 256) || !CapacityText(p.Source, 512) || !capacityName.MatchString(p.Version) {
			return errors.New("profile needs pool codex, unit, basis, source and version")
		}
		if p.Confidence != "verified" && p.Confidence != "provisional" {
			return errors.New("confidence must be verified or provisional")
		}
		if p.EffectiveFrom.IsZero() || (p.EffectiveTo != nil && !p.EffectiveTo.After(p.EffectiveFrom)) {
			return errors.New("effective_from is required; effective_to must be later")
		}
		if len(p.Windows) == 0 || len(p.Windows) > 2 {
			return errors.New("profile needs its actual expected windows")
		}
		windows := map[int64]bool{}
		for _, w := range p.Windows {
			if (w.Minutes != 300 && w.Minutes != 10080) || windows[w.Minutes] {
				return errors.New("expected windows must be unique 300 or 10080 minute windows")
			}
			windows[w.Minutes] = true
			if math.IsNaN(w.Units) || math.IsInf(w.Units, 0) || w.Units < 0.000001 || w.Units > 1e9 {
				return errors.New("capacity units must be finite and between 0.000001 and 1000000000")
			}
		}
	}
	return nil
}

// ---- store: pool_usage.go

// PoolUsage is one request (or, from a login's local proxy, one report of
// several — Requests says how many) on the subscription pool.
type PoolUsage struct {
	Principal  string    `json:"principal"`
	WorkerID   string    `json:"worker_id,omitempty"`
	Account    string    `json:"account,omitempty"`
	Provider   string    `json:"provider"`
	Model      string    `json:"model,omitempty"`
	In         int64     `json:"in"`
	CacheWrite int64     `json:"cache_write"`
	CacheRead  int64     `json:"cache_read"`
	Out        int64     `json:"out"`
	Requests   int64     `json:"requests"`
	At         time.Time `json:"at"`
	Repo       string    `json:"repo,omitempty"`
	Issue      int       `json:"issue,omitempty"`
	// Tenant is a service run's tenant (claude-fleet#4006): the
	// space:ws:<id> its pass was minted for; '' on every person's row.
	Tenant string `json:"tenant,omitempty"`
	// OrgID and PoolID are stamped when the row is written (task PNWW): the
	// person's organization and the pool of the subscription the request
	// rode, as they were then — a later move never re-files an old row.
	// '' on every row written before the columns, and on a service run's.
	OrgID  string `json:"org_id,omitempty"`
	PoolID string `json:"pool_id,omitempty"`
	// Source is where the request was served (task PNWW): SourceSubscription
	// (the pool — every row before the column) or UsageSourceBedrock (the
	// Bedrock fallback). "" written = subscription.
	Source string `json:"source,omitempty"`

	// Read off the scan only (EventUsageSince, claude-fleet#3406): the
	// endpoint and login that reported it, the machine it ran on, and the
	// fleet key its branch names. Never written to pool_usage.
	EndpointID string `json:"-"`
	Login      string `json:"-"`
	Node       string `json:"-"`
	Session    string `json:"-"`
}

// Tokens is what a budget counts: input + cache writes + output.
func (u PoolUsage) Tokens() int64 { return u.In + u.CacheWrite + u.Out }

// SourceUsage is one source's share of the rows since some time.
type SourceUsage struct {
	Source   string `json:"source"`
	Tokens   int64  `json:"tokens"`
	Requests int64  `json:"requests"`
}

// ---- store: svc_usage.go

// SvcUsageRow is one ten-minute bucket of one tenant's metered usage.
type SvcUsageRow struct {
	Tenant     string
	Bucket     int64
	In         int64
	CacheWrite int64
	CacheRead  int64
	Out        int64
	Requests   int64
}

// Tokens is what a budget counts: input + cache writes + output.
func (r SvcUsageRow) Tokens() int64 { return r.In + r.CacheWrite + r.Out }

// ---- store: hub_orgs.go

// OrgUsageRow is one counted row of an organization's pool usage.
type OrgUsageRow struct {
	At     time.Time
	Tokens int64
}

// CapacityText is a catalog text field: trimmed, non-empty, at most max
// bytes, one line.
func CapacityText(v string, max int) bool {
	return strings.TrimSpace(v) == v && len(v) > 0 && len(v) <= max && !strings.ContainsAny(v, "\r\n\x00")
}

// The pool a source sits in when its pool_id is empty: the platform's default
// pool for a shared-pool row, the owner's personal pool for a person's own
// (task PNWW; hub/store's hub_orgs.go makes those pools).
const (
	PoolPlatformDefault = "platform-default"
	PersonalPoolPrefix  = "personal:"
)

// EffectivePoolID is the pool c sits in: its pool_id, else its default.
func EffectivePoolID(c Credential) string {
	if c.PoolID != "" {
		return c.PoolID
	}
	if c.PrincipalID == PoolPrincipal {
		return PoolPlatformDefault
	}
	return PersonalPoolPrefix + c.PrincipalID
}
