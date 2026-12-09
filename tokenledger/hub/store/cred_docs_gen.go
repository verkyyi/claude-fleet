package store

import (
	"database/sql"
	"errors"
	"sync/atomic"
	"time"
)

// What a remote credential gateway core is told comes from this store
// (api/cred_push.go CredPushDocs: settings, endpoints and their enrolled
// names, accounts, principals and their identities, organizations and pools,
// cluster pods, spares, entry homes). Every write that can change those
// documents wakes the hub's pusher — settingsChanged, identityChanged or
// credDocsChanged, deferred at the top of the writing function — so a remote
// core hears of it in milliseconds instead of at the next reconcile
// (CredDocsWake). The wake is in memory only: no write here touches the
// database, and embedded nobody listens (docs/dev/CRED-GATEWAY.md §5.8, BREAK-IT
// credgate-push-lag). TestCredDocsWritesWakeThePusher holds every store function
// that writes a table CredPushDocs reads to it.
//
// The version a document is pushed at is the database's, not a clock's:
// credgate_push_seq (CredDocsSeq), a table only a remote hub's pusher creates
// and moves — so a replica whose view is behind can never push over a newer
// one (api pushPass).

// CredDocTables are the tables api.CredPushDocs reads: TestCredDocsWritesWakeThePusher
// holds their writers to the wake, api TestCredDocTablesPinned holds this list
// to what the translation really reads.
var CredDocTables = []string{
	"endpoints", "fleet_accounts", "fleet_cluster_pods", "fleet_principals",
	"fleet_settings", "fleet_trials", "hub_orgs", "hub_pools", "hub_users", "svc_principals",
}

type credDocsState struct {
	gen  atomic.Uint64 // credDocsChanged's own part of CredDocsGen
	wake chan struct{}
}

// CredDocsGen moves with every write on this replica that can change the
// pushed documents (in memory; another replica's writes move its own).
func (s *Store) CredDocsGen() uint64 {
	return s.settings.gen.Load() + s.identGen.Load() + s.credDocs.gen.Load()
}

// CredDocsWake is signalled (at most one pending) when CredDocsGen moves.
func (s *Store) CredDocsWake() <-chan struct{} { return s.credDocs.wake }

// credDocsChanged moves CredDocsGen for a write settings and identity do not
// cover (organizations, pools, cluster pods, trials, principals, endpoints'
// enrollment). It never moves IdentityGen.
func (s *Store) credDocsChanged() { s.credDocs.gen.Add(1); s.credDocsPoke() }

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

// FreshSettings makes the next FleetSettings on this replica read the table,
// not the cache (the pusher's translation, api pushPass): nothing older than
// this call is served afterwards. It is not a write — CredDocsGen stays.
func (s *Store) FreshSettings() {
	c := &s.settings
	c.drop.Add(1)
	c.mu.Lock()
	c.m = nil
	c.mu.Unlock()
}

// ---- credgate_push_seq: the pushed documents' version (remote only)

// EnsureCredDocsSeq creates credgate_push_seq when it is not there, starting
// above every wall-clock version an older hub pushed (now's microseconds).
// Only a remote hub calls it: an embedded hub's database never has the table.
func (s *Store) EnsureCredDocsSeq(now time.Time) error {
	if _, err := s.write.Exec(`CREATE TABLE IF NOT EXISTS credgate_push_seq (id INTEGER PRIMARY KEY, seq BIGINT NOT NULL)`); err != nil {
		return err
	}
	_, err := s.write.Exec(s.d.insertIgnore(`INSERT OR IGNORE INTO credgate_push_seq (id, seq) VALUES (1, ?)`), now.UnixMicro())
	return err
}

// CredDocsSeq is the documents' version now: the same on every replica for
// the same database, moved only by BumpCredDocsSeq.
func (s *Store) CredDocsSeq() (int64, error) {
	var v int64
	err := s.write.QueryRow(`SELECT seq FROM credgate_push_seq WHERE id = 1`).Scan(&v)
	if errors.Is(err, sql.ErrNoRows) {
		return 0, errors.New("credgate_push_seq is empty (EnsureCredDocsSeq)")
	}
	return v, err
}

// BumpCredDocsSeq moves the version past the one it holds and at least to
// atLeast, and returns it: a pusher calls it after a write on its replica
// (before it reads what the write changed) and when the core holds a version
// as high as its own (before it reads again).
func (s *Store) BumpCredDocsSeq(atLeast int64) (int64, error) {
	var v int64
	err := s.write.QueryRow(`UPDATE credgate_push_seq SET seq = CASE WHEN seq + 1 > ? THEN seq + 1 ELSE ? END
		WHERE id = 1 RETURNING seq`, atLeast, atLeast).Scan(&v)
	if errors.Is(err, sql.ErrNoRows) {
		return 0, errors.New("credgate_push_seq is empty (EnsureCredDocsSeq)")
	}
	return v, err
}

// AnotherReplica opens this store's database again, with connections of its
// own — what a second hub replica holds (the multi-replica tests of the
// pusher, api TestCredPushTwoReplicas).
func (s *Store) AnotherReplica() (*Store, error) {
	return openStoreApplied(s.d, s.src, s.d.String(), true)
}
