package store

import "sync/atomic"

// What a remote credential gateway core is told comes from this store
// (api/cred_push.go CredPushDocs: settings, endpoints and their enrolled
// names, accounts, principals and their identities, organizations and pools,
// cluster pods, spares, entry homes). Every write that can change those
// documents moves CredDocsGen — through settingsChanged, identityChanged or
// credDocsChanged, deferred at the top of the writing function — so the hub
// can push before the write is answered, and a write that lands outside a
// request (a sweeper, a webhook's settle) wakes the pusher at once
// (CredDocsWake). TestCredDocsWritesMoveTheGen holds every store function that
// writes a table CredPushDocs reads to it (docs/dev/CRED-GATEWAY.md §5.8,
// BREAK-IT credgate-push-lag). Embedded nobody reads it.

// CredDocTables are the tables api.CredPushDocs reads: TestCredDocsWritesMoveTheGen
// holds their writers to CredDocsGen, api TestCredDocTablesPinned holds this
// list to what the translation really reads.
var CredDocTables = []string{
	"endpoints", "fleet_accounts", "fleet_cluster_pods", "fleet_principals",
	"fleet_settings", "fleet_trials", "hub_orgs", "hub_pools", "hub_users", "svc_principals",
}

type credDocsState struct {
	gen   atomic.Uint64 // credDocsChanged's own part of CredDocsGen
	other atomic.Uint64 // NonSettingsGen
	wake  chan struct{}
}

// CredDocsGen moves with every write that can change the pushed documents.
func (s *Store) CredDocsGen() uint64 {
	return s.settings.gen.Load() + s.identGen.Load() + s.credDocs.gen.Load()
}

// NonSettingsGen moves with every write CredDocsGen moves for that is not a
// write of fleet settings alone: when it stands still across a request, all
// the request changed of the pushed documents was settings (and a settings
// write can be put back).
func (s *Store) NonSettingsGen() uint64 { return s.credDocs.other.Load() }

// CredDocsWake is signalled (at most one pending) when CredDocsGen moves.
func (s *Store) CredDocsWake() <-chan struct{} { return s.credDocs.wake }

// credDocsChanged moves CredDocsGen for a write settings and identity do not
// cover (organizations, pools, cluster pods, entry homes, principals).
func (s *Store) credDocsChanged() { s.credDocs.gen.Add(1); s.credDocs.other.Add(1); s.credDocsPoke() }

// TouchCredDocs moves CredDocsGen for a write this package does not see.
func (s *Store) TouchCredDocs() { s.credDocsChanged() }

func (s *Store) credDocsPoke() {
	if s.credDocs.wake == nil {
		return
	}
	select {
	case s.credDocs.wake <- struct{}{}:
	default:
	}
}
