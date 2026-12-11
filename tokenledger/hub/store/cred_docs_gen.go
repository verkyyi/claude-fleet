package store

import (
	"context"
	"database/sql"
	"errors"
	"log"
	"sync/atomic"
	"time"
)

// What a remote credential gateway core is told comes from this store
// (api/cred_push.go CredPushDocs: settings, endpoints and their enrolled
// names, accounts, principals and their identities, organizations and pools,
// cluster pods, spares, entry homes). Every write that can change those
// documents calls credDocsChanged — directly, through identityChanged, or
// for one setting through settingWritten, which skips the keys no document
// reads (SetCredDocsQuiet: an events cursor is not a document) — deferred at
// the top of the writing function, so it runs right after the write committed.
// TestCredDocsWritesWakeThePusher holds every store function that writes a
// table CredPushDocs reads to it.
//
// credDocsChanged does two things. In memory it moves CredDocsGen and wakes
// the hub's pusher (CredDocsWake). On a remote hub only (SetCredDocsRemote) it
// also moves the documents' version in the database, credgate_push_seq — the
// same counter on every replica — so a replica whose pusher is stuck, backing
// off or gone still moves it, and another replica's call that issues or leases
// sees that its documents may be behind (api credDocsEnsure). Embedded the
// flag is never set: no table, no database write (docs/dev/CRED-GATEWAY.md
// §5.8, BREAK-IT credgate-push-lag / credgate-push-replicas).

// CredDocTables are the tables api.CredPushDocs reads: TestCredDocsWritesWakeThePusher
// holds their writers to the wake, api TestCredDocTablesPinned holds this list
// to what the translation really reads.
var CredDocTables = []string{
	"endpoints", "fleet_accounts", "fleet_cluster_pods", "fleet_principals",
	"fleet_settings", "fleet_trials", "hub_orgs", "hub_pools", "hub_users", "svc_principals",
}

type credDocsState struct {
	gen    atomic.Uint64 // CredDocsGen
	wake   chan struct{}
	remote atomic.Bool                       // SetCredDocsRemote: writes move credgate_push_seq
	quiet  atomic.Pointer[func(string) bool] // SetCredDocsQuiet
}

// CredDocsGen moves with every write on this replica that can change the
// pushed documents (in memory; another replica's writes move its own).
func (s *Store) CredDocsGen() uint64 { return s.credDocs.gen.Load() }

// CredDocsWake is signalled (at most one pending) when CredDocsGen moves.
func (s *Store) CredDocsWake() <-chan struct{} { return s.credDocs.wake }

// SetCredDocsRemote makes every document write move credgate_push_seq right
// after it commits (a remote hub, once the table exists: EnsureCredDocsSeq).
func (s *Store) SetCredDocsRemote() { s.credDocs.remote.Store(true) }

// SetCredDocsQuiet names the settings no pushed document reads (the api's
// cursors and bookkeeping): writing one wakes nobody and moves no version.
func (s *Store) SetCredDocsQuiet(quiet func(key string) bool) { s.credDocs.quiet.Store(&quiet) }

// credDocsChanged: a write that can change the pushed documents committed.
// It never moves IdentityGen.
func (s *Store) credDocsChanged() {
	s.credDocs.gen.Add(1)
	if s.credDocs.remote.Load() {
		if _, err := s.write.Exec(`UPDATE credgate_push_seq SET seq = seq + 1 WHERE id = 1`); err != nil {
			log.Printf("store: credgate_push_seq: %v", err) // the pusher's next pass still carries the write
		}
	}
	s.credDocsPoke()
}

// settingWritten is credDocsChanged for one setting, unless no document reads it.
func (s *Store) settingWritten(key string) {
	if q := s.credDocs.quiet.Load(); q != nil && (*q)(key) {
		return
	}
	s.credDocsChanged()
}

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

// FleetSettingsNow reads fleet_settings from the database, past this
// replica's cache and without touching it (a remote hub's translation of the
// pushed documents: api credDocsFor / pushPass). Embedded nothing calls it.
func (s *Store) FleetSettingsNow() (map[string]string, error) { return s.readFleetSettings() }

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
// the same database, moved by every document write on a remote hub
// (credDocsChanged) and by BumpCredDocsSeq.
func (s *Store) CredDocsSeq() (int64, error) {
	return s.CredDocsSeqCtx(context.Background())
}

// CredDocsSeqCtx is CredDocsSeq bounded by ctx, on the read connections: an
// issuing call's ensure reads it first and never queues behind this
// replica's writes (#5881 review round 5, F4). A committed write is seen.
func (s *Store) CredDocsSeqCtx(ctx context.Context) (int64, error) {
	var v int64
	err := s.read.QueryRowContext(ctx, `SELECT seq FROM credgate_push_seq WHERE id = 1`).Scan(&v)
	if errors.Is(err, sql.ErrNoRows) {
		return 0, errors.New("credgate_push_seq is empty (EnsureCredDocsSeq)")
	}
	return v, err
}

// BumpCredDocsSeq moves the version past the one it holds and at least to
// atLeast, and returns it: a pusher calls it when the core holds a version as
// high as its own with another body (before it reads again).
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

