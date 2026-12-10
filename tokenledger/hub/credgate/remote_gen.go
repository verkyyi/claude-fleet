// Code generated from the Core interface (credgate.go); DO NOT EDIT by hand —
// regenerate when Core changes (TestRemoteImplementsEveryRoute holds the two together).

package credgate

import (
	"context"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/shared/credproxy"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/model"
)

var _ = time.Time{}
var _ credproxy.ResolveRequest
var _ *model.LimitsSnapshot

func (r *Remote) CredentialID(a0 Credential) string {
	var o0 string
	err := r.call(context.Background(), "CredentialID", nil, []any{a0}, []any{&o0})
	r.lost("CredentialID", err)
	return o0
}

func (r *Remote) AccountUUID(a0 Credential) string {
	var o0 string
	err := r.call(context.Background(), "AccountUUID", nil, []any{a0}, []any{&o0})
	r.lost("AccountUUID", err)
	return o0
}

func (r *Remote) PlanMetadata(a0 Credential) (string, string) {
	var o0 string
	var o1 string
	err := r.call(context.Background(), "PlanMetadata", nil, []any{a0}, []any{&o0, &o1})
	r.lost("PlanMetadata", err)
	return o0, o1
}

func (r *Remote) PlanTier(a0 Credential) string {
	var o0 string
	err := r.call(context.Background(), "PlanTier", nil, []any{a0}, []any{&o0})
	r.lost("PlanTier", err)
	return o0
}

func (r *Remote) PlanRegistration(a0 Credential) (string, string) {
	var o0 string
	var o1 string
	err := r.call(context.Background(), "PlanRegistration", nil, []any{a0}, []any{&o0, &o1})
	r.lost("PlanRegistration", err)
	return o0, o1
}

func (r *Remote) BedrockKey(a0 Credential) (BedrockKey, error) {
	var o0 BedrockKey
	err := r.call(context.Background(), "BedrockKey", nil, []any{a0}, []any{&o0})
	return o0, err
}

func (r *Remote) UpstreamPaused(a0 Credential) bool {
	var o0 bool
	err := r.call(context.Background(), "UpstreamPaused", nil, []any{a0}, []any{&o0})
	r.lost("UpstreamPaused", err)
	return o0
}

func (r *Remote) Lease(a0 context.Context, a1 string, a2 string, a3 string) (Access, error) {
	var o0 Access
	err := r.call(a0, "Lease", nil, []any{a1, a2, a3}, []any{&o0})
	return o0, err
}

func (r *Remote) LeaseProbe(a0 context.Context, a1 string, a2 string, a3 string) (Access, error) {
	var o0 Access
	err := r.call(a0, "LeaseProbe", nil, []any{a1, a2, a3}, []any{&o0})
	return o0, err
}

func (r *Remote) Put(a0 string, a1 string, a2 string, a3 Secret) error {
	err := r.call(context.Background(), "Put", nil, []any{a0, a1, a2, a3}, []any{})
	return err
}

func (r *Remote) BindAccountUUID(a0 string, a1 string, a2 string, a3 string) error {
	err := r.call(context.Background(), "BindAccountUUID", nil, []any{a0, a1, a2, a3}, []any{})
	return err
}

func (r *Remote) SetPlan(a0 string, a1 string, a2 string, a3 string, a4 string) error {
	err := r.call(context.Background(), "SetPlan", nil, []any{a0, a1, a2, a3, a4}, []any{})
	return err
}

func (r *Remote) RejectUpstream(a0 string, a1 string, a2 string, a3 string, a4 string, a5 string) (bool, error) {
	var o0 bool
	err := r.call(context.Background(), "RejectUpstream", nil, []any{a0, a1, a2, a3, a4, a5}, []any{&o0})
	return o0, err
}

func (r *Remote) CanRefresh() bool {
	var o0 bool
	err := r.call(context.Background(), "CanRefresh", nil, []any{}, []any{&o0})
	r.lost("CanRefresh", err)
	return o0
}

func (r *Remote) Refresh(a0 context.Context, a1 string, a2 Secret) (Access, Secret, error) {
	var o0 Access
	var o1 Secret
	err := r.call(a0, "Refresh", nil, []any{a1, a2}, []any{&o0, &o1})
	return o0, o1, err
}

