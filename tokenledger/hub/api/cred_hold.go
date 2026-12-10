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

// credHoldPerPass bounds the holds asserted in one pass.
const credHoldPerPass = 64

// credHoldState is this replica's holds at the core.
type credHoldState struct {
	mu      sync.Mutex
	held    map[string]bool // documents this replica holds at the core
	running bool
}

// credHoldTTL is how long a hold lasts at the core without being asserted
// again: twice the window (a pass every CredPushEvery asserts it again long
// before).
func (s *Server) credHoldTTL() time.Duration { return 2 * s.credRefusedWindow() }

// credHoldAfterPass runs credHoldPass after a pass (RunCredPush): only after a
// good one, never two at once, never on the pusher's goroutine.
func (s *Server) credHoldAfterPass(ctx context.Context, good bool, started time.Time) {
	if s.CredRemote == nil || !good {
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
		s.credHoldPass(hctx, started)
	}()
}

// credHoldPass writes back a refusal this replica still sees but the shared
// record lacks (M1 of #5896's review: an own document's write that failed),
// then holds each document refused past the window and lifts this replica's
// holds on the ones no longer refused.
func (s *Server) credHoldPass(ctx context.Context, passStarted time.Time) {
	e := &s.credEnsured
	db := e.dbOf()
	if db == nil {
		return
	}
	all, err := e.dbAll(db)
	if err != nil {
		log.Printf("credgate hold: read the refusals: %v", err)
		return
	}
	for hk, since := range e.stillRefusedAll() {
		if _, ok := all[hk]; ok {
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
	if all, err = e.dbAll(db); err != nil {
		log.Printf("credgate hold: read the refusals: %v", err)
		return
	}
	now, window := time.Now(), s.credRefusedWindow()
	var due []string
	for hk, since := range all {
		if now.Sub(since) > window && passStarted.After(since) {
			due = append(due, hk)
		}
	}
	sort.Strings(due)
	if len(due) > credHoldPerPass {
		log.Printf("WARNING credgate hold: %d documents refused past the window; holding the first %d this pass", len(due), credHoldPerPass)
		due = due[:credHoldPerPass]
	}
	h := &s.credHolds
	want := map[string]bool{}
	if len(due) > 0 {
		full, err := s.CredPushDocs(now)
		if err != nil {
			log.Printf("credgate hold: translate: %v", err)
			return
		}
		for _, hk := range due {
			want[hk] = true
			scope, ok := credPassScope(hk, full)
			if !ok {
				continue
			}
			if err := s.CredRemote.HoldStale(ctx, hk, scope, s.credHoldTTL()); err != nil {
				log.Printf("WARNING credgate hold: the core did not take the hold on %s (an older core without gw.HoldStale? hub and core must run the same version): %v", hk, err)
				continue
			}
			h.mu.Lock()
			first := !h.held[hk]
			if h.held == nil {
				h.held = map[string]bool{}
			}
			h.held[hk] = true
			h.mu.Unlock()
			if first {
				log.Printf("WARNING credgate hold: the core has refused %s for over %s — the passes judged by it are held (credgate_stale, retryable) until it takes it", hk, window)
			}
		}
	}
	h.mu.Lock()
	var lift []string
	for hk := range h.held {
		if _, still := all[hk]; !still {
			lift = append(lift, hk)
		}
	}
	h.mu.Unlock()
	for _, hk := range lift {
		s.credHoldLift(ctx, hk)
	}
}

// credHoldLift lifts the hold on hk at the core (remote only): the core took
// or holds hk's current body. A lift that fails is left to the hold's own
// expiry, credHoldTTL.
func (s *Server) credHoldLift(ctx context.Context, hk string) {
	if s.CredRemote == nil {
		return
	}
	if err := s.CredRemote.HoldStale(ctx, hk, credgate.PassScope{}, 0); err != nil {
		log.Printf("credgate hold: lift %s: %v (it expires by itself within %s)", hk, err, s.credHoldTTL())
		return
	}
	h := &s.credHolds
	h.mu.Lock()
	was := h.held[hk]
	delete(h.held, hk)
	h.mu.Unlock()
	if was {
		log.Printf("credgate hold: lifted %s — the core takes it", hk)
	}
}

// credHoldLiftLater lifts hk's hold off the caller's path (took / passSaw
// see the core hold hk's current body), with its own clock.
func (s *Server) credHoldLiftLater(hk string) {
	go func() {
		ctx, cancel := context.WithTimeout(context.Background(), credPushTimeout)
		defer cancel()
		s.credHoldLift(ctx, hk)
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
