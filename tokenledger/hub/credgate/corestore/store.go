// Package corestore is the credential gateway core's storage contract
// (docs/dev/CRED-GATEWAY.md, P1 ②): the Store interface — every read and
// write of the tables the core owns (§1.4) — and the row types it speaks.
//
// It is a leaf: it imports nothing of the hub. That is what lets the vault
// (hub/credvault) hold a Store without importing hub/store, and lets
// hub/credgate, which imports the vault, name the same interface
// (credgate.Store is an alias of this one). *store.Store satisfies it as is;
// credgate.StoreOf hands one over unchanged — no data moves in this step.
package corestore

import "time"

// Store is everything the core reads and writes in its own tables. The
// methods are hub/store's, signature for signature (the guard's
// coreStoreFiles in hub/api/cred_core_guard_test.go is the list, minus the
// methods there that read a hub table — see CRED-GATEWAY.md §7 ②), plus the
// core-table methods that live in a mixed store file (pool membership, an
// organization's usage) and the core's own tables for a remote instance
// (credgate_*).
type Store interface {
	// fleet_credentials — the sources and their sealed secrets.
	Credential(principalID, provider, account string) (*Credential, error)
	Credentials(principalID string) ([]Credential, error)
	BedrockCredentials() ([]Credential, error)
	PutCredential(principalID, provider, account string, secret []byte, kind string, secretExpires *time.Time, at time.Time) error
	RewriteSecret(principalID, provider, account string, version int64, secret []byte, at time.Time) error
	DeleteCredential(principalID, provider, account string) error
	SaveRefresh(principalID, provider, account string, version int64, secret, access []byte, expires *time.Time, at time.Time) error
	NoteRefreshError(principalID, provider, account, detail string, at time.Time) error
	DropAccess(principalID, provider, account string, version int64, at time.Time) error
	SetCredentialSource(principalID, provider, account, class string, at time.Time) error
	MarkReauthRequired(principalID, provider, account, detail string, dropAccess bool, at time.Time) error
	ClearReauthRequired(principalID, provider, account string, at time.Time) (cleared bool, err error)
	SetCredentialPool(principalID, provider, account, id string) error
	PoolCredentials(id string) (int, error)

	// fleet_cred_audit
	AddCredAudit(a CredAudit) error
	CredIssuedTo(endpointID, provider, account string, since time.Time) (bool, error)
	CredAuditLog(principalID string, limit int) ([]CredAudit, error)

	// fleet_cred_revocations
	Revoke(hostname, principalID, reason string, at time.Time) error
	Unrevoke(hostname, principalID string) (bool, error)
	Revocations() ([]CredRevocation, error)
	RevokedFor(hostname, principalID string) (*CredRevocation, error)

	// fleet_pool_login_used
	SpendPoolLogin(nonce string, expires, now time.Time) (bool, error)

	// fleet_cred_key — the KMS-wrapped data key.
	VaultKey() (*VaultKey, error)
	RewrapVaultKey(kmsKeyID, wrapped string, at time.Time) error
	InstallVaultKey(k VaultKey, reseal func(c Credential) (secret, access []byte, err error)) (int, error)

	// fleet_credential_quota
	SaveCredentialQuotaRead(id string, at time.Time, note string) error
	CredentialQuotaRead(id string) (*CredentialQuotaRead, error)

	// fleet_codex_affinity
	RecordCodexAffinity(worker string, refs []string, a CodexAffinity, now time.Time) error
	CodexAffinityFor(worker string, refs []string, now time.Time) (CodexAffinity, error)
	// CodexAffinityRecorded is the one account the RECORDED refs among refs
	// name and how many of refs were recorded: an unrecorded ref is counted,
	// never refused (expired, ambiguous and mixed still are).
	CodexAffinityRecorded(worker string, refs []string, now time.Time) (CodexAffinity, int, error)
	// CodexWorkerOrigin is the one account every live recorded ref of worker
	// names: ErrUnknownReference when it has none, ErrMixedAccounts when
	// they name two, ErrAmbiguousReference when one is ambiguous.
	CodexWorkerOrigin(worker string, now time.Time) (CodexAffinity, error)

	// fleet_session_creds — the pass register.
	AddSessionCred(c SessionCred) error
	SessionCredByID(id string) (SessionCred, error)
	SessionCreds(activeOnly bool, now time.Time, limit int) ([]SessionCred, error)
	RenewSessionCred(id string, exp, at, lapsedSince time.Time) (bool, error)
	SessionCredsSignedBefore(t, renewableSince time.Time) (int, error)
	RevokeSessionCred(id, by, reason string, at time.Time) (bool, error)
	RevokeEndpointSessionCreds(endpointID, by, reason string, at time.Time) (int, error)
	LiveEndpointSessionCreds(endpointID string, cutoff, now time.Time) (int, error)
	SessionCredsForWorker(workerID string, now time.Time) ([]SessionCred, error)

	// fleet_session_binds
	SessionBindFor(workerID, provider string) (SessionBind, error)
	PickSessionBind(b SessionBind, at time.Time) (SessionBind, error)
	SetSessionBind(b SessionBind, at time.Time) (SessionBind, error)
	SessionBinds(workerID string) ([]SessionBind, error)
	CompareSessionBind(b SessionBind, revision int64, at time.Time) (SessionBind, error)
	CodexLiveBindLoads(exclude string, now time.Time) (map[string]int, error)

	// subscription_capacity_head · subscription_capacity_revisions
	PlanCapacities() (PlanCapacityRevision, error)
	SetPlanCapacities(c PlanCapacityCatalog, expected int64, actor string, at time.Time) (PlanCapacityRevision, error)
	PlanCapacityHistory() ([]PlanCapacityRevision, error)

	// pool_usage — the ledger (and fleet_person_usage, no longer written).
	AddPoolUsage(u PoolUsage) error
	AddPersonUsage(principal, provider string, tokens, requests int64, at time.Time) error
	PoolUsageFor(principal string, since, until time.Time) ([]PoolUsage, error)
	PoolUsageFirst() (first time.Time, ok bool, err error)
	PoolUsageLastAt(principal string, since time.Time) (time.Time, error)
	PoolUsageByWorker(since time.Time) (map[string]int64, error)
	PoolUsageBySource(since time.Time) ([]SourceUsage, error)
	PersonUsageSince(principal string, since time.Time) ([]PersonUsageRow, error)
	PersonModelUsageSince(principal string, since time.Time) ([]PersonModelUsage, error)
	SourceModelUsageSince(source string, since time.Time) ([]PersonModelUsage, error)
	SvcUsageSince(principal, tenant string, since, until time.Time) ([]SvcUsageRow, error)
	OrgUsageSince(org string, since time.Time) ([]OrgUsageRow, error)

	// The core's own tables (credgate_*). Only a remote core reads them; an
	// embedded one creates them and leaves them empty (CRED-GATEWAY.md §7 ②).
	CallerStore
}