func (r *Remote) LoginStart(a0 string, a1 string, a2 string, a3 string, a4 bool) (LoginStarted, error) {
	var o0 LoginStarted
	err := r.call(context.Background(), "LoginStart", nil, []any{a0, a1, a2, a3, a4}, []any{&o0})
	return o0, err
}

func (r *Remote) LoginFinish(a0 context.Context, a1 string, a2 string, a3 string, a4 string) (*Credential, bool, error) {
	var o0 *Credential
	var o1 bool
	err := r.call(a0, "LoginFinish", nil, []any{a1, a2, a3, a4}, []any{&o0, &o1})
	return o0, o1, err
}

func (r *Remote) ImportToken(a0 context.Context, a1 string, a2 string, a3 string, a4 string, a5 bool) (*Credential, bool, error) {
	var o0 *Credential
	var o1 bool
	err := r.call(a0, "ImportToken", nil, []any{a1, a2, a3, a4, a5}, []any{&o0, &o1})
	return o0, o1, err
}

func (r *Remote) PutChecked(a0 context.Context, a1 string, a2 string, a3 string, a4 Secret) error {
	err := r.call(a0, "PutChecked", nil, []any{a1, a2, a3, a4}, []any{})
	return err
}

func (r *Remote) Verdict(a0 Credential, a1 SourcePolicy) (string, string) {
	var o0 string
	var o1 string
	err := r.call(context.Background(), "Verdict", nil, []any{a0, a1}, []any{&o0, &o1})
	r.lost("Verdict", err)
	return o0, o1
}

func (r *Remote) FilterByPolicy(a0 []Credential, a1 SourcePolicy) []Credential {
	var o0 []Credential
	err := r.call(context.Background(), "FilterByPolicy", nil, []any{a0, a1}, []any{&o0})
	r.lost("FilterByPolicy", err)
	return o0
}

func (r *Remote) Dedup(a0 []Credential) []Credential {
	var o0 []Credential
	err := r.call(context.Background(), "Dedup", nil, []any{a0}, []any{&o0})
	r.lost("Dedup", err)
	return o0
}

func (r *Remote) Sources(a0 string, a1 string, a2 string) ([]Credential, error) {
	var o0 []Credential
	err := r.call(context.Background(), "Sources", nil, []any{a0, a1, a2}, []any{&o0})
	return o0, err
}

func (r *Remote) NoSourceWhy(a0 string, a1 string, a2 string) string {
	var o0 string
	err := r.call(context.Background(), "NoSourceWhy", nil, []any{a0, a1, a2}, []any{&o0})
	r.lost("NoSourceWhy", err)
	return o0
}

func (r *Remote) Bind(a0 string, a1 string, a2 string, a3 string, a4 time.Time, a5 ...bool) (SessionBind, error) {
	var o0 SessionBind
	err := r.call(context.Background(), "Bind", nil, []any{a0, a1, a2, a3, a4, a5}, []any{&o0})
	return o0, err
}

func (r *Remote) SvcYield(a0 string, a1 []Credential, a2 time.Time) []Credential {
	var o0 []Credential
	err := r.call(context.Background(), "SvcYield", nil, []any{a0, a1, a2}, []any{&o0})
	r.lost("SvcYield", err)
	return o0
}

func (r *Remote) AtLimit(a0 Credential, a1 time.Time) string {
	var o0 string
	err := r.call(context.Background(), "AtLimit", nil, []any{a0, a1}, []any{&o0})
	r.lost("AtLimit", err)
	return o0
}

func (r *Remote) Peak(a0 Credential, a1 time.Time) float64 {
	var o0 float64
	err := r.call(context.Background(), "Peak", nil, []any{a0, a1}, []any{&o0})
	r.lost("Peak", err)
	return o0
}

func (r *Remote) ByHeadroom(a0 []Credential, a1 time.Time) []Credential {
	var o0 []Credential
	err := r.call(context.Background(), "ByHeadroom", nil, []any{a0, a1}, []any{&o0})
	r.lost("ByHeadroom", err)
	return o0
}

