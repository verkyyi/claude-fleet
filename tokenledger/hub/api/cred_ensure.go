package api

import (
	"context"
	"errors"
	"fmt"
	"log"
	"sort"
	"strings"
	"sync"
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
// first call, not at the next reconcile. A push that cannot reach the core
// answers this call as the core being unavailable (503 credgate_unavailable,
// BREAK-IT credgate-down) and undoes nothing. Every other call goes straight
// through. The central proxy's resolve goes to the core directly, not
// through the hub: it is covered by the pusher (RunCredPush), within the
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

func (c ensuringCore) ensure(ctx context.Context, cl credgate.Claims, why string) error {
	machines := []string{cl.Machine}
	if cl.Endpoint != "" {
		machines = append(machines, c.s.policyMachine(cl.Endpoint))
	}
	if err := c.s.credDocsEnsure(ctx, cl.Sub, machines...); err != nil {
		log.Printf("credgate push before %s: %v", why, err)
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

// credDocsEnsure makes sure the documents one call is judged by — the mode,
// the person template, the person's p:<id> and budgets, each machine's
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
//     queries that does not grow with the people or the machines); when every
//     body is the one this replica last saw the core take, nothing is pushed
//     (the fast path while others' documents change);
//   - else each changed document is pushed at s0, and each one of these keys
//     the hub no longer has is dropped at s0. The core already holding a key at
//     s0 or later (ErrStaleDoc) is as good: it holds a read at least as new.
//     The version moving while this runs is no reason to fail;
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
func (s *Server) credDocsEnsure(ctx context.Context, principal string, machines ...string) error {
	if s.CredRemote == nil {
		return nil
	}
	if err := s.CredRemoteInit(); err != nil {
		return fmt.Errorf("version table: %w", err)
	}
	ctx, cancel := context.WithTimeout(ctx, credEnsureTimeout)
	defer cancel()
	ms := ensureMachines(machines)
	id := principal + "\x00" + strings.Join(ms, ",")
	s0, err := s.Store.CredDocsSeq()
	if err != nil {
		return fmt.Errorf("version: %w", err)
	}
	if s.credPushed.fullAt(s0) {
		return nil
	}
	e := &s.credEnsured
	for {
		e.mu.Lock()
		if e.done == nil {
			e.done, e.flights = map[string]*credEnsuredDocs{}, map[string]*credFlight{}
		}
		if d := e.done[id]; d != nil && d.seq >= s0 {
			e.mu.Unlock()
			return nil
		}
		f := e.flights[id]
		if f == nil {
			f = &credFlight{seq: s0, done: make(chan struct{})}
			e.flights[id] = f
			go s.ensureFlight(f, id, principal, ms, e.done[id])
		}
		e.mu.Unlock()
		select {
		case <-f.done:
		case <-ctx.Done():
			return fmt.Errorf("waiting for the push: %w", ctx.Err())
		}
		if f.seq >= s0 {
			return f.err
		}
		// a flight for an older version landed: fly (or join) one for ours
	}
}

// credEnsureState is credDocsEnsure's bookkeeping on this replica.
type credEnsureState struct {
	mu      sync.Mutex
	done    map[string]*credEnsuredDocs // key set → what the core was last seen to hold
	flights map[string]*credFlight      // key set → the ensure in the air
}

// credEnsuredDocs: at version seq the core held these bodies ("<half> <key>"
// → sha256) for one key set.
type credEnsuredDocs struct {
	seq  int64
	shas map[string]string
}

type credFlight struct {
	seq  int64
	done chan struct{}
	err  error
}

// credEnsuredMax bounds the key sets remembered (one per person and machine
// lately seen): past it the memory starts over — each set then costs one
// push, nothing more.
const credEnsuredMax = 4096

// ensureFlight translates one key set's documents and pushes what changed.
func (s *Server) ensureFlight(f *credFlight, id, principal string, ms []string, prev *credEnsuredDocs) {
	ctx, cancel := context.WithTimeout(context.Background(), credPushTimeout)
	defer cancel()
	shas, err := s.ensurePush(ctx, f.seq, principal, ms, prev)
	e := &s.credEnsured
	e.mu.Lock()
	if err == nil {
		if len(e.done) >= credEnsuredMax {
			e.done = map[string]*credEnsuredDocs{}
		}
		if d := e.done[id]; d == nil || d.seq < f.seq {
			e.done[id] = &credEnsuredDocs{seq: f.seq, shas: shas}
		}
	}
	delete(e.flights, id)
	f.err = err
	e.mu.Unlock()
	close(f.done)
}

func (s *Server) ensurePush(ctx context.Context, v int64, principal string, ms []string, prev *credEnsuredDocs) (map[string]string, error) {
	settings, err := s.Store.FleetSettingsNow()
	if err != nil {
		return nil, fmt.Errorf("translate: %w", err)
	}
	docs, err := s.credDocsFor(settings, principal, ms)
	if err != nil {
		return nil, fmt.Errorf("translate: %w", err)
	}
	shas := map[string]string{}
	for _, half := range s.credHalves(docs) {
		for k, body := range half.want {
			shas[half.name+" "+k] = docSHA(body)
		}
	}
	if prev != nil && sameSHAs(prev.shas, shas) {
		return shas, nil // nothing these calls read changed
	}
	mine := credEnsureDroppable(principal, ms)
	var refused []string
	for _, half := range s.credHalves(docs) {
		var have map[string]credgate.DocStamp
		if prev == nil {
			// the first time this replica looks at these documents: what the
			// core holds, so a key the hub dropped meanwhile goes too
			if have, err = half.stamps(ctx); err != nil {
				return nil, fmt.Errorf("%s stamps: %w", half.name, err)
			}
		}
		keys := make([]string, 0, len(half.want))
		for k := range half.want {
			keys = append(keys, k)
		}
		sort.Strings(keys)
		for _, k := range keys {
			sha := shas[half.name+" "+k]
			if prev != nil && prev.shas[half.name+" "+k] == sha {
				continue
			}
			if st, held := have[k]; held && (st.SHA == sha || st.Version >= v) {
				continue
			}
			if err := ensureCall(ctx, func() error { _, err := half.push(ctx, k, []byte(half.want[k]), v); return err }); err != nil {
				if credCoreUnreachable(err) {
					return nil, fmt.Errorf("push %s documents: %w", half.name, err)
				}
				refused = append(refused, half.name+" "+k)
			}
		}
		var gone []string
		if prev != nil {
			for hk := range prev.shas {
				if k, ok := strings.CutPrefix(hk, half.name+" "); ok {
					if _, still := half.want[k]; !still {
						gone = append(gone, k)
					}
				}
			}
		}
		for k, st := range have {
			if _, still := half.want[k]; !still && st.Version < v {
				gone = append(gone, k)
			}
		}
		sort.Strings(gone)
		for _, k := range gone {
			if !mine(half.name, k) {
				continue
			}
			if err := ensureCall(ctx, func() error { _, err := half.drop(ctx, k, v); return err }); err != nil {
				if credCoreUnreachable(err) {
					return nil, fmt.Errorf("drop %s documents: %w", half.name, err)
				}
				refused = append(refused, half.name+" "+k)
			}
		}
	}
	if len(refused) > 0 {
		return nil, fmt.Errorf("the core refused %s", strings.Join(refused, ", "))
	}
	return shas, nil
}

// ensureCall is one push or drop of an ensure: the core holding a newer
// version is as good as taking this one.
func ensureCall(ctx context.Context, do func() error) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	if err := do(); err != nil && !errors.Is(err, corestore.ErrStaleDoc) {
		return err
	}
	return nil
}

func sameSHAs(a, b map[string]string) bool {
	if len(a) != len(b) {
		return false
	}
	for k, v := range a {
		if b[k] != v {
			return false
		}
	}
	return true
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
