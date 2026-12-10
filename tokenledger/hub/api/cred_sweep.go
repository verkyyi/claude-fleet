package api

import (
	"context"
	"encoding/json"
	"log"
	"sort"
	"strings"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// The live-pass sweep (CRED-GATEWAY.md §5.8 M1, remote only). A document the
// core refuses past the window fails closed the hub's mint / renew /
// preflight / lease (credStaleFor); the passes already issued resolve at the
// core with no hub on the way, against the core's old copy. So once a
// refusal passes the window, the passes whose calls are judged by that
// document are revoked at the core, in one call per sweep (Remote.RevokeScope,
// the core filtering its own register): the same scope credStaleScope
// decides for a new call, and the document's own holders for an own one
// (a person's p:, a machine's m:).
//
// Once per refusal: the claim is the database's (credgate_refused_swept, keyed
// on the refusal's start), so two replicas sweep it once and a sweep whose
// replica died is claimed again after credSweepStale. A refusal that ends
// and comes back is a new one, swept again. The pusher runs it after each
// pass (RunCredPush), so live passes stop within about one pass of the
// window; a revoked session mints a new pass — refused_stale until the core
// takes the document, then as before.

// credSweepStale is how long an unfinished claim holds before another
// replica may take it.
const credSweepStale = 2 * time.Minute

// credSweepDB is what the sweep needs of the store (store.Store).
type credSweepDB interface {
	CredRefusedSweepClaim(hk string, since, now time.Time, stale time.Duration) (bool, error)
	CredRefusedSweepDone(hk string, since time.Time) error
}

// credStaleSweep revokes the live passes judged by each document refused
// past the window, once per refusal. Remote only.
func (s *Server) credStaleSweep(ctx context.Context) {
	if s.CredRemote == nil {
		return
	}
	e := &s.credEnsured
	db := e.dbOf()
	if db == nil {
		return
	}
	all, err := e.dbAll(db)
	if err != nil {
		log.Printf("credgate sweep: read the refusals: %v", err)
		return
	}
	now, window := time.Now(), s.credRefusedWindow()
	var due []string
	for hk, since := range all {
		if now.Sub(since) > window {
			due = append(due, hk)
		}
	}
	if len(due) == 0 {
		return
	}
	sort.Strings(due)
	var sdb credSweepDB = s.Store
	var claimed []string
	for _, hk := range due {
		ok, err := sdb.CredRefusedSweepClaim(hk, all[hk], now, credSweepStale)
		if err != nil {
			log.Printf("credgate sweep: claim %s: %v", hk, err)
			continue
		}
		if ok {
			claimed = append(claimed, hk)
		}
	}
	if len(claimed) == 0 {
		return
	}
	full, err := s.CredPushDocs(now)
	if err != nil {
		log.Printf("credgate sweep: translate: %v (claimed again after %s)", err, credSweepStale)
		return
	}
	for _, hk := range claimed {
		scope, ok := credPassScope(hk, full)
		if ok {
			reason := CredRefusedStale + ": " + hk
			n, err := s.CredRemote.RevokeScope(ctx, scope, "credgate", reason)
			if err != nil {
				log.Printf("credgate sweep: revoke the live passes judged by %s: %v (claimed again after %s)", hk, err, credSweepStale)
				continue
			}
			log.Printf("WARNING credgate sweep: the core has refused %s for over %s — revoked %d live pass(es) judged by it", hk, window, n)
		}
		if err := sdb.CredRefusedSweepDone(hk, all[hk]); err != nil {
			log.Printf("credgate sweep: mark %s swept: %v", hk, err)
		}
	}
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