func (r *Remote) CodexQuotaFor(a0 Credential, a1 time.Time) CodexQuotaInput {
	var o0 CodexQuotaInput
	err := r.call(context.Background(), "CodexQuotaFor", nil, []any{a0, a1}, []any{&o0})
	r.lost("CodexQuotaFor", err)
	return o0
}

func (r *Remote) CodexQuota(a0 Credential, a1 time.Time, a2 PlanCapacityCatalog) CodexQuotaInput {
	var o0 CodexQuotaInput
	err := r.call(context.Background(), "CodexQuota", nil, []any{a0, a1, a2}, []any{&o0})
	r.lost("CodexQuota", err)
	return o0
}

func (r *Remote) CodexInputs(a0 []Credential, a1 SessionBind, a2 time.Time, a3 PlanCapacityCatalog) []CodexQuotaInput {
	var o0 []CodexQuotaInput
	err := r.call(context.Background(), "CodexInputs", nil, []any{a0, a1, a2, a3}, []any{&o0})
	r.lost("CodexInputs", err)
	return o0
}

func (r *Remote) CodexSelect(a0 []Credential, a1 SessionBind, a2 time.Time, a3 bool) (Credential, string) {
	var o0 Credential
	var o1 string
	err := r.call(context.Background(), "CodexSelect", nil, []any{a0, a1, a2, a3}, []any{&o0, &o1})
	r.lost("CodexSelect", err)
	return o0, o1
}

func (r *Remote) AffinityChoice(a0 string, a1 string, a2 CodexAffinity, a3 time.Time, a4 bool) (Credential, error) {
	var o0 Credential
	err := r.call(context.Background(), "AffinityChoice", nil, []any{a0, a1, a2, a3, a4}, []any{&o0})
	return o0, err
}

func (r *Remote) AffinityBind(a0 string, a1 string, a2 string, a3 credproxy.CodexRoute, a4 time.Time) (SessionBind, CodexAffinity, error) {
	var o0 SessionBind
	var o1 CodexAffinity
	err := r.call(context.Background(), "AffinityBind", nil, []any{a0, a1, a2, a3, a4}, []any{&o0, &o1})
	return o0, o1, err
}

func (r *Remote) LeaseIdentified(a0 context.Context, a1 string, a2 string, a3 string) (Access, string, error) {
	var o0 Access
	var o1 string
	err := r.call(a0, "LeaseIdentified", nil, []any{a1, a2, a3}, []any{&o0, &o1})
	return o0, o1, err
}

func (r *Remote) Resolve(a0 context.Context, a1 credproxy.ResolveRequest, a2 time.Time) (CredProxyResolve, error) {
	var o0 CredProxyResolve
	err := r.call(a0, "Resolve", nil, []any{a1, a2}, []any{&o0})
	return o0, err
}

func (r *Remote) Rebind(a0 context.Context, a1 RebindRequest, a2 time.Time) (CredProxyRebind, error) {
	var o0 CredProxyRebind
	err := r.call(a0, "Rebind", nil, []any{a1, a2}, []any{&o0})
	return o0, err
}

func (r *Remote) GetBind(a0 string, a1 string, a2 time.Time) (string, []SessionBind, error) {
	var o0 string
	var o1 []SessionBind
	err := r.call(context.Background(), "GetBind", nil, []any{a0, a1, a2}, []any{&o0, &o1})
	return o0, o1, err
}

func (r *Remote) SetBind(a0 string, a1 string, a2 string, a3 string, a4 string, a5 string, a6 time.Time) (SessionBind, error) {
	var o0 SessionBind
	err := r.call(context.Background(), "SetBind", nil, []any{a0, a1, a2, a3, a4, a5, a6}, []any{&o0})
	return o0, err
}

func (r *Remote) SignPass(a0 PassClaims) (string, error) {
	var o0 string
	err := r.call(context.Background(), "SignPass", nil, []any{a0}, []any{&o0})
	if err == nil && o0 == "" {
		// never an empty token in place of a pass: a core that answered with
		// none did not sign it
		err = &Unavailable{Why: "SignPass: the core answered no token"}
	}
	return o0, err
}

func (r *Remote) PassEndpoint(a0 string, a1 time.Time) string {
	var o0 string
	err := r.call(context.Background(), "PassEndpoint", nil, []any{a0, a1}, []any{&o0})
	r.lost("PassEndpoint", err)
	return o0
}

