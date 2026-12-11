package api

import (
	"context"
	"errors"
	"fmt"
	"log"
	"net/http"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate/corestore"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// ensuringCore is the remote core as the hub calls it (cred, remote only):
// before the four calls that issue or lease — MintPass, RenewPass,
// Preflight, LeaseForMachine — the documents that call is judged by are made
// current on the core (credDocsEnsure: the machine's m:, the person's p: and
// budgets, an organization's, a service's). So a machine that just joined, a
// trial identity just made, a person who just paid is judged right at their
// first call, not at the next reconcile. A push that cannot reach the core,
// or the core refusing one of this person's or this machine's own documents,
// answers this call as the core being unavailable (503 credgate_unavailable,
// BREAK-IT credgate-down) and undoes nothing; the core refusing a document
// others share is counted and the call goes on, judged by what the core holds
// (BREAK-IT credgate-ensure-shared-key-refused). Every other call goes
// straight through. The central proxy's resolve goes to the core directly,
// not through the hub: it is covered by the pusher (RunCredPush), within the
// proxy's own cache's order of time.
//
// MintPass, RenewPass and Preflight have no context of their own (the Core
// interface the embedded core shares): their wait is bounded by
// credEnsureTimeout alone, and the push it waits for runs on its own clock
// (credPushTimeout), shared with every call that wants the same documents.
type ensuringCore struct {
	*credgate.Remote
	s *Server
}

// ForgetPass does not hold its caller past credForgetWait: what the core
// does not take is retried (credForget, L11).
func (c ensuringCore) ForgetPass(id string) { c.s.credForget(id) }

func (c ensuringCore) ensure(ctx context.Context, cl credgate.Claims, why string) error {
	machines := []string{cl.Machine}
	if cl.Endpoint != "" {
		machines = append(machines, c.s.policyMachine(cl.Endpoint))
	}
	if err := c.s.credDocsEnsureAt(ctx, cl.Sub, cl.Endpoint, machines...); err != nil {
		log.Printf("credgate push before %s: %v", why, err)
		var stale *credStaleRefused
		if errors.As(err, &stale) {
			return stale // its own reason (M1): a shared document refused past the window
		}
		return &credgate.Unavailable{Why: why + ": the documents it is judged by could not be pushed"}
	}
	return nil
}

func (c ensuringCore) MintPass(cl credgate.Claims, req credgate.MintRequest, now time.Time) (credgate.PassClaims, string, error) {
	if err := c.ensure(context.Background(), cl, "MintPass"); err != nil {
		return credgate.PassClaims{}, "", err
	}
	return c.Remote.MintPass(cl, req, now)
}

func (c ensuringCore) RenewPass(cl credgate.Claims, tok string, now time.Time) (credgate.Renewal, error) {
	if err := c.ensure(context.Background(), cl, "RenewPass"); err != nil {
		return credgate.Renewal{}, err
	}
	return c.Remote.RenewPass(cl, tok, now)
}

// Preflight answers no verdict when the documents could not be pushed: its
// handler says 503 credgate_unavailable for that (B8).
func (c ensuringCore) Preflight(cl credgate.Claims, provider string) (verdict, reason string, accounts int) {
	if err := c.ensure(context.Background(), cl, "Preflight"); err != nil {
		return "", "", 0
	}
	return c.Remote.Preflight(cl, provider)
}

func (c ensuringCore) LeaseForMachine(ctx context.Context, cl credgate.Claims, rejected []credgate.UpstreamRejected) (credgate.MachineLease, error) {
	if err := c.ensure(ctx, cl, "LeaseForMachine"); err != nil {
		return credgate.MachineLease{}, err
	}
	return c.Remote.LeaseForMachine(ctx, cl, rejected)
}

// credDocsEnsure is credDocsEnsureAt with no endpoint.
func (s *Server) credDocsEnsure(ctx context.Context, principal string, machines ...string) error {
	return s.credDocsEnsureAt(ctx, principal, "", machines...)
}

// credDocsEnsureAt makes sure the documents one call is judged by — the
// mode, the person template, the person's p:<id> and budgets, each machine's
// m:<name>, and the source-policy settings about them or the whole fleet —
// are on the core no older than the database was when the call began
// (remote only). Every document write moves the database's version right
// after it commits, on any replica (store.SetCredDocsRemote); s0 is that
// version at the start, and:
//
//   - a whole pass that carried every document at s0 or later, or this
//     replica's last ensure of the same documents at s0 or later, is enough:
//     one query (the fast path while nothing changed);
//   - else these documents alone are translated (credDocsFor: a number of
//     queries that does not grow with the people or the machines) and the
//     core is asked what it holds of these keys (ensureStamps) — never this
//     replica's memory of what it pushed: another pass or ensure may have
//     dropped or replaced one since (A→B→A, #5881 review round 5 F1);
//   - each document the core does not hold as translated is pushed at s0,
//     and each one of these keys the hub no longer has is dropped at s0. The
//     core already holding a key at s0 or later (a newer body, ErrStaleDoc, a
//     tombstone) is as good: it holds a read at least as new. The version
//     moving while this runs is no reason to fail;
//   - a document the core refuses fails the call only when it is this
//     person's or these machines' own (credEnsureOwn); a shared one is counted
//     (/healthz credgate_push_refused) and the core judges by what it holds.
//     The same body refused within credRefusedTTL is not pushed again (F2);
//   - calls that want the same documents share one translation and one push
//     (a flight per key set; a caller whose s0 is newer than the flight in
//     the air waits for it, then flies its own). The flight runs on its own
//     clock (credPushTimeout); a caller waits for at most credEnsureTimeout or
//     its own context, whichever ends first.
//
// An error means the core could not be told (the caller answers as
// unavailable); nothing is undone. A budget the hub no longer has, and an
// organization's at all, are dropped by the pusher only (a dropped budget
// loosens; an organization's is shared with other people).
func (s *Server) credDocsEnsureAt(ctx context.Context, principal, endpoint string, machines ...string) error {
	if s.CredRemote == nil {
		return nil
	}
	if err := s.CredRemoteInit(); err != nil {
		return fmt.Errorf("version table: %w", err)
	}
	ctx, cancel := context.WithTimeout(ctx, credEnsureTimeout)
	defer cancel()
	ms := ensureMachines(machines)
	id := principal + "\x00" + endpoint + "\x00" + strings.Join(ms, ",")
	s0, err := s.Store.CredDocsSeqCtx(ctx)
	if err != nil {
		return fmt.Errorf("version: %w", err)
	}
	e := &s.credEnsured
	window := s.credRefusedWindow()
	// M1: a shared document refused past the window fails the calls judged
	// by it; with nothing refused that long (always, but for an incident)
	// this is one map read and the fast paths are as before
	anyStale := e.anyStale(time.Now(), window)
	memOK := s.credCounterBack(ctx, s0)
	if !anyStale && memOK && s.credPushed.fullAt(s0, credEnsureOwn(principal, ms)) {
		return nil
	}
	for {
		e.mu.Lock()
		if e.done == nil {
			e.done, e.flights = map[string]*credEnsuredDocs{}, map[string]*credFlight{}
		}
		if d := e.done[id]; memOK && d != nil && d.seq >= s0 {
			deps := d.deps
			e.mu.Unlock()
			return s.credStaleFor(deps, window)
		}
		f := e.flights[id]
		if f == nil {
			f = &credFlight{seq: s0, done: make(chan struct{})}
			f.deadline, _ = ctx.Deadline()
			e.flights[id] = f
			go s.ensureFlight(f, id, principal, endpoint, ms, e.done[id])
		}
		e.mu.Unlock()
		select {
		case <-f.done:
		case <-ctx.Done():
			err := fmt.Errorf("waiting for the push: %w", ctx.Err())
			if f.inCore.Load() > 0 {
				return &credCoreSlow{err}
			}
			return err
		}
		if f.seq >= s0 {
			if f.err != nil {
				return f.err
			}
			return s.credStaleFor(f.deps, window)
		}
		// a flight for an older version landed: fly (or join) one for ours
	}
}

// credEnsureState is credDocsEnsure's bookkeeping on this replica.
type credEnsureState struct {
	mu      sync.Mutex
	done    map[string]*credEnsuredDocs // key set → what the core was last seen to hold
	flights map[string]*credFlight      // key set → the ensure in the air
	refused map[string]credRefusal      // "<half> <key>" → the body the core last refused
	// since is when the core began refusing a document, continuously — an
	// ensure's refusal or a pass's, cleared when the core takes or holds it
	// (M1: the age a shared document's refusal is judged by). It caches db,
	// the table every replica shares and a restart keeps (credgate_refused):
	// the earliest record wins, and a fail-closed is decided by db.
	since map[string]time.Time
	db    credRefusedDB
	// passRead is the read time of the latest pass applied (passSaw): an
	// older pass finishing later does not undo a newer one's word (L-4)
	passRead time.Time
	// sem bounds the ensure flights in the air at once (L4)
	sem chan struct{}
	// passRefused: what the latest pass applied found refused (passSaw) — a
	// key this replica still sees refused (R1)
	passRefused map[string]bool
	// the shared record as last read (dbAll, R7): for credRefusedCacheTTL,
	// one read in the air at a time; dropped by this replica's own writes
	all     map[string]time.Time
	allAt   time.Time
	allErr  error
	allWait chan struct{}
	// lift lifts a document's hold at the core once this replica sees the
	// core hold its current body, as of seen (credHoldLiftLater; nil embedded)
	lift func(hk string, seen time.Time)
}

// credRefusedCacheTTL is how long one read of the shared record answers
// every call (R7: during an incident every call is past the window).
const credRefusedCacheTTL = time.Second

// dbAll is the shared record, read at most once per credRefusedCacheTTL and
// once at a time (callers in the meantime wait for that read).
func (e *credEnsureState) dbAll(db credRefusedDB) (map[string]time.Time, error) {
	e.mu.Lock()
	for {
		if !e.allAt.IsZero() && time.Since(e.allAt) < credRefusedCacheTTL {
			all := e.all
			e.mu.Unlock()
			return all, nil
		}
		w := e.allWait
		if w == nil {
			break
		}
		e.mu.Unlock()
		<-w
		e.mu.Lock()
		if e.allErr != nil {
			err := e.allErr
			e.mu.Unlock()
			return nil, err
		}
	}
	w := make(chan struct{})
	e.allWait = w
	e.mu.Unlock()
	all, err := db.CredRefusedAll()
	e.mu.Lock()
	e.allWait, e.allErr = nil, err
	if err == nil {
		e.all, e.allAt = all, time.Now()
	}
	e.mu.Unlock()
	close(w)
	return all, err
}

// dropAllLocked forgets the cached record (this replica just wrote it).
func (e *credEnsureState) dropAllLocked() { e.allAt = time.Time{} }

// credEnsuredDocs: at version seq the core was seen to hold these keys of
// one key set ("<half> <key>" → the sha256 of the body it took; "" — it
// holds a newer read than seq's). Only the keys are read back: which ones to
// ask the core about next time, so a key the hub dropped since is dropped.
type credEnsuredDocs struct {
	seq  int64
	shas map[string]string
	deps map[string]bool // the shared documents a call of this set is judged by (credStaleScope)
}

type credFlight struct {
	seq  int64
	done chan struct{}
	// deadline is when the caller that started the flight stops waiting —
	// its own credEnsureTimeout, after what it already spent (the version
	// read, a flight it waited out): what a bump is weighed against (M-F2)
	deadline time.Time
	err      error
	deps     map[string]bool
	// inCore counts the flight's calls to the core in the air (L1 of
	// #5896's review: a caller whose wait ends while one is tells a hung
	// core from a wait for a place or a translation)
	inCore atomic.Int32
}

// credFlightKey carries the flight in its context, for the core calls.
type credFlightKey struct{}

// credInCore counts one core call of the flight ctx carries; call the
// returned func when it returns.
func credInCore(ctx context.Context) func() {
	f, _ := ctx.Value(credFlightKey{}).(*credFlight)
	if f == nil {
		return func() {}
	}
	f.inCore.Add(1)
	return func() { f.inCore.Add(-1) }
}

// credCoreSlow is an ensure whose caller's wait ran out while the flight
// was waiting on the core itself — not on a place among the flights, a
// translation or another flight (svcDispatch counts only these, R5).
type credCoreSlow struct{ err error }

func (e *credCoreSlow) Error() string { return e.err.Error() }
func (e *credCoreSlow) Unwrap() error { return e.err }

// credRefusal is one document body the core refused, and when.
type credRefusal struct {
	sha, why string
	at       time.Time
}

// credRefusedTTL is how long a refused body is not pushed again by an ensure
// (the pusher's reconcile tries every key again on its own period).
const credRefusedTTL = CredPushEvery

// credEnsuredMax bounds the key sets remembered (one per person and machine
// lately seen): past it the memory starts over — each set then costs one
// push, nothing more.
const credEnsuredMax = 4096

// credRefusedDB is the shared record of refusals (store.Store, remote only).
type credRefusedDB interface {
	CredRefusedMark(hk string, at time.Time) (time.Time, error)
	CredRefusedClear(hk string, before time.Time) error
	CredRefusedAll() (map[string]time.Time, error)
}

// useDB seeds the cache from the shared record and keeps it from now on
// (CredRemoteInit, remote only): after a restart a refusal keeps its age.
func (e *credEnsureState) useDB(db credRefusedDB) error {
	all, err := db.CredRefusedAll()
	if err != nil {
		return err
	}
	e.mu.Lock()
	defer e.mu.Unlock()
	e.db = db
	for hk, t := range all {
		e.sinceLocked(hk, t)
	}
	return nil
}

// refuse records that the core answered no to this body of hk now — only
// ever for a push the core answered (never for one skipped as refused lately,
// L3: a skip neither renews the window nor rewrites the reason).
func (e *credEnsureState) refuse(hk, sha, why string, now time.Time) {
	e.mu.Lock()
	if e.refused == nil {
		e.refused = map[string]credRefusal{}
	}
	if _, was := e.refused[hk]; !was {
		log.Printf("WARNING credgate push: the core refused %s (%s); calls are judged by what it holds", hk, why)
	}
	e.refused[hk] = credRefusal{sha: sha, why: why, at: now}
	fresh := e.sinceLocked(hk, now)
	db := e.db
	e.mu.Unlock()
	if fresh && db != nil {
		e.marked(db, hk, now)
	}
}

// marked writes a refusal to the shared record and takes its time (an
// earlier one — another replica's, before a restart — wins).
func (e *credEnsureState) marked(db credRefusedDB, hk string, now time.Time) {
	t, err := db.CredRefusedMark(hk, now)
	e.mu.Lock()
	e.dropAllLocked()
	e.mu.Unlock()
	if err != nil {
		log.Printf("credgate push: record the refusal of %s: %v", hk, err)
		return
	}
	e.mu.Lock()
	if cur, ok := e.since[hk]; ok && t.Before(cur) {
		e.since[hk] = t
	}
	e.mu.Unlock()
}

// sinceLocked starts hk's age at t unless it has one; true when it started.
func (e *credEnsureState) sinceLocked(hk string, t time.Time) bool {
	if e.since == nil {
		e.since = map[string]time.Time{}
	}
	if cur, ok := e.since[hk]; ok {
		if t.Before(cur) {
			e.since[hk] = t
		}
		return false
	}
	e.since[hk] = t
	return true
}

// took: an ensure that read at read saw the core hold hk's current body.
// The shared record is cleared only of a refusal recorded before read —
// another replica's later refusal may be of a later body (R2).
func (e *credEnsureState) took(hk string, read time.Time) {
	e.mu.Lock()
	if _, was := e.refused[hk]; was {
		delete(e.refused, hk)
		log.Printf("credgate push: the core takes %s again", hk)
	}
	_, aged := e.since[hk]
	delete(e.since, hk)
	db := e.db
	e.mu.Unlock()
	if aged && db != nil {
		if err := db.CredRefusedClear(hk, read); err != nil {
			log.Printf("credgate push: clear the refusal of %s: %v", hk, err)
		}
		e.mu.Lock()
		e.dropAllLocked()
		lift := e.lift
		e.mu.Unlock()
		if lift != nil {
			lift(hk, read)
		}
	}
}

// passSaw is a good pass's word on every document, read at read: refused
// ones keep (or start) their age; one it did not refuse is on the core as the
// hub had it at read (or gone from both) — its age ends, and so does an
// ensure's refusal from before read. An ensure's refusal after read may be of
// a later body: it stays.
//
// A pass that read before the latest one applied is ignored (two passes, a
// gate's and the pusher's, may land out of order — L-4). The shared record
// follows: refused ones are marked (the earliest time kept), and every
// record of a key this pass saw taken, from before its read, is cleared —
// another replica's too.
//
// unknown are keys the pass has no word on — what stands in front of the
// core answered for them (credIngressRefused): neither taken nor refused,
// whatever this replica and the record held of them stays (L1 of #5900's
// second review: the pass with one such key used to skip passSaw whole).
func (e *credEnsureState) passSaw(refused map[string]string, read, now time.Time, unknown map[string]bool) {
	e.mu.Lock()
	if read.Before(e.passRead) {
		e.mu.Unlock()
		return
	}
	e.passRead = read
	prev := e.passRefused
	e.passRefused = map[string]bool{}
	for hk := range refused {
		e.passRefused[hk] = true
	}
	for hk := range unknown {
		if prev[hk] {
			e.passRefused[hk] = true
		}
	}
	var mark []string
	for hk := range refused {
		if e.sinceLocked(hk, now) {
			mark = append(mark, hk)
		}
	}
	for hk, r := range e.refused {
		if _, still := refused[hk]; !still && r.at.Before(read) && !unknown[hk] {
			delete(e.refused, hk)
		}
	}
	for hk := range e.since {
		if _, still := refused[hk]; still || unknown[hk] {
			continue
		}
		if _, ens := e.refused[hk]; ens {
			continue
		}
		delete(e.since, hk)
	}
	keep := map[string]bool{}
	for hk := range e.refused {
		keep[hk] = true
	}
	db, lift := e.db, e.lift
	e.mu.Unlock()
	if db == nil {
		return
	}
	for _, hk := range mark {
		e.marked(db, hk, now)
	}
	all, err := db.CredRefusedAll()
	if err != nil {
		log.Printf("credgate push: read the refusals: %v", err)
		return
	}
	for hk := range all {
		if _, still := refused[hk]; still || keep[hk] || unknown[hk] {
			continue
		}
		if err := db.CredRefusedClear(hk, read); err != nil {
			log.Printf("credgate push: clear the refusal of %s: %v", hk, err)
			continue
		}
		if lift != nil {
			lift(hk, read) // the core takes it: its hold goes
		}
	}
	e.mu.Lock()
	e.dropAllLocked()
	e.mu.Unlock()
}

// refusedAges is how long each document refused now has been refused.
func (e *credEnsureState) refusedAges(now time.Time) map[string]time.Duration {
	e.mu.Lock()
	defer e.mu.Unlock()
	out := make(map[string]time.Duration, len(e.since))
	for hk, t := range e.since {
		out[hk] = now.Sub(t)
	}
	return out
}

// anyStale: some document has been refused for longer than window.
func (e *credEnsureState) anyStale(now time.Time, window time.Duration) bool {
	e.mu.Lock()
	defer e.mu.Unlock()
	for _, t := range e.since {
		if now.Sub(t) > window {
			return true
		}
	}
	return false
}

// refusedLately: the core refused this very body within credRefusedTTL.
func (e *credEnsureState) refusedLately(hk, sha string, now time.Time) bool {
	e.mu.Lock()
	defer e.mu.Unlock()
	r, ok := e.refused[hk]
	return ok && r.sha == sha && now.Sub(r.at) < credRefusedTTL
}

// refusedKeys is every key an ensure saw refused within credRefusedTTL.
func (e *credEnsureState) refusedKeys(now time.Time) []string {
	e.mu.Lock()
	defer e.mu.Unlock()
	var out []string
	for hk, r := range e.refused {
		if now.Sub(r.at) < credRefusedTTL {
			out = append(out, hk)
		} else {
			delete(e.refused, hk)
		}
	}
	return out
}

// credRefusedNow is every document the core refuses as this replica knows
// it: the pusher's last good pass's and the ensures' lately ("<half> <key>").
func (s *Server) credRefusedNow(now time.Time) map[string]bool {
	out := map[string]bool{}
	p := &s.credPushed
	p.mu.Lock()
	for hk := range p.refused {
		out[hk] = true
	}
	p.mu.Unlock()
	for _, hk := range s.credEnsured.refusedKeys(now) {
		out[hk] = true
	}
	return out
}

// credRefusedFor: the core refuses one of principal's own documents (its
// p:, its budgets, a setting about it) — its calls fail meanwhile, so a
// service's runs are not started only to be put back (svcDispatch; F2).
func (s *Server) credRefusedFor(principal string) bool {
	if s.CredRemote == nil || principal == "" {
		return false
	}
	own := credEnsureOwn(principal, nil)
	for hk := range s.credRefusedNow(time.Now()) {
		half, k, _ := strings.Cut(hk, " ")
		if own(half, k) {
			return true
		}
	}
	return false
}

// credSeqBehind: the core holds a version (a document's, or its floor) above
// every version this hub's database has had — its counter went back (a
// restore) or a caller wrote ahead. The flight moves the counter past at
// and reads again (ensureFlight; #5916 review M-F1).
type credSeqBehind struct{ at int64 }

func (e *credSeqBehind) Error() string {
	return fmt.Sprintf("the core holds version %d, past this hub's version counter", e.at)
}

// credBumpMargin is what an ensure keeps of the caller's wait beyond its
// estimate of the calls left before it bumps (M-F2), and before it reads a
// floor (G1).
const credBumpMargin = 150 * time.Millisecond

// credFloorReadMin is the least of the caller's wait an ensure asks the
// floor with (and never less than twice the slowest call seen): less, and a
// stale push is as before M-F1 (#5918 second review G1) — so a floor read
// that ran out of time had at least this much, and a hang through it is the
// core not answering.
const credFloorReadMin = 200 * time.Millisecond

// credOwnRefused is an ensure whose own documents the core refused.
type credOwnRefused struct{ keys []string }

func (e *credOwnRefused) Error() string {
	return "the core refused the call's own documents: " + strings.Join(e.keys, ", ")
}

// ensureFlight translates one key set's documents and pushes what changed.
func (s *Server) ensureFlight(f *credFlight, id, principal, endpoint string, ms []string, prev *credEnsuredDocs) {
	ctx, cancel := context.WithTimeout(context.Background(), credPushTimeout)
	defer cancel()
	ctx = context.WithValue(ctx, credFlightKey{}, f)
	e := &s.credEnsured
	var shas map[string]string
	var deps map[string]bool
	var move func()
	err := e.acquire(ctx)
	if err == nil {
		shas, deps, move, err = s.ensurePush(ctx, f.seq, principal, endpoint, ms, prev)
		var behind *credSeqBehind
		if errors.As(err, &behind) {
			// the counter went back (M-F1): past what the core holds, then
			// once more at that version — every document is then newer
			// than anything the core has, and pushed
			log.Printf("WARNING credgate ensure: %v — the version jumps past it", err)
			if seq, berr := s.Store.BumpCredDocsSeq(behind.at + 1); berr != nil {
				err = fmt.Errorf("version: %w", berr)
			} else {
				e.mu.Lock()
				f.seq = seq
				e.mu.Unlock()
				shas, deps, move, err = s.ensurePush(ctx, seq, principal, endpoint, ms, prev)
			}
		}
		<-e.sem
	}
	if move != nil {
		defer s.credMoveLater(move)
	}
	e.mu.Lock()
	if err == nil {
		if len(e.done) >= credEnsuredMax {
			e.done = map[string]*credEnsuredDocs{}
		}
		if d := e.done[id]; d == nil || d.seq < f.seq {
			e.done[id] = &credEnsuredDocs{seq: f.seq, shas: shas, deps: deps}
		}
	}
	delete(e.flights, id)
	f.err, f.deps = err, deps
	if err == nil {
		s.credPushed.noteSeq(f.seq)
	}
	e.mu.Unlock()
	close(f.done)
}

// credEnsureFlightsMax bounds the ensure flights in the air at once on one
// replica (L4): past it a flight waits for a place within its own clock —
// a burst of first calls for many key sets is not a burst of translations
// and core calls all at once.
const credEnsureFlightsMax = 32

func (e *credEnsureState) acquire(ctx context.Context) error {
	e.mu.Lock()
	if e.sem == nil {
		e.sem = make(chan struct{}, credEnsureFlightsMax)
	}
	sem := e.sem
	e.mu.Unlock()
	select {
	case sem <- struct{}{}:
		return nil
	case <-ctx.Done():
		return fmt.Errorf("waiting for a place among %d ensures in the air: %w", credEnsureFlightsMax, ctx.Err())
	}
}

func (s *Server) ensurePush(ctx context.Context, v int64, principal, endpoint string, ms []string, prev *credEnsuredDocs) (map[string]string, map[string]bool, func(), error) {
	read := time.Now() // before the translation's read: what took clears up to (R2)
	settings, err := s.Store.FleetSettingsNow()
	if err != nil {
		return nil, nil, nil, fmt.Errorf("translate: %w", err)
	}
	docs, err := s.credDocsFor(settings, principal, ms)
	if err != nil {
		return nil, nil, nil, fmt.Errorf("translate: %w", err)
	}
	own := credEnsureOwn(principal, ms)
	deps := credStaleScope(principal, ms, docs, own)
	mine := credEnsureDroppable(principal, ms)
	e := &s.credEnsured
	seen := map[string]string{}
	fresh := map[string]bool{} // m: documents this call put on the core where it held none
	var ownRefused []string
	var pushErr error
	refused := func(half, k, sha string, err error) {
		e.refuse(half+" "+k, sha, err.Error(), time.Now())
		if own(half, k) {
			ownRefused = append(ownRefused, half+" "+k)
		}
	}
	// start / lat: how long this flight has taken and the slowest call to
	// the core so far — a bump is skipped when what is left of the caller's
	// credEnsureTimeout would not cover it and the calls after it (#5916
	// review M-F2: a uniformly slow core must not turn a bump into a 503)
	start, lat := time.Now(), time.Duration(0)
	deadline := start.Add(credEnsureTimeout)
	if f, _ := ctx.Value(credFlightKey{}).(*credFlight); f != nil && !f.deadline.IsZero() {
		deadline = f.deadline
	}
	timed := func(t0 time.Time) {
		if d := time.Since(t0); d > lat {
			lat = d
		}
	}
	// behind: a version the core holds above every version this hub's
	// database ever had — its counter went back (restored from a backup) or
	// a caller wrote ahead (#5916 review M-F1). Not «the core holds a newer
	// read»: the flight jumps the counter past it and reads again
	// (ensureFlight, credSeqBehind).
	behind := func(at int64) error {
		if at > credVersionCeil() {
			// past the hub's clock: no hub counter got there — never
			// followed, and never a call let through on it (#5918 review)
			return credNoAnswer(fmt.Errorf("the core answered version %d, past this hub's clock", at))
		}
		cur, err := s.Store.CredDocsSeqCtx(ctx)
		if err != nil {
			return fmt.Errorf("version: %w", err)
		}
		if at > cur {
			return &credSeqBehind{at: at}
		}
		return nil
	}
	halves := s.credHalves(docs)
	for hi, half := range halves {
		keys := make([]string, 0, len(half.want))
		for k := range half.want {
			keys = append(keys, k)
		}
		sort.Strings(keys)
		look := append([]string(nil), keys...)
		if prev != nil {
			for hk := range prev.shas {
				if k, ok := strings.CutPrefix(hk, half.name+" "); ok {
					if _, still := half.want[k]; !still {
						look = append(look, k)
					}
				}
			}
		}
		// the first time this replica looks at these documents: every stamp,
		// so a key the hub dropped meanwhile goes too; after that, these keys'
		t0 := time.Now()
		have, err := s.ensureStamps(ctx, half, look, prev == nil)
		timed(t0)
		if err != nil {
			return nil, nil, nil, credNoAnswer(fmt.Errorf("%s stamps: %w", half.name, err))
		}
		var top int64
		for _, st := range have {
			if st.Version > top {
				top = st.Version
			}
		}
		if top > v {
			if err := behind(top); err != nil {
				return nil, nil, nil, err
			}
		}
		// gone: the keys this half drops after its pushes; toPush: the
		// pushes still to go (floorAt keeps time for both)
		gone := make([]string, 0, len(have))
		for k, st := range have {
			if _, still := half.want[k]; !still && st.Version < v && mine(half.name, k) {
				gone = append(gone, k)
			}
		}
		sort.Strings(gone)
		toPush := 0
		for _, k := range keys {
			if st, held := have[k]; !held || st.SHA != docSHA(half.want[k]) && st.Version < v {
				toPush++
			}
		}
		// floorAt: the table's floor, asked once a half (it raises it to v at
		// most: v is a read of this database) — when a push was refused as
		// stale with no newer document to say why
		// A READ (0: nothing written) — only a pass that carried every
		// document at its version raises the floor (#5918 review 2, second
		// review G-a). It gets what is left of the caller's wait, not a
		// fixed bound (second review G1: a healthy core at 600 ms a call
		// timed out of 500 ms and the call was 503): with too little left
		// to ask, the stale push is as it was before M-F1 — the core holds
		// a newer read; only a floor that answered «above the database's
		// counter» is credSeqBehind. A read that fails with time to spare
		// (an error, or a hang through all of it) is the core not
		// answering: the call is not let through on a document it cannot
		// say why it kept (#5918 review — M-F1's fail-open stays closed).
		// A core without the route (404: hub and core must run the same
		// version) is as before M-F1.
		//
		// Too little left is trusted only on evidence the floor is this
		// database's: this replica saw the core set it since its memory of
		// the core began (floorKnown — a restart or a counter gone back
		// drops that). Without it the call fails — this one call, not the
		// core down (no credDown: svcDispatch goes on) — and the pass, which
		// reads the floor with its own time, jumps the counter (#5919 review
		// 1: a restored database and a restarted replica were let through on
		// what the core kept).
		floorAsked, floorSeen := false, int64(0)
		var floorErr error
		floorAt := func() (int64, error) {
			if floorAsked || s.credPushed.bumpOff(time.Now()) {
				return floorSeen, floorErr
			}
			floorAsked = true
			// what is left once the calls after it are kept for — this
			// half's pushes still to go and its drops, the other half's
			// stamps — each at the slowest call seen; the read is asked only
			// with twice that call (and credFloorReadMin) to spare, so
			// running out of it is a hang, not a slow core
			rest := time.Duration(toPush+len(gone)+len(halves)-1-hi) * lat
			left := time.Until(deadline) - credBumpMargin - rest
			if left < max(2*lat, credFloorReadMin) {
				if s.credPushed.floorKnown(half.name) && !s.credPushed.wentBack(v) {
					return 0, nil // no time to ask, and the floor is ours: stale as before M-F1
				}
				floorErr = fmt.Errorf("%s floor: no time left to read it, and no floor this replica saw set: not let through on what the core kept", half.name)
				return 0, floorErr
			}
			t0 := time.Now()
			fctx, cancel := context.WithTimeout(ctx, left)
			f, err := s.credFloorRead(fctx, half)
			cancel()
			timed(t0)
			switch {
			case err == nil:
				floorSeen = f
			case credBumpUnsupported(err):
				s.credPushed.bumpUnsupported(time.Now())
			default:
				floorErr = credNoAnswer(fmt.Errorf("%s floor: %w", half.name, err))
			}
			return floorSeen, floorErr
		}
		// pushOne pushes key k as translated (false: the core did not answer)
		pushOne := func(k string) bool {
			toPush--
			hk, sha := half.name+" "+k, docSHA(half.want[k])
			if e.refusedLately(hk, sha, time.Now()) {
				// not pushed again, and not refused again either: the window
				// runs from the core's own answer, so an ensure after it tries
				// once more (L3)
				if own(half.name, k) {
					ownRefused = append(ownRefused, hk)
				}
				return true
			}
			t0 := time.Now()
			stale, err := ensureCall(ctx, func() error { _, err := half.push(ctx, k, []byte(half.want[k]), v); return err })
			timed(t0)
			switch {
			case err == nil && stale:
				// the core holds this key (or its tombstone) at v or later —
				// or its floor is above v: a floor this database never had
				// is not a newer read, and the call is not let through on
				// the document the core kept (M-F1)
				f, err := floorAt()
				if err == nil && f > v {
					err = behind(f)
				}
				if err != nil {
					pushErr = err
					return false
				}
				seen[hk] = ""
			case err == nil:
				seen[hk] = sha
				e.took(hk, read)
				if _, held := have[k]; !held && half.name == "policy" {
					fresh[k] = true
				}
			case credCoreUnreachable(err):
				pushErr = credNoAnswer(fmt.Errorf("push %s documents: %w", half.name, err))
				return false
			default:
				refused(half.name, k, sha, err)
			}
			return true
		}
		var bumps []credgate.DocBump
		for _, k := range keys {
			hk, sha := half.name+" "+k, docSHA(half.want[k])
			if st, held := have[k]; held && st.SHA == sha {
				seen[hk] = sha
				if st.Version < v-1 {
					// the same text at an older read: raised first (L1) — to
					// v-1, never v: two replicas can read the same v around
					// one write (its commit and the counter's +1 are two
					// statements), and the one that read after the commit
					// pushes its text at v; a bump to v would refuse it as
					// stale (#5916 review M-F3). At v-1 a push or drop read
					// at v-1 or before still loses, and one read at v wins.
					bumps = append(bumps, credgate.DocBump{Key: k, SHA: sha, Version: v - 1})
					continue
				}
				e.took(hk, read)
				continue
			} else if held && st.Version >= v {
				seen[hk] = "" // a newer read than ours: not ours to replace
				continue
			}
			if !pushOne(k) {
				return nil, nil, nil, pushErr
			}
		}
		ask := bumps
		if !s.credPushed.needsFloor(half.name, v) {
			ask = nil // this replica's floor already covers this read: nothing older can land
		}
		if len(ask) > 0 {
			// M-F2: the bump, the drops after it and the other half's
			// stamps, each at the slowest call seen (a floor read too) —
			// over what is left of the caller's wait (its deadline: what it
			// spent before the flight counts), the bump is skipped and the
			// documents trusted as before; L1's guard is then the pass's
			// floor (a pass after every version change)
			// each half after this one: its stamps, and a floor read if its
			// push is refused as stale (#5918 second review G-e)
			after := time.Duration(len(gone)+2*(len(halves)-1-hi)) * lat
			if min(lat, credBumpTimeout)+after+credBumpMargin > time.Until(deadline) {
				ask = nil
			}
		}
		words := s.credBumpDocs(ctx, half, ask)
		for _, b := range bumps {
			hk := half.name + " " + b.Key
			w, ok := words[b.Key]
			switch {
			case !ok || w == credgate.BumpRaised:
				// raised to s0, or a core without the route (trusted as before)
				e.took(hk, read)
			case w == credgate.BumpNewer:
				seen[hk] = "" // a newer read than ours landed: not ours to replace
			default:
				delete(seen, hk)
				if !pushOne(b.Key) {
					return nil, nil, nil, pushErr
				}
			}
		}
		for _, k := range gone {
			if _, err := ensureCall(ctx, func() error { _, err := half.drop(ctx, k, v); return err }); err != nil {
				if credCoreUnreachable(err) {
					return nil, nil, nil, credNoAnswer(fmt.Errorf("drop %s documents: %w", half.name, err))
				}
				refused(half.name, k, "", err)
			}
		}
	}
	// an endpoint that moved machines: the other machines' documents that
	// still list it are rewritten after the flight has answered (L-3, L6) —
	// never what the call waits for, and never its failure
	var move func()
	if endpoint != "" {
		move = func() { s.ensureEndpointMoved(v, settings, endpoint, docs, fresh) }
	}
	if len(ownRefused) > 0 {
		return nil, nil, move, &credOwnRefused{keys: ownRefused}
	}
	return seen, deps, move, nil
}

// credNoAnswer marks an ensure's error as the core giving no answer (a
// credDown, as a pass's): a caller that skips one call on any error but
// stops altogether only when the core is not answering tells them apart
// (svcDispatch, L-1). The ensure's own clock running out while waiting for a
// place or for the flight is not one.
func credNoAnswer(err error) error {
	if credCoreUnreachable(err) {
		return &credDown{err}
	}
	return err
}

// ensureStamps is what the core holds of keys in one half — all its stamps
// when all is set. A core that does not know the keyed read (older than this
// hub) refuses it: every stamp is read instead.
func (s *Server) ensureStamps(ctx context.Context, half credHalf, keys []string, all bool) (map[string]credgate.DocStamp, error) {
	defer credInCore(ctx)()
	if all {
		return half.stamps(ctx)
	}
	out := map[string]credgate.DocStamp{}
	for len(keys) > 0 {
		n := min(len(keys), credgate.StampsMaxKeys)
		got, err := half.stampsOf(ctx, keys[:n])
		if err != nil {
			if credCoreUnreachable(err) {
				return nil, err
			}
			return half.stamps(ctx)
		}
		for k, st := range got {
			out[k] = st
		}
		keys = keys[n:]
	}
	return out, nil
}

// ensureEndpointMoved takes the call's endpoint out of any other m:
// document on the core (BREAK-IT credgate-machine-renamed). It runs only when
// this call pushed one of its machines' documents the core did not hold
// before — the one moment an endpoint can show up under a machine name it
// was not listed under — and reads each other m: document's body from the
// hub's own translation: a machine whose endpoints no longer include it is
// pushed as the hub has it, one with none left is dropped.
//
// It is not redundant with the core preferring the claimed machine
// (machineOf): since L10 a node's renew and inspect claim their machine too,
// but a call that claims none — the central proxy's resolve / rebind /
// fallback (§5.8 L-f) — still gets the first m: listing the endpoint by key,
// and this is what keeps that the right one. It is bounded (L6): it looks at no more than credMoveMax other
// documents and stops when its context ends; what it leaves is the pusher's
// next reconcile's (every m: pushed as the hub has it, CredPushEvery). Neither
// fails the call: the call itself claims its machine and the core judges it by
// that machine's document; the log says what was left.
func (s *Server) ensureEndpointMoved(v int64, settings map[string]string, endpoint string, docs CredDocs, fresh map[string]bool) {
	ctx, cancel := context.WithTimeout(context.Background(), credMoveTimeout)
	defer cancel()
	newDoc := false
	for k := range fresh {
		if strings.HasPrefix(k, credgate.PolicyMachineNS) && strings.Contains(docs.Policies[k], `"`+endpoint+`"`) {
			newDoc = true
		}
	}
	if !newDoc {
		return
	}
	have, err := s.CredRemote.PolicyStamps(ctx)
	if err != nil {
		log.Printf("credgate push: endpoint %s: policy stamps: %v — the other machines' documents are left to the next reconcile", endpoint, err)
		return
	}
	var cands []string
	for k, st := range have {
		if _, ok := strings.CutPrefix(k, credgate.PolicyMachineNS); !ok || st.Version >= v {
			continue
		}
		if _, ours := docs.Policies[k]; ours {
			continue
		}
		cands = append(cands, k)
	}
	sort.Strings(cands)
	left := 0
	if len(cands) > credMoveMax {
		left, cands = len(cands)-credMoveMax, cands[:credMoveMax]
	}
	for i, k := range cands {
		if ctx.Err() != nil {
			left += len(cands) - i
			break
		}
		st, name := have[k], strings.TrimPrefix(k, credgate.PolicyMachineNS)
		hosts, err := s.Store.EndpointEnrolledHosts(name)
		if err != nil {
			log.Printf("credgate push: endpoint %s: %s: %v", endpoint, name, err)
			left += len(cands) - i
			break
		}
		var ids []string
		for id, host := range hosts {
			if policyMachineOf(host) == name {
				ids = append(ids, id)
			}
		}
		if name == taskRunnerMachine {
			ids = append(ids, taskRunnerEndpoint)
		}
		if len(ids) == 0 {
			if _, err := ensureCall(ctx, func() error { _, err := s.CredRemote.DropPolicy(ctx, k, v); return err }); err != nil && credCoreUnreachable(err) {
				left += len(cands) - i
				break
			}
			continue
		}
		m, err := s.machinePolicyDoc(settings, name, ids)
		if err != nil {
			log.Printf("credgate push: endpoint %s: %s: %v", endpoint, name, err)
			left += len(cands) - i
			break
		}
		body := jsonText(m)
		if docSHA(body) == st.SHA {
			continue
		}
		if _, err := ensureCall(ctx, func() error { _, err := s.CredRemote.PushPolicy(ctx, k, []byte(body), v); return err }); err != nil && credCoreUnreachable(err) {
			left += len(cands) - i
			break
		}
	}
	if left > 0 {
		log.Printf("credgate push: endpoint %s: %d other machine document(s) left to the next reconcile", endpoint, left)
	}
}

// credMoveMax bounds the other m: documents one ensure looks at (L6).
const credMoveMax = 64

// ensureCall is one push or drop of an ensure. stale: the core holds the key
// (or its tombstone) at the version or later — as good as taking this one,
// but it did not take this body.
func ensureCall(ctx context.Context, do func() error) (stale bool, err error) {
	if err := ctx.Err(); err != nil {
		return false, err
	}
	defer credInCore(ctx)()
	if err := do(); err != nil {
		if errors.Is(err, corestore.ErrStaleDoc) {
			return true, nil
		}
		return false, err
	}
	return false, nil
}

// credEnsureOwn is the documents that are one call's alone: the person's
// p: and budgets (a service's and its tenants'), the machines' m:, and the
// source-policy settings about that person or those machines. A refusal of
// one of these fails the call; of anything else (the mode, the template, a
// trial or pool setting, an organization's budget) it does not (F2).
func credEnsureOwn(principal string, ms []string) func(half, key string) bool {
	on := map[string]bool{}
	for _, m := range ms {
		on[m] = true
	}
	return func(half, k string) bool {
		if half == "budget" {
			if principal == "" {
				return false
			}
			if isSvcPrincipal(principal) {
				return k == principal || strings.HasPrefix(k, principal+"/")
			}
			return k == "p:"+principal
		}
		switch {
		case strings.HasPrefix(k, credgate.PolicyMachineNS):
			return on[strings.TrimPrefix(k, credgate.PolicyMachineNS)]
		case strings.HasPrefix(k, credgate.PolicyPersonNS):
			return principal != "" && strings.TrimPrefix(k, credgate.PolicyPersonNS) == principal
		}
		if rest, ok := strings.CutPrefix(k, credgate.OwnPausedPrefix); ok {
			owner, _, _ := strings.Cut(rest, "/")
			return principal != "" && owner == principal
		}
		if i := strings.Index(k, ".user."); i >= 0 {
			return principal != "" && k[i+len(".user."):] == principal
		}
		if i := strings.LastIndex(k, ".node."); i >= 0 {
			return on[strings.ToLower(k[i+len(".node."):])]
		}
		return false
	}
}

// ensureMachines is the call's machines as the m: documents name them.
func ensureMachines(machines []string) []string {
	seen := map[string]bool{}
	var out []string
	for _, m := range machines {
		m = strings.ToLower(firstLabel(strings.TrimSpace(m)))
		if m != "" && !seen[m] {
			seen[m] = true
			out = append(out, m)
		}
	}
	sort.Strings(out)
	return out
}

// credEnsureReads says whether a source-policy setting is one a call by
// principal on machines can be judged by: one about that person (….user.<id>,
// their own pauses and the shared pool's), about one of those machines
// (….node.<name>), or about the whole fleet.
func credEnsureReads(principal string, ms []string) func(string) bool {
	on := map[string]bool{}
	for _, m := range ms {
		on[m] = true
	}
	return func(k string) bool {
		if rest, ok := strings.CutPrefix(k, credgate.OwnPausedPrefix); ok {
			owner, _, _ := strings.Cut(rest, "/")
			return owner == store.PoolPrincipal || principal != "" && owner == principal
		}
		if i := strings.Index(k, ".user."); i >= 0 {
			return principal != "" && k[i+len(".user."):] == principal
		}
		if i := strings.LastIndex(k, ".node."); i >= 0 {
			return on[strings.ToLower(k[i+len(".node."):])]
		}
		return true
	}
}

// credEnsureDroppable is the keys an ensure may drop: the ones whose being
// there depends on this call's person and machines alone, exactly as the
// whole translation decides it.
func credEnsureDroppable(principal string, ms []string) func(half, key string) bool {
	reads := credEnsureReads(principal, ms)
	on := map[string]bool{}
	for _, m := range ms {
		on[m] = true
	}
	return func(half, k string) bool {
		if half == "budget" {
			if principal == "" {
				return false
			}
			if isSvcPrincipal(principal) {
				return k == principal || strings.HasPrefix(k, principal+"/")
			}
			return k == "p:"+principal
		}
		switch {
		case k == credgate.PolicyModeKey, k == credgate.PolicyPersonTemplate:
			return false // always there
		case strings.HasPrefix(k, credgate.PolicyMachineNS):
			return on[strings.TrimPrefix(k, credgate.PolicyMachineNS)]
		case strings.HasPrefix(k, credgate.PolicyPersonNS):
			return principal != "" && strings.TrimPrefix(k, credgate.PolicyPersonNS) == principal
		}
		return credgate.IsPolicyKey(k) && reads(k)
	}
}

// credDocsFor is credPushDocsFrom for one call: the same bodies, only the
// keys a call by principal on machines ms is judged by. Its queries do not
// grow with the people or the machines (TestCredEnsureUnderLoad counts them).
func (s *Server) credDocsFor(settings map[string]string, principal string, ms []string) (CredDocs, error) {
	d := CredDocs{Policies: map[string]string{}, Budgets: map[string]string{}}
	d.Policies[credgate.PolicyModeKey] = credModeDoc(settings)
	reads := credEnsureReads(principal, ms)
	for k, v := range settings {
		if credgate.IsPolicyKey(k) && reads(k) {
			d.Policies[k] = v
		}
	}
	for _, name := range ms {
		var ids []string
		if name != "" {
			hosts, err := s.Store.EndpointEnrolledHosts(name)
			if err != nil {
				return CredDocs{}, err
			}
			for id, host := range hosts {
				if policyMachineOf(host) == name {
					ids = append(ids, id)
				}
			}
		}
		if name == taskRunnerMachine {
			ids = append(ids, taskRunnerEndpoint)
		}
		if len(ids) == 0 {
			continue // no endpoint joined as it: no document, as the whole pass
		}
		m, err := s.machinePolicyDoc(settings, name, ids)
		if err != nil {
			return CredDocs{}, err
		}
		d.Policies[credgate.PolicyMachineNS+name] = jsonText(m)
	}
	tpl, err := s.principalPolicyDoc(settings, credgate.TemplatePrincipal)
	if err != nil {
		return CredDocs{}, err
	}
	d.Policies[credgate.PolicyPersonTemplate] = jsonText(tpl)
	if principal != "" && principal != store.PoolPrincipal {
		has := false
		for _, pre := range []string{CredAllowUserPrefix, MachineAllowUserPrefix, PersonBudgetPrefix, MemberLimitsPrefix} {
			if _, ok := settings[pre+principal]; ok {
				has = true
			}
		}
		if !has {
			if has, err = s.Store.CredgatePushPrincipalHas(principal); err != nil {
				return CredDocs{}, err
			}
		}
		if has {
			p, err := s.principalPolicyDoc(settings, principal)
			if err != nil {
				return CredDocs{}, err
			}
			d.Policies[credgate.PolicyPersonNS+principal] = jsonText(p)
			if !isSvcPrincipal(principal) {
				personBudgetDocs(settings, personBudgets(settings), principal, p.Org, d.Budgets)
			}
		}
	}
	if isSvcPrincipal(principal) {
		svcBudgetDocs(settings, principal, d.Budgets)
	}
	return d, nil
}

// credRefusedWindowDefault is how long a shared document the core refuses
// may stay refused before the calls judged by it fail closed (M1;
// CCQUOTA_FLEET_CREDGATE_REFUSED_WINDOW). In embedded mode the central proxy
// already lets a revoked session through for up to its 30 s cache: a
// tightening that is minutes late is a known lag, one never applied is not.
const credRefusedWindowDefault = 5 * time.Minute

// CredRefusedWindowMax is the longest window allowed (L-6): a larger one
// would turn the fail-closed off by configuration; the hub refuses to start
// with it, and a Server given one uses this.
const CredRefusedWindowMax = time.Hour

func (s *Server) credRefusedWindow() time.Duration {
	if s.CredRefusedWindow > 0 {
		return min(s.CredRefusedWindow, CredRefusedWindowMax)
	}
	return credRefusedWindowDefault
}

// credStaleScope is the shared documents (never the call's own — those fail
// it at once) a call by principal on machines ms is judged by, among those
// credDocsFor translated for it; each is a document whose refusal can leave a
// tightening unapplied. Narrowed where the document only ever applies to some
// calls:
//
//   - p:* (the person template) only for a principal with no p: of its own;
//   - fleet.trial.*, fleet.spare.cred_allow and fleet.cred_pod_providers
//     never: the hub folds them into p:<id> / m:<name>, so the core's copy of
//     the raw key decides nothing (L-6);
//   - fleet.svc.<n>.tenants / .yield_pct only for svc:<n>;
//   - org:<org> is translated only for that organization's members already.
//
// The mode, the pool's and a pool account's pauses, the Bedrock fallback and
// any other fleet-wide policy key apply to every call that reads them.
func credStaleScope(principal string, ms []string, docs CredDocs, own func(half, key string) bool) map[string]bool {
	out := map[string]bool{}
	_, hasP := docs.Policies[credgate.PolicyPersonNS+principal]
	for k := range docs.Policies {
		if own("policy", k) {
			continue
		}
		in := true
		switch {
		case k == credgate.PolicyPersonTemplate:
			in = !hasP
		case strings.HasPrefix(k, "fleet.trial."), k == "fleet.spare.cred_allow", k == "fleet.cred_pod_providers":
			// folded into p:<id> / m:<name> by the hub (own documents, judged
			// as such): the core decides nothing by its copy of the raw key,
			// so its refusal fails nobody closed (L-6)
			in = false
		case strings.HasPrefix(k, "fleet.svc."):
			name := strings.TrimSuffix(strings.TrimSuffix(strings.TrimPrefix(k, "fleet.svc."), ".tenants"), ".yield_pct")
			in = principal == "svc:"+name
		case strings.HasPrefix(k, credgate.PolicyMachineNS), strings.HasPrefix(k, credgate.PolicyPersonNS):
			in = false // another machine's or person's — never translated for this call
		}
		if in {
			out["policy "+k] = true
		}
	}
	for k := range docs.Budgets {
		if !own("budget", k) {
			out["budget "+k] = true
		}
	}
	return out
}

// credStaleFor: one of deps has been refused by the core for longer than
// window — the call fails closed (credStaleRefused), else nil.
func (s *Server) credStaleFor(deps map[string]bool, window time.Duration) error {
	if len(deps) == 0 {
		return nil
	}
	now := time.Now()
	var cand []string
	for hk, age := range s.credEnsured.refusedAges(now) {
		if deps[hk] && age > window {
			cand = append(cand, hk)
		}
	}
	if len(cand) == 0 {
		return nil
	}
	// the shared record decides (another replica may have seen the core take
	// it since); this read happens only past a window, never on a quiet day
	ages := map[string]time.Duration{}
	if db := s.credEnsured.dbOf(); db != nil {
		all, err := s.credEnsured.dbAll(db)
		if err == nil {
			for _, hk := range cand {
				if t, ok := all[hk]; ok {
					ages[hk] = now.Sub(t)
				} else if since, still := s.credEnsured.stillRefused(hk); still {
					// this replica still sees it refused and the record is
					// missing — its write failed: written again with this
					// replica's start, never a restarted clock (R1)
					t, err := db.CredRefusedMark(hk, since)
					s.credEnsured.mu.Lock()
					s.credEnsured.dropAllLocked()
					s.credEnsured.mu.Unlock()
					if err != nil {
						log.Printf("credgate push: record the refusal of %s again: %v", hk, err)
						t = since
					}
					ages[hk] = now.Sub(t)
				} else {
					s.credEnsured.forgetAge(hk)
				}
			}
		} else {
			log.Printf("credgate push: read the refusals: %v (judged by this replica's)", err)
			for hk, age := range s.credEnsured.refusedAges(now) {
				ages[hk] = age
			}
		}
	} else {
		for hk, age := range s.credEnsured.refusedAges(now) {
			ages[hk] = age
		}
	}
	var keys []string
	var oldest time.Duration
	for _, hk := range cand {
		if age, ok := ages[hk]; ok && age > window {
			keys = append(keys, hk)
			oldest = max(oldest, age)
		}
	}
	if len(keys) == 0 {
		return nil
	}
	sort.Strings(keys)
	return &credStaleRefused{keys: keys, age: oldest, window: window}
}

// credStaleRefused is a call failed closed (M1): a shared document it is
// judged by has been refused by the core for longer than the window, so a
// tightening in it may not be applied. It answers 503 credgate_unavailable
// with its own words (refused_stale) and is the core unavailable to every
// caller that treats one (a service run, a hosted turn: put back unspent).
// The keys go to the hub's log only.
type credStaleRefused struct {
	keys        []string
	age, window time.Duration
}

// CredRefusedStale is the reason word of a call failed closed (M1).
const CredRefusedStale = "refused_stale"

func (e *credStaleRefused) Error() string {
	return fmt.Sprintf("%s: the core has refused %s for %s (over %s)", CredRefusedStale, strings.Join(e.keys, ", "),
		e.age.Round(time.Second), e.window)
}

func (e *credStaleRefused) Is(target error) bool { return target == credgate.ErrUnavailable }

func (e *credStaleRefused) As(target any) bool {
	if r, ok := target.(**credgate.Refusal); ok {
		*r = &credgate.Refusal{Status: http.StatusServiceUnavailable, Code: credgate.UnavailableReason,
			Message: "the credential gateway core has refused a shared document this call is judged by for over " +
				e.window.String() + " (" + CredRefusedStale + "): the call is refused until it takes it (the hub's log names it)"}
		return true
	}
	return false
}

func (e *credEnsureState) dbOf() credRefusedDB {
	e.mu.Lock()
	defer e.mu.Unlock()
	return e.db
}

// forgetAge drops a cached age the shared record no longer holds.
func (e *credEnsureState) forgetAge(hk string) {
	e.mu.Lock()
	delete(e.since, hk)
	e.mu.Unlock()
}

// credMoveTimeout bounds one endpoint move's calls (ensureEndpointMoved);
// credMovesMax is how many run at once on a replica — past it a move is left
// to the next reconcile, logged.
const (
	credMoveTimeout = 30 * time.Second
	credMovesMax    = 4
)

var credMoves = make(chan struct{}, credMovesMax)

// credMoveLater runs an endpoint move detached, after its flight answered.
func (s *Server) credMoveLater(move func()) {
	select {
	case credMoves <- struct{}{}:
	default:
		log.Printf("credgate push: %d endpoint moves in the air — this one is left to the next reconcile", credMovesMax)
		return
	}
	go func() {
		defer func() { <-credMoves }()
		move()
	}()
}

// stillRefusedAll is every document this replica still sees refused, and
// when it began (credHoldPass writes back the ones the shared record lacks).
func (e *credEnsureState) stillRefusedAll() map[string]time.Time {
	e.mu.Lock()
	defer e.mu.Unlock()
	out := map[string]time.Time{}
	for hk, since := range e.since {
		if _, ens := e.refused[hk]; ens || e.passRefused[hk] {
			out[hk] = since
		}
	}
	return out
}

// stillRefused: this replica's latest word on hk is a refusal (an ensure's
// not since taken, or the latest pass's), and when it began.
func (e *credEnsureState) stillRefused(hk string) (time.Time, bool) {
	e.mu.Lock()
	defer e.mu.Unlock()
	since, aged := e.since[hk]
	if !aged {
		return time.Time{}, false
	}
	if _, ens := e.refused[hk]; ens || e.passRefused[hk] {
		return since, true
	}
	return time.Time{}, false
}
