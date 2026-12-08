package credgate

import (
	"errors"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/shared/model"
)

// A source's quota readings (§8 #6, P1 ③b): the rows filed under a
// credential's identity are the core's — limit_snapshots says who filed one
// in its `source` column; quota_snapshots tells them apart by profile_id (the
// hub's reader files "hub", a node's report NodeQuotaProfile, a collector its
// own profile). The hub keeps the account view: the copy of a reading under
// the account's UUID and that account's row are the hub's (accounts page).
//
// Moved from hub/api (fleet_hub_quota.go, fleet_node_pool_quota.go,
// fleet_credential_quota.go, fleet_capacity_node.go, fleet_node_pool.go).

// Readings is the readings tables, as the core files and reads them.
// *store.Store satisfies it as is.
type Readings interface {
	InsertLimits(snap *model.LimitsSnapshot) error
	InsertQuota(q model.QuotaSnapshot) error
	LatestQuota(credentialID string) (*model.QuotaSnapshot, error)
}

// Who filed a limits reading (limit_snapshots.source). ReadingByHub is every
// row before the column and every reading the hub injects (a node's
// /v1/node/usage report); ReadingByCore is the core's own read.
const (
	ReadingByHub  = "hub"
	ReadingByCore = "credgate"
)

// FileLimits files a Claude reading under the credential identity it carries
// (snap.AccountUUID), saying who filed it. The caller's snapshot is not
// changed.
func (e embedded) FileLimits(snap *model.LimitsSnapshot, by string) error {
	if e.d.Readings == nil {
		return errors.New("credgate: no readings store")
	}
	row := *snap
	row.Source = by
	return e.d.Readings.InsertLimits(&row)
}

// FileQuota files a Codex reading under the credential identity it carries
// (q.AccountUUID); its profile_id says who filed it.
func (e embedded) FileQuota(q model.QuotaSnapshot) error {
	if e.d.Readings == nil {
		return errors.New("credgate: no readings store")
	}
	return e.d.Readings.InsertQuota(q)
}

// latestQuota is a credential's newest Codex reading (nil = none).
func (e embedded) latestQuota(id string) (*model.QuotaSnapshot, error) {
	if e.d.Readings == nil {
		return nil, nil
	}
	return e.d.Readings.LatestQuota(id)
}

// QuotaRead is when the credential's quota was last read and how it went
// (nil = never).
func (e embedded) QuotaRead(id string) (*CredentialQuotaRead, error) {
	return e.d.Store.CredentialQuotaRead(id)
}

// NoteQuotaRead records one read of the credential's quota ("" = it went).
func (e embedded) NoteQuotaRead(id string, at time.Time, note string) error {
	return e.d.Store.SaveCredentialQuotaRead(id, at, note)
}

// AcceptNodeReading is whether a reading a node's usage report carried for
// a pool account may be filed: the pool holds (provider, account); the
// person on the node has no own source of that name (theirs is not the
// pool's to read, and an unreadable answer files nothing); the pool account
// was leased to this endpoint since `since`; the credential has an identity;
// and the reading is newer than the last one filed. The answer is the
// source and its identity; ok false = file nothing. person "" = none known.
func (e embedded) AcceptNodeReading(endpointID, person, provider, account string, at, since time.Time) (Credential, string, bool) {
	c, err := e.d.Store.Credential(PoolPrincipal, provider, account)
	if err != nil || c == nil {
		return Credential{}, "", false
	}
	if person != "" {
		if own, err := e.d.Store.Credential(person, provider, account); own != nil || (err != nil && !errors.Is(err, ErrNoCredential)) {
			return Credential{}, "", false
		}
	}
	if ok, err := e.d.Store.CredIssuedTo(endpointID, provider, account, since); err != nil || !ok {
		return Credential{}, "", false
	}
	id := e.CredentialID(*c)
	if id == "" {
		return Credential{}, "", false
	}
	if prev, err := e.d.Store.CredentialQuotaRead(id); err != nil || (prev != nil && !at.After(prev.At)) {
		return Credential{}, "", false
	}
	return *c, id, true
}

// CapacityCatalog is the current plan capacity catalog alone (the node's
// capacity read; Capacity adds the history).
func (e embedded) CapacityCatalog() (PlanCapacityRevision, error) {
	return e.d.Store.PlanCapacities()
}