// The remote core's refusals, by document (api M1, docs/dev/CRED-GATEWAY.md
// §5.8): when the core began refusing each one, continuously — shared by
// every replica and kept across a restart, so a redeploy does not restart the
// window a refused shared document fails closed after. A remote hub only:
// EnsureCredRefused runs in api CredRemoteInit, beside EnsureCredDocsSeq;
// embedded there is no table and nothing reads or writes it.

// EnsureCredRefused makes the table (remote only): when the core began
// refusing each document.
func (s *Store) EnsureCredRefused() error {
	_, err := s.write.Exec(`CREATE TABLE IF NOT EXISTS credgate_refused (hk TEXT PRIMARY KEY, since BIGINT NOT NULL)`)
	return err
}

// CredRefusedMark records that the core refuses hk, seen at at, keeping the
// EARLIEST time recorded (this replica's, another's, before a restart — an
// earlier at lowers it), and returns the record's time.
func (s *Store) CredRefusedMark(hk string, at time.Time) (time.Time, error) {
	if _, err := s.write.Exec(`INSERT INTO credgate_refused (hk, since) VALUES (?, ?)
		ON CONFLICT (hk) DO UPDATE SET since = CASE WHEN excluded.since < credgate_refused.since THEN excluded.since ELSE credgate_refused.since END`,
		hk, at.UnixMicro()); err != nil {
		return at, err
	}
	var v int64
	if err := s.write.QueryRow(`SELECT since FROM credgate_refused WHERE hk = ?`, hk).Scan(&v); err != nil {
		return at, err
	}
	return time.UnixMicro(v), nil
}

// CredRefusedClear forgets hk's refusal when it began before before (a
// refusal recorded later may be of a later body: it stays).
func (s *Store) CredRefusedClear(hk string, before time.Time) error {
	_, err := s.write.Exec(`DELETE FROM credgate_refused WHERE hk = ? AND since < ?`, hk, before.UnixMicro())
	return err
}

// CredRefusedAll is every refusal recorded: hk → since.
func (s *Store) CredRefusedAll() (map[string]time.Time, error) {
	rows, err := s.read.Query(`SELECT hk, since FROM credgate_refused`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := map[string]time.Time{}
	for rows.Next() {
		var hk string
		var v int64
		if err := rows.Scan(&hk, &v); err != nil {
			return nil, err
		}
		out[hk] = time.UnixMicro(v)
	}
	return out, rows.Err()
}

// The ForgetPass calls a remote core did not take (api credForget, L11 of
// #5896's second review): each pass id ("" = every pass) and when the write
// that asked for it ran — shared by every replica and kept across a restart,
// so whichever replica runs next asks the core again while its verify cache
// may still hold a verdict from before. A remote hub only: EnsureCredForget
// runs in api CredRemoteInit; embedded there is no table.

// EnsureCredForget makes the table (remote only).
func (s *Store) EnsureCredForget() error {
	_, err := s.write.Exec(`CREATE TABLE IF NOT EXISTS credgate_forget (pass_id TEXT PRIMARY KEY, at BIGINT NOT NULL)`)
	return err
}

// CredForgetMark records a ForgetPass the core did not take, asked at at
// (the latest ask is kept).
func (s *Store) CredForgetMark(id string, at time.Time) error {
	_, err := s.write.Exec(`INSERT INTO credgate_forget (pass_id, at) VALUES (?, ?)
		ON CONFLICT (pass_id) DO UPDATE SET at = CASE WHEN excluded.at > credgate_forget.at THEN excluded.at ELSE credgate_forget.at END`,
		id, at.UnixMicro())
	return err
}

// CredForgetDue is every ForgetPass recorded at since or later: id → at.
func (s *Store) CredForgetDue(since time.Time) (map[string]time.Time, error) {
	rows, err := s.read.Query(`SELECT pass_id, at FROM credgate_forget WHERE at >= ?`, since.UnixMicro())
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := map[string]time.Time{}
	for rows.Next() {
		var id string
		var v int64
		if err := rows.Scan(&id, &v); err != nil {
			return nil, err
		}
		out[id] = time.UnixMicro(v)
	}
	return out, rows.Err()
}

// CredForgetClear drops id's record when it was asked at upTo or before (a
// later ask stays); id "" — every pass forgotten — drops every record that old.
func (s *Store) CredForgetClear(id string, upTo time.Time) error {
	if id == "" {
		_, err := s.write.Exec(`DELETE FROM credgate_forget WHERE at <= ?`, upTo.UnixMicro())
		return err
	}
	_, err := s.write.Exec(`DELETE FROM credgate_forget WHERE pass_id = ? AND at <= ?`, id, upTo.UnixMicro())
	return err
}

// CredForgetPrune drops the records asked before before (past the core's
// verify cache's life: nothing left to forget).
func (s *Store) CredForgetPrune(before time.Time) error {
	_, err := s.write.Exec(`DELETE FROM credgate_forget WHERE at < ?`, before.UnixMicro())
	return err
}