func (r *Remote) MintPass(a0 Claims, a1 MintRequest, a2 time.Time) (PassClaims, string, error) {
	var o0 PassClaims
	var o1 string
	err := r.call(context.Background(), "MintPass", &a0, []any{a1, a2}, []any{&o0, &o1})
	return o0, o1, err
}

func (r *Remote) RenewPass(a0 Claims, a1 string, a2 time.Time) (Renewal, error) {
	var o0 Renewal
	err := r.call(context.Background(), "RenewPass", &a0, []any{a1, a2}, []any{&o0})
	return o0, err
}

func (r *Remote) RevokePass(a0 string, a1 string, a2 string, a3 string, a4 time.Time) (SessionCred, bool, error) {
	var o0 SessionCred
	var o1 bool
	err := r.call(context.Background(), "RevokePass", nil, []any{a0, a1, a2, a3, a4}, []any{&o0, &o1})
	return o0, o1, err
}

func (r *Remote) InspectPass(a0 Claims, a1 InspectRequest, a2 string, a3 time.Time) (map[string]any, bool) {
	var o0 map[string]any
	var o1 bool
	err := r.call(context.Background(), "InspectPass", &a0, []any{a1, a2, a3}, []any{&o0, &o1})
	r.lost("InspectPass", err)
	return o0, o1
}

func (r *Remote) Passes(a0 bool, a1 time.Time, a2 int) ([]SessionCred, error) {
	var o0 []SessionCred
	err := r.call(context.Background(), "Passes", nil, []any{a0, a1, a2}, []any{&o0})
	return o0, err
}

func (r *Remote) PassesSignedBefore(a0 time.Time, a1 time.Time) (int, error) {
	var o0 int
	err := r.call(context.Background(), "PassesSignedBefore", nil, []any{a0, a1}, []any{&o0})
	return o0, err
}

func (r *Remote) Preflight(a0 Claims, a1 string) (string, string, int) {
	var o0 string
	var o1 string
	var o2 int
	err := r.call(context.Background(), "Preflight", &a0, []any{a1}, []any{&o0, &o1, &o2})
	r.lost("Preflight", err)
	return o0, o1, o2
}

func (r *Remote) ListSources(a0 string) ([]Credential, error) {
	var o0 []Credential
	err := r.call(context.Background(), "ListSources", nil, []any{a0}, []any{&o0})
	return o0, err
}

func (r *Remote) Source(a0 string, a1 string, a2 string) (*Credential, error) {
	var o0 *Credential
	err := r.call(context.Background(), "Source", nil, []any{a0, a1, a2}, []any{&o0})
	return o0, err
}

func (r *Remote) BedrockSources() ([]Credential, error) {
	var o0 []Credential
	err := r.call(context.Background(), "BedrockSources", nil, []any{}, []any{&o0})
	return o0, err
}

func (r *Remote) DeleteSource(a0 string, a1 string, a2 string) error {
	err := r.call(context.Background(), "DeleteSource", nil, []any{a0, a1, a2}, []any{})
	return err
}

func (r *Remote) SetSourceClass(a0 string, a1 string, a2 string, a3 string, a4 time.Time) error {
	err := r.call(context.Background(), "SetSourceClass", nil, []any{a0, a1, a2, a3, a4}, []any{})
	return err
}

func (r *Remote) Revoked(a0 string, a1 string) (*CredRevocation, error) {
	var o0 *CredRevocation
	err := r.call(context.Background(), "Revoked", nil, []any{a0, a1}, []any{&o0})
	return o0, err
}

func (r *Remote) Revocations() ([]CredRevocation, error) {
	var o0 []CredRevocation
	err := r.call(context.Background(), "Revocations", nil, []any{}, []any{&o0})
	return o0, err
}

func (r *Remote) Revoke(a0 string, a1 string, a2 string, a3 time.Time) error {
	err := r.call(context.Background(), "Revoke", nil, []any{a0, a1, a2, a3}, []any{})
	return err
}

func (r *Remote) Unrevoke(a0 string, a1 string) (bool, error) {
	var o0 bool
	err := r.call(context.Background(), "Unrevoke", nil, []any{a0, a1}, []any{&o0})
	return o0, err
}

