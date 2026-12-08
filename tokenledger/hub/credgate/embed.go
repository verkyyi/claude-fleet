package credgate

import (
	"context"
	"crypto/ed25519"
	"fmt"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credvault"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/model"
)

// Deps is everything the in-process core reads (P1 ③a): the vault, the
// core's own store, its policy and budget sources, its process memory, the
// pass keys — and Hub, the few facts that are still the hub's to answer.
//
// The core's logic reads nothing else: not hub/store, not the settings cache
// beyond Policies, not a node connection. What it asks Hub is exactly what a
// remote core (③c) is told by a claim or a pushed document instead (each
// method of Hub names its replacement).
type Deps struct {
	Vault    *credvault.Vault
	Store    Store
	Policies PolicySource
	Budgets  BudgetSource
	Hub      Hub
	// Readings is the readings tables (§8 #6): the core files and reads a
	// source's quota readings under its credential identity. Nil = none
	// filed, none read.
	Readings Readings

	// Limits is the 429 memory (§8 #5: per process embedded); Passes the
	// verified passes' cache. Both outlive one call — the host keeps them and
	// hands the same pointers to every Embed. Nil = a memory for this call only.
	Limits *LimitMemo
	Passes *PassCache

	// The pass keys: fcp-h1's HMAC key (and the one a rotation retires),
	// fcp-h2's Ed25519 key (and the retiring public half). No SessionKey =
	// passes are off (every pass method answers as session_cred_off did).
	SessionKey     []byte
	SessionKeyPrev []byte
	SignKey        ed25519.PrivateKey
	SignPubPrev    ed25519.PublicKey
}

// Hub is what the embedded core still asks its host, in-process: only what a
// claim cannot carry yet. Each answer is a fact the hub owns
// (docs/dev/CRED-GATEWAY.md §1, §3.2); a remote core (③c) gets it from a
// claim, a pushed document or an event instead — named on each method.
// Nothing here hands the core a hub table. ③b removed LatestQuota (the core
// reads its own readings, Deps.Readings).
type Hub interface {
	// SourcePolicy is the allowance for a session on endpointID ("" = no
	// endpoint) for principal. ③c: composed from the pushed "m:<machine>" /
	// "p:<pid>" / "mode" documents the claims' Policies name.
	SourcePolicy(endpointID, principal string) (SourcePolicy, error)
	// MachineDenied is why the machine's policy leaves principal out ("" =
	// allowed). ③c: part of the pushed "m:<machine>" document.
	MachineDenied(endpointID, machine, principal string) (string, error)
	// SvcStandingRevoked is why a service's standing pass no longer holds
	// (its token, its service) — "" = it holds. ③c: the service is the
	// core's own caller, and its key's validity the core's own fact (§6.2).
	SvcStandingRevoked(row SessionCred, now time.Time) (string, error)
	// PrincipalForLease is the person a login on endpointID is now. ③c: the
	// claims' sub.
	PrincipalForLease(endpointID, machine, osUser string, now time.Time) (string, error)
	// BudgetVerdict is whether a pass's person / organization / service is
	// over budget, with its refusal code and line. ③b moved the evaluation
	// into the core (EvalBudgets over the hub's translated documents); the
	// hub still composes the words and the plan allowance. ③c: the core
	// evaluates the pushed documents the claims' Budgets name, the words
	// carried by the documents (§4).
	BudgetVerdict(c *PassClaims) (over bool, code, msg string)
	// LimitsSnapshot is a Claude source's latest reading as the hub shows it:
	// the freshest of the hub's own read and every node's report, merged by
	// the hub's limits view. It stays the hub's while a node's /v1/node/usage
	// report is hub-injected (§5.5). ③c: the core reads its own rows
	// (Readings, source 'credgate') and a remote core is pushed the node's.
	LimitsSnapshot(c Credential) *model.LimitsSnapshot
	// NotePoolResolve: a request is about to go out on the pool for
	// principal (the silent-ledger watch's half). ③c: an event (§2.11).
	NotePoolResolve(principal string, now time.Time)
	// AuditWorker writes one fleet audit row. ③c: an event (§2.11).
	AuditWorker(actor, workerID, workerKey, action, fleetID, detail string, now time.Time)
}

// Embed is the in-process core over the vault alone: the ① seam's
// constructor. Methods that need more than the vault (P1 ③a's) need
// EmbedWith.
func Embed(v *credvault.Vault) Core { return EmbedWith(Deps{Vault: v}) }

// EmbedWith is the in-process core. A nil vault is a core that is off,
// exactly as a nil Server.Vault was.
func EmbedWith(d Deps) Core {
	if d.Limits == nil {
		d.Limits = &LimitMemo{}
	}
	if d.Passes == nil {
		d.Passes = &PassCache{}
	}
	return embedded{v: d.Vault, d: d}
}

type embedded struct {
	v *credvault.Vault
	d Deps
}

// Refusal is a core's «no» with the status, code and line a route answers —
// the same as the hub route answered before the move. Anything else a core
// method returns is «could not answer» (500 with its text).
type Refusal struct {
	Status  int
	Code    string
	Message string
}

func (r *Refusal) Error() string { return fmt.Sprintf("%d %s: %s", r.Status, r.Code, r.Message) }

func refuse(status int, code, msg string) error {
	return &Refusal{Status: status, Code: code, Message: msg}
}

func (e embedded) On() bool           { return e.v != nil }
func (e embedded) Locked() *LockState { return e.v.Locked() }

func (e embedded) CredentialID(c Credential) string { return e.v.CredentialID(c) }
func (e embedded) AccountUUID(c Credential) string  { return e.v.AccountUUID(c) }
func (e embedded) PlanMetadata(c Credential) (string, string) {
	return e.v.PlanMetadata(c)
}
func (e embedded) PlanTier(c Credential) string { return e.v.PlanTier(c) }
func (e embedded) PlanRegistration(c Credential) (string, string) {
	return e.v.PlanRegistration(c)
}
func (e embedded) BedrockKey(c Credential) (BedrockKey, error) { return e.v.BedrockKey(c) }
func (e embedded) UpstreamPaused(c Credential) bool            { return e.v.UpstreamPaused(c) }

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
	validate func() (Secret, Access, error)) (*Credential, bool, error) {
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
