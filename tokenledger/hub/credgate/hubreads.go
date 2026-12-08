package credgate

import "time"

// The hub's own reads of the core's tables (④, CRED-GATEWAY.md §7 ④ «守卫
// (b) 组»): what hub/api read straight from the core's store until now. Each
// is the very store method the hub called — the same query, in the same
// place, no transaction of its own — so embedded nothing changes; remote the
// hub reads the core's rows instead of its own copy.

// UsageFor is a person's ledger rows from since (until zero = no end).
func (e embedded) UsageFor(principal string, since, until time.Time) ([]PoolUsage, error) {
	return e.d.Store.PoolUsageFor(principal, since, until)
}

// UsageBySource is the ledger since, split by source.
func (e embedded) UsageBySource(since time.Time) ([]SourceUsage, error) {
	return e.d.Store.PoolUsageBySource(since)
}

// UsageByWorker is each session's tokens since.
func (e embedded) UsageByWorker(since time.Time) (map[string]int64, error) {
	return e.d.Store.PoolUsageByWorker(since)
}

// UsageLastAt is a person's last ledger row since (zero = none).
func (e embedded) UsageLastAt(principal string, since time.Time) (time.Time, error) {
	return e.d.Store.PoolUsageLastAt(principal, since)
}

// SessionBinds is a session's bindings.
func (e embedded) SessionBinds(workerID string) ([]SessionBind, error) {
	return e.d.Store.SessionBinds(workerID)
}

// LiveEndpointPasses counts an endpoint's passes issued before cutoff that
// are neither revoked nor expired at now.
func (e embedded) LiveEndpointPasses(endpointID string, cutoff, now time.Time) (int, error) {
	return e.d.Store.LiveEndpointSessionCreds(endpointID, cutoff, now)
}

// RevokeEndpointPasses revokes every live pass an endpoint holds.
func (e embedded) RevokeEndpointPasses(endpointID, by, reason string, now time.Time) (int, error) {
	return e.d.Store.RevokeEndpointSessionCreds(endpointID, by, reason, now)
}