func (r *Remote) Audit(a0 CredAudit) error {
	err := r.call(context.Background(), "Audit", nil, []any{a0}, []any{})
	return err
}

func (r *Remote) AuditLog(a0 string, a1 int) ([]CredAudit, error) {
	var o0 []CredAudit
	err := r.call(context.Background(), "AuditLog", nil, []any{a0, a1}, []any{&o0})
	return o0, err
}

func (r *Remote) LeaseForMachine(a0 context.Context, a1 Claims, a2 []UpstreamRejected) (MachineLease, error) {
	var o0 MachineLease
	err := r.call(a0, "LeaseForMachine", &a1, []any{a2}, []any{&o0})
	return o0, err
}

func (r *Remote) EvalBudgets(a0 []BudgetDoc, a1 time.Time) ([]BudgetEval, error) {
	var o0 []BudgetEval
	err := r.call(context.Background(), "EvalBudgets", nil, []any{a0, a1}, []any{&o0})
	return o0, err
}

func (r *Remote) PersonUsage(a0 string, a1 time.Time) ([]PersonUsageRow, error) {
	var o0 []PersonUsageRow
	err := r.call(context.Background(), "PersonUsage", nil, []any{a0, a1}, []any{&o0})
	return o0, err
}

func (r *Remote) PricedUsage(a0 string, a1 time.Time) ([]PersonModelUsage, error) {
	var o0 []PersonModelUsage
	err := r.call(context.Background(), "PricedUsage", nil, []any{a0, a1}, []any{&o0})
	return o0, err
}

func (r *Remote) SvcUsage(a0 string, a1 string, a2 time.Time, a3 time.Time) ([]SvcUsageRow, error) {
	var o0 []SvcUsageRow
	err := r.call(context.Background(), "SvcUsage", nil, []any{a0, a1, a2, a3}, []any{&o0})
	return o0, err
}

func (r *Remote) RecordUsage(a0 PoolUsage) error {
	err := r.call(context.Background(), "RecordUsage", nil, []any{a0}, []any{})
	return err
}

func (r *Remote) RecordAggregate(a0 string, a1 string, a2 int64, a3 int64, a4 time.Time) error {
	err := r.call(context.Background(), "RecordAggregate", nil, []any{a0, a1, a2, a3, a4}, []any{})
	return err
}

func (r *Remote) FileLimits(a0 *model.LimitsSnapshot, a1 string) error {
	err := r.call(context.Background(), "FileLimits", nil, []any{a0, a1}, []any{})
	return err
}

func (r *Remote) FileQuota(a0 model.QuotaSnapshot) error {
	err := r.call(context.Background(), "FileQuota", nil, []any{a0}, []any{})
	return err
}

func (r *Remote) QuotaRead(a0 string) (*CredentialQuotaRead, error) {
	var o0 *CredentialQuotaRead
	err := r.call(context.Background(), "QuotaRead", nil, []any{a0}, []any{&o0})
	return o0, err
}

func (r *Remote) NoteQuotaRead(a0 string, a1 time.Time, a2 string) error {
	err := r.call(context.Background(), "NoteQuotaRead", nil, []any{a0, a1, a2}, []any{})
	return err
}

func (r *Remote) AcceptNodeReading(a0 string, a1 string, a2 string, a3 string, a4 time.Time, a5 time.Time) (Credential, string, bool) {
	var o0 Credential
	var o1 string
	var o2 bool
	err := r.call(context.Background(), "AcceptNodeReading", nil, []any{a0, a1, a2, a3, a4, a5}, []any{&o0, &o1, &o2})
	r.lost("AcceptNodeReading", err)
	return o0, o1, o2
}

func (r *Remote) CapacityCatalog() (PlanCapacityRevision, error) {
	var o0 PlanCapacityRevision
	err := r.call(context.Background(), "CapacityCatalog", nil, []any{}, []any{&o0})
	return o0, err
}

func (r *Remote) MarkReauth(a0 string, a1 string, a2 string, a3 string, a4 string, a5 string, a6 time.Time) (bool, error) {
	var o0 bool
	err := r.call(context.Background(), "MarkReauth", nil, []any{a0, a1, a2, a3, a4, a5, a6}, []any{&o0})
	return o0, err
}

