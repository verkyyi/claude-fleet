package api

import (
	"context"
	"encoding/json"
	"log"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// The hold (CRED-GATEWAY.md §5.8 M1, remote only). A document the core
// refuses past the window fails closed the hub's mint / renew / preflight /
// lease (credStaleFor); a pass already issued is resolved for the central
// proxy against the core's old copy. So past the window the hub tells the
// core «hk is stale, these passes are judged by it» (Remote.HoldStale): the
// core answers their resolve and renew credgate_stale — retryable, 503 at the
// client — and revokes nothing. The hold goes when the core takes a push of
// hk (the core itself, on the put), when an ensure or a pass here sees the
// core hold hk's current body (took / passSaw lift it), or by itself after
// credHoldTTL: the hub asserts it again on every pass while the refusal
// lasts, so a hub that stops leaves nothing behind for long.
//
// Only after a good pass that began after the refusal was recorded (M2: a
// core that gives no answer is never read as refusing), at most
// credHoldPerPass documents a pass, one call each, off the pusher's own
// goroutine and one at a time.

// credHoldPerPass bounds the hold assertions of one pass (lifts and the
// write-back's stamps reads are apart: a lift per document this replica
// holds that the record no longer has, a stamps read per StampsMaxKeys
// documents to write back).
const credHoldPerPass = 64

// credHoldCallTimeout bounds one hold call: a slow core costs that call,
// never the whole pass (medium 2 of #5900's review).
const credHoldCallTimeout = 5 * time.Second

// credHoldOverKey is the one fleet-wide hold a pass asserts when more
// documents are due than credHoldPerPass (M1 of #5896's second review): no
// "<half> <key>" of a document, so no push ever drops it — the hub lifts it
// on the first pass under the cap, or it expires.
const credHoldOverKey = "hold over-cap"

// credHoldState is this replica's holds at the core.
type credHoldState struct {
	mu   sync.Mutex
	held map[string]bool   // documents this replica holds at the core
	gen  map[string]uint64 // each assertion's generation: a lift in flight never forgets a newer one (L4)
	// renewed: when the core last took each hold from this replica — a pass
	// asserts the oldest first, so the rotation moves by what the core took,
	// never by what was planned (medium 2 of #5900's review)
	renewed map[string]time.Time
	running bool
	floor   time.Duration // tests: credHoldTTL's floor (0: 3 × CredPushEvery)
}

// credHoldTTL is how long a hold lasts at the core without being asserted
// again: twice the window, and never under three push periods (L6 of #5896's
// second review: a window under 15 s left a hold to lapse between two
// passes).
func (s *Server) credHoldTTL() time.Duration {
	floor := s.credHolds.floor
	if floor <= 0 {
		floor = 3 * CredPushEvery
	}
	return max(2*s.credRefusedWindow(), floor)
}

// credHoldAfterPass runs a hold pass after a pass (RunCredPush): whenever
// the core was reached — a good pass may add holds, any pass that reached it
// renews the ones already asserted (medium 1 of #5900's review: a key an
// ingress answers for used to stop every renewal, and the holds lapsed);
// never two at once, never on the pusher's goroutine.
func (s *Server) credHoldAfterPass(ctx context.Context, good, reached bool, started time.Time) {
	if s.CredRemote == nil || !reached {
		return
	}
	h := &s.credHolds
	h.mu.Lock()
	if h.running {
		h.mu.Unlock()
		return
	}
	h.running = true
	h.mu.Unlock()
	go func() {
		defer func() { h.mu.Lock(); h.running = false; h.mu.Unlock() }()
		hctx, cancel := context.WithTimeout(ctx, CredPushEvery)
		defer cancel()
		s.credHoldPassMode(hctx, started, good)
	}()
}

// credHoldItem is one hold a pass may assert.
type credHoldItem struct {
	hk    string
	scope credgate.PassScope
}

// credHoldPass writes back a refusal this replica still sees but the shared
// record lacks (M1 of #5896's review: an own document's write that failed)
// — unless the core holds the document's current body (another replica
// cleared it: L4 of the second review) — then holds each document refused
// past the window and lifts this replica's holds on the ones no longer
// refused.
//
// The order (M1 of #5896's second review): the documents everyone's passes
// are judged by first — the mode, the pool's pauses, the person template —
// then the rest, rotated pass by pass; past credHoldPerPass, one fleet-wide
// hold (credHoldOverKey) for as long as the pass is over the cap.
func (s *Server) credHoldPass(ctx context.Context, passStarted time.Time) {
	s.credHoldPassMode(ctx, passStarted, true)
}

// credHoldPassMode is credHoldPass; fresh false (the pass that ran before
// was not a good one) renews only the holds this replica already asserts —
// no write-back, no new hold.
func (s *Server) credHoldPassMode(ctx context.Context, passStarted time.Time, fresh bool) {
	e := &s.credEnsured
	db := e.dbOf()
	if db == nil {
		return
	}
	// seen: the shared record as of then — what it lacks, the core took (a
	// read may be a cached one, up to credRefusedCacheTTL old; L4)
	seen := time.Now().Add(-credRefusedCacheTTL)
	all, err := e.dbAll(db)
	if err != nil {
		log.Printf("credgate hold: read the refusals: %v", err)
		return
	}
	var full CredDocs
	translated := false
	translate := func() bool {
		if translated {
			return true
		}
		var err error
		if full, err = s.credPushDocsCtx(ctx); err != nil {
			log.Printf("credgate hold: translate: %v", err)
			return false
		}
		translated = true
		return true
	}
	back := map[string]time.Time{}
	for hk, since := range e.stillRefusedAll() {
		if _, ok := all[hk]; !ok {
			back[hk] = since
		}
	}
	if len(back) > 0 && fresh {
		if !translate() {
			return
		}
		s.credHoldWriteBack(ctx, db, back, full)
		seen = time.Now().Add(-credRefusedCacheTTL)
		if all, err = e.dbAll(db); err != nil {
			log.Printf("credgate hold: read the refusals: %v", err)
			return
		}
	}
	now, window := time.Now(), s.credRefusedWindow()
	var due []string
	for hk, since := range all {
		if now.Sub(since) > window && passStarted.After(since) {
			due = append(due, hk)
		}
	}
	sort.Strings(due)
	h := &s.credHolds
	over := false
	if len(due) > 0 {
		if !translate() {
			return
		}
		h.mu.Lock()
		renewed := func(hk string) time.Time { return h.renewed[hk] }
		heldNow := func(hk string) bool { return h.held[hk] }
		var wide, rest []credHoldItem
		for _, hk := range due {
			scope, ok := credPassScope(hk, full)
			switch {
			case !ok:
			case scope.All:
				wide = append(wide, credHoldItem{hk, scope})
			default:
				rest = append(rest, credHoldItem{hk, scope})
			}
		}
		over = len(wide)+len(rest) > credHoldPerPass
		// the oldest renewal first (never renewed: first of all), name
		// breaking ties: what the core did not take last pass leads this one
		oldest := func(l []credHoldItem) {
			sort.SliceStable(l, func(a, b int) bool {
				ra, rb := renewed(l[a].hk), renewed(l[b].hk)
				if !ra.Equal(rb) {
					return ra.Before(rb)
				}
				return l[a].hk < l[b].hk
			})
		}
		oldest(wide)
		oldest(rest)
		var batch []credHoldItem
		if over && (fresh || heldNow(credHoldOverKey)) {
			batch = append(batch, credHoldItem{credHoldOverKey, credgate.PassScope{All: true}})
		}
		for _, l := range [][]credHoldItem{wide, rest} {
			for _, it := range l {
				if len(batch) >= credHoldPerPass {
					break
				}
				if fresh || heldNow(it.hk) {
					batch = append(batch, it)
				}
			}
		}
		dueSet := map[string]bool{credHoldOverKey: over}
		for _, hk := range due {
			dueSet[hk] = true
		}
		for hk := range h.renewed {
			if !dueSet[hk] {
				delete(h.renewed, hk)
			}
		}
		h.mu.Unlock()
		if over && fresh {
			log.Printf("WARNING credgate hold: %d documents refused past the window, over the %d a pass holds one by one — every pass is held fleet-wide (%s) until they are under it", len(wide)+len(rest), credHoldPerPass, credHoldOverKey)
		}
		for n, it := range batch {
			if ctx.Err() != nil {
				log.Printf("WARNING credgate hold: the pass ran out of time after %d of %d holds — %d left, the oldest first next pass", n, len(batch), len(batch)-n)
				return
			}
			cctx, cancel := context.WithTimeout(ctx, credHoldCallTimeout)
			_, err := s.CredRemote.HoldStale(cctx, it.hk, it.scope, s.credHoldTTL())
			cancel()
			if err != nil {
				log.Printf("WARNING credgate hold: the core did not take the hold on %s (an older core without gw.HoldStale? hub and core must run the same version): %v", it.hk, err)
				continue
			}
			h.mu.Lock()
			first := !h.held[it.hk]
			if h.held == nil {
				h.held, h.gen = map[string]bool{}, map[string]uint64{}
			}
			if h.renewed == nil {
				h.renewed = map[string]time.Time{}
			}
			h.held[it.hk] = true
			h.gen[it.hk]++
			h.renewed[it.hk] = time.Now()
			h.mu.Unlock()
			if first && it.hk != credHoldOverKey {
				log.Printf("WARNING credgate hold: the core has refused %s for over %s — the passes judged by it are held (credgate_stale, retryable) until it takes it", it.hk, window)
			}
		}
	}
	h.mu.Lock()
	var lift []string
	for hk := range h.held {
		if hk == credHoldOverKey {
			if !over {
				lift = append(lift, hk)
			}
			continue
		}
		if _, still := all[hk]; !still {
			lift = append(lift, hk)
		}
	}
	h.mu.Unlock()
	for _, hk := range lift {
		at := seen
		if hk == credHoldOverKey {
			at = time.Now() // this pass's own word, not a look at the core: only one in flight stands
		}
		s.credHoldLift(ctx, hk, at)
	}
}

// credHoldWriteBack writes back the refusals of back (this replica still
// sees them; the shared record lacks them) — each only while the core does
// not hold the hub's current body: a record another replica cleared because
// the core took the document is not brought back (L4 of #5896's second
// review); this replica's own word on it ends instead. A core that does not
// answer the stamps read: written back (the fail-closed side).
func (s *Server) credHoldWriteBack(ctx context.Context, db credRefusedDB, back map[string]time.Time, full CredDocs) {
	e := &s.credEnsured
	byHalf := map[string][]string{}
	for hk := range back {
		half, k, _ := strings.Cut(hk, " ")
		byHalf[half] = append(byHalf[half], k)
	}
	read := time.Now()
	taken := map[string]bool{}
	for _, half := range s.credHalves(full) {
		keys := byHalf[half.name]
		if len(keys) == 0 {
			continue
		}
		sort.Strings(keys)
		for len(keys) > 0 {
			n := min(len(keys), credgate.StampsMaxKeys)
			sctx, cancel := context.WithTimeout(ctx, credPushTimeout)
			have, err := half.stampsOf(sctx, keys[:n])
			cancel()
			if err != nil {
				log.Printf("credgate hold: read the core's stamps of %d %s documents: %v — written back", n, half.name, err)
			} else {
				for _, k := range keys[:n] {
					body, want := half.want[k]
					st, held := have[k]
					if (want && held && st.SHA == docSHA(body)) || (!want && !held) {
						taken[half.name+" "+k] = true
					}
				}
			}
			keys = keys[n:]
		}
	}
	for hk, since := range back {
		if taken[hk] {
			e.took(hk, read)
			continue
		}
		if _, err := db.CredRefusedMark(hk, since); err != nil {
			log.Printf("credgate push: record the refusal of %s again: %v", hk, err)
			continue
		}
		e.mu.Lock()
		e.dropAllLocked()
		e.mu.Unlock()
	}
}

// credHoldLift lifts the hold on hk at the core (remote only): the core took
// or holds hk's current body, as this replica saw at seen. The core keeps a
// hold asserted after seen (L4 of #5896's second review: a lift that crossed
// a newer assertion), and this replica forgets its own only when no newer
// assertion of its own came in meanwhile. A lift that fails is left to the
// hold's own expiry, credHoldTTL.
func (s *Server) credHoldLift(ctx context.Context, hk string, seen time.Time) {
	if s.CredRemote == nil {
		return
	}
	h := &s.credHolds
	h.mu.Lock()
	gen := h.gen[hk]
	h.mu.Unlock()
	ago := max(time.Since(seen), time.Nanosecond)
	held, err := s.CredRemote.HoldStale(ctx, hk, credgate.PassScope{}, -ago)
	if err != nil {
		log.Printf("credgate hold: lift %s: %v (it expires by itself within %s)", hk, err, s.credHoldTTL())
		return
	}
	if held {
		return // asserted again since seen: it stands
	}
	h.mu.Lock()
	was := h.held[hk]
	if h.gen[hk] == gen {
		delete(h.held, hk)
		delete(h.gen, hk)
		delete(h.renewed, hk)
	}
	h.mu.Unlock()
	if was {
		log.Printf("credgate hold: lifted %s — the core takes it", hk)
	}
}

// credHoldLiftLater lifts hk's hold off the caller's path (took / passSaw
// see the core hold hk's current body, as of seen), with its own clock.
func (s *Server) credHoldLiftLater(hk string, seen time.Time) {
	go func() {
		ctx, cancel := context.WithTimeout(context.Background(), credPushTimeout)
		defer cancel()
		s.credHoldLift(ctx, hk, seen)
	}()
}

// credPassScope is the passes a refused document hk ("<half> <key>") judges,
// read off the whole translation full: false for one that judges nobody at
// the core (folded into p: / m: by the hub). The same rules as a new call's
// (credStaleScope, credEnsureReads, credEnsureOwn) — TestCredPassScopeMatches
// holds the two together.
func credPassScope(hk string, full CredDocs) (credgate.PassScope, bool) {
	half, k, _ := strings.Cut(hk, " ")
	one := func(p string) (credgate.PassScope, bool) {
		return credgate.PassScope{Principals: []string{p}}, true
	}
	if half == "budget" {
		switch {
		case strings.HasPrefix(k, "p:"):
			return one(strings.TrimPrefix(k, "p:"))
		case strings.HasPrefix(k, "org:"):
			org := strings.TrimPrefix(k, "org:")
			var members []string
			for pk, body := range full.Policies {
				pid, ok := strings.CutPrefix(pk, credgate.PolicyPersonNS)
				if !ok || pk == credgate.PolicyPersonTemplate {
					continue
				}
				var p credgate.PrincipalPolicy
				if json.Unmarshal([]byte(body), &p) == nil && p.Org == org {
					members = append(members, pid)
				}
			}
			sort.Strings(members)
			if len(members) == 0 {
				return credgate.PassScope{}, false
			}
			return credgate.PassScope{Principals: members}, true
		case isSvcPrincipal(k):
			svc, _, _ := strings.Cut(k, "/")
			return one(svc)
		}
		return credgate.PassScope{All: true}, true // a budget of no known kind: everyone, the safer side
	}
	switch {
	case k == credgate.PolicyPersonTemplate:
		var except []string
		for pk := range full.Policies {
			if pid, ok := strings.CutPrefix(pk, credgate.PolicyPersonNS); ok && pk != credgate.PolicyPersonTemplate {
				except = append(except, pid)
			}
		}
		sort.Strings(except)
		return credgate.PassScope{All: true, Except: except}, true
	case strings.HasPrefix(k, credgate.PolicyPersonNS):
		return one(strings.TrimPrefix(k, credgate.PolicyPersonNS))
	case strings.HasPrefix(k, credgate.PolicyMachineNS):
		return credgate.PassScope{Machines: []string{strings.TrimPrefix(k, credgate.PolicyMachineNS)}}, true
	case strings.HasPrefix(k, "fleet.trial."), k == "fleet.spare.cred_allow", k == "fleet.cred_pod_providers":
		return credgate.PassScope{}, false // folded into p: / m: (L-6)
	case strings.HasPrefix(k, "fleet.svc."):
		name := strings.TrimSuffix(strings.TrimSuffix(strings.TrimPrefix(k, "fleet.svc."), ".tenants"), ".yield_pct")
		return one("svc:" + name)
	}
	if rest, ok := strings.CutPrefix(k, credgate.OwnPausedPrefix); ok {
		owner, _, _ := strings.Cut(rest, "/")
		if owner == store.PoolPrincipal {
			return credgate.PassScope{All: true}, true
		}
		return one(owner)
	}
	if i := strings.Index(k, ".user."); i >= 0 {
		return one(k[i+len(".user."):])
	}
	if i := strings.LastIndex(k, ".node."); i >= 0 {
		return credgate.PassScope{Machines: []string{strings.ToLower(k[i+len(".node."):])}}, true
	}
	return credgate.PassScope{All: true}, true // the mode, the pool's pauses, Bedrock, any fleet-wide key
}