func (r *Remote) LiftReauth(a0 string, a1 string, a2 string, a3 string, a4 string, a5 time.Time) bool {
	var o0 bool
	err := r.call(context.Background(), "LiftReauth", nil, []any{a0, a1, a2, a3, a4, a5}, []any{&o0})
	r.lost("LiftReauth", err)
	return o0
}

func (r *Remote) SpendLoginState(a0 string, a1 time.Time, a2 time.Time) (bool, error) {
	var o0 bool
	err := r.call(context.Background(), "SpendLoginState", nil, []any{a0, a1, a2}, []any{&o0})
	return o0, err
}

func (r *Remote) MintRelayPass2(a0 string, a1 string, a2 string, a3 time.Time) (string, string, time.Time, error) {
	var o0 string
	var o1 string
	var o2 time.Time
	err := r.call(context.Background(), "MintRelayPass2", nil, []any{a0, a1, a2, a3}, []any{&o0, &o1, &o2})
	return o0, o1, o2, err
}

func (r *Remote) BedrockFallback(a0 BedrockCaller, a1 *PassClaims, a2 string, a3 time.Time) (credproxy.Fallback, error) {
	var o0 credproxy.Fallback
	err := r.call(context.Background(), "BedrockFallback", nil, []any{a0, a1, a2, a3}, []any{&o0})
	return o0, err
}

func (r *Remote) BedrockSpendUSD(a0 time.Time) (float64, error) {
	var o0 float64
	err := r.call(context.Background(), "BedrockSpendUSD", nil, []any{a0}, []any{&o0})
	return o0, err
}

func (r *Remote) Capacity() (PlanCapacityRevision, []PlanCapacityRevision, error) {
	var o0 PlanCapacityRevision
	var o1 []PlanCapacityRevision
	err := r.call(context.Background(), "Capacity", nil, []any{}, []any{&o0, &o1})
	return o0, o1, err
}

func (r *Remote) SetCapacity(a0 PlanCapacityCatalog, a1 int64, a2 string, a3 time.Time) (PlanCapacityRevision, error) {
	var o0 PlanCapacityRevision
	err := r.call(context.Background(), "SetCapacity", nil, []any{a0, a1, a2, a3}, []any{&o0})
	return o0, err
}

func (r *Remote) CodexPreview(a0 string, a1 bool, a2 time.Time) (map[string]any, error) {
	var o0 map[string]any
	err := r.call(context.Background(), "CodexPreview", nil, []any{a0, a1, a2}, []any{&o0})
	return o0, err
}

func (r *Remote) UsageFor(a0 string, a1 time.Time, a2 time.Time) ([]PoolUsage, error) {
	var o0 []PoolUsage
	err := r.call(context.Background(), "UsageFor", nil, []any{a0, a1, a2}, []any{&o0})
	return o0, err
}

func (r *Remote) UsageBySource(a0 time.Time) ([]SourceUsage, error) {
	var o0 []SourceUsage
	err := r.call(context.Background(), "UsageBySource", nil, []any{a0}, []any{&o0})
	return o0, err
}

func (r *Remote) UsageByWorker(a0 time.Time) (map[string]int64, error) {
	var o0 map[string]int64
	err := r.call(context.Background(), "UsageByWorker", nil, []any{a0}, []any{&o0})
	return o0, err
}

func (r *Remote) UsageLastAt(a0 string, a1 time.Time) (time.Time, error) {
	var o0 time.Time
	err := r.call(context.Background(), "UsageLastAt", nil, []any{a0, a1}, []any{&o0})
	return o0, err
}

func (r *Remote) SessionBinds(a0 string) ([]SessionBind, error) {
	var o0 []SessionBind
	err := r.call(context.Background(), "SessionBinds", nil, []any{a0}, []any{&o0})
	return o0, err
}

func (r *Remote) LiveEndpointPasses(a0 string, a1 time.Time, a2 time.Time) (int, error) {
	var o0 int
	err := r.call(context.Background(), "LiveEndpointPasses", nil, []any{a0, a1, a2}, []any{&o0})
	return o0, err
}
