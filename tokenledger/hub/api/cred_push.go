package api

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net/http"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate/corestore"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// What a remote credential gateway core is told instead of asking the hub
// (docs/dev/CRED-GATEWAY.md §3.2, §4; P1 ③c). The hub translates its settings,
// machines and people into documents — credgate.PolicyMode ("mode"),
// MachinePolicy ("m:<machine>"), PrincipalPolicy ("p:<principal>"), every
// source-policy setting verbatim under its own key, and each budget subject's
// BudgetDoc with the line a refusal says — and pushes what changed. The core
// composes a SourcePolicy and judges a budget from them alone
// (credgate.PushedHub). Embedded none of this runs.
//
// When: the pusher (RunCredPush) pushes as soon as a write on this replica
// wakes it, and reconciles every CredPushEvery; a call that issues or leases
// first makes sure the documents it is judged by are there (credDocsEnsure);
// an admin's write to the settings, the cred policy or the machine policy
// still waits for the push (credPushGate, as since ③c). No other request
// waits, is refused or undone because of a push (docs/dev/CRED-GATEWAY.md §5.8).

// CredPushEvery is the reconcile's period.
const CredPushEvery = 30 * time.Second

// CredDocs is one translation: policy and budget documents by key, as the
// text the core reads back.
type CredDocs struct {
	Policies map[string]string
	Budgets  map[string]string
}

func jsonText(v any) string {
	b, _ := json.Marshal(v)
	return string(b)
}

// CredPushDocs translates the hub's state now.
func (s *Server) CredPushDocs(now time.Time) (CredDocs, error) {
	settings, err := s.Store.FleetSettings()
	if err != nil {
		return CredDocs{}, err
	}
	d := CredDocs{Policies: map[string]string{}, Budgets: map[string]string{}}
	d.Policies[credgate.PolicyModeKey] = jsonText(credgate.PolicyMode{
		Strict:     settings[CredPolicyModeKey] != "legacy",
		AnyNode:    anyNodePolicy(settings),
		AnyMachine: anyMachinePolicy(settings),
	})
	for k, v := range settings {
		if credgate.IsPolicyKey(k) {
			d.Policies[k] = v
		}
	}
	machines, err := s.credPushMachines(settings)
	if err != nil {
		return CredDocs{}, err
	}
	for name, m := range machines {
		d.Policies[credgate.PolicyMachineNS+name] = jsonText(m)
	}
	pids, err := s.credPushPrincipals(settings)
	if err != nil {
		return CredDocs{}, err
	}
	budgets := personBudgets(settings)
	for _, pid := range pids {
		p, err := s.principalPolicyDoc(settings, pid)
		if err != nil {
			return CredDocs{}, err
		}
		d.Policies[credgate.PolicyPersonNS+pid] = jsonText(p)
		if isSvcPrincipal(pid) {
			continue
		}
		l, trial := memberLimitsOf(settings, pid)
		d.Budgets["p:"+pid] = jsonText(personBudgetWords(personBudgetDoc(pid, budgets[pid], l, trial)))
		if p.Org != "" && strings.TrimSpace(settings[OrgBudgetPrefix+p.Org]) != "" {
			b, _ := parseOrgBudget(settings[OrgBudgetPrefix+p.Org])
			d.Budgets["org:"+p.Org] = jsonText(orgBudgetWords(p.Org, orgBudgetDoc(p.Org, b)))
		}
	}
	// a person the hub knows nothing of: what it would answer for one
	tpl, err := s.principalPolicyDoc(settings, credgate.TemplatePrincipal)
	if err != nil {
		return CredDocs{}, err
	}
	d.Policies[credgate.PolicyPersonTemplate] = jsonText(tpl)
	for k, v := range settings {
		svc, ok := strings.CutPrefix(k, SvcBudgetPrefix)
		if ok && strings.TrimSpace(v) != "" {
			b, _ := ParseSvcBudget(v)
			pr := "svc:" + svc
			d.Budgets[pr] = jsonText(svcBudgetWords(pr, "", credgate.BudgetDoc{Subject: pr,
				Rules: svcBudgetRules(b, SvcErrQuotaExceeded, credgate.Meter{Ledger: credgate.LedgerSvc, ID: pr})}))
			continue
		}
		rest, ok := strings.CutPrefix(k, SvcTenantBudgetPrefix)
		if !ok || strings.TrimSpace(v) == "" || !svcTenantBudgetKey(k) {
			continue
		}
		name, tenant, distinct := strings.Cut(rest, ".")
		pr := "svc:" + name
		sub := pr + "/*"
		if distinct {
			sub = pr + "/" + tenant
		}
		b, _ := ParseSvcBudget(v)
		m := credgate.Meter{Ledger: credgate.LedgerSvc, ID: pr, ByTenant: true}
		d.Budgets[sub] = jsonText(svcBudgetWords(pr, "tenant", credgate.BudgetDoc{Subject: sub,
			Rules: svcBudgetRules(b, SvcErrTenantLimit, m)}))
	}
	return d, nil
}

// credPushMachines is every machine an endpoint joined as, with its
// endpoints, and the shared task runner.
func (s *Server) credPushMachines(settings map[string]string) (map[string]credgate.MachinePolicy, error) {
	eps, err := s.Store.ListEndpoints("")
	if err != nil {
		return nil, err
	}
	byName := map[string][]string{}
	for _, ep := range eps {
		if m := s.policyMachine(ep.ID); m != "" {
			byName[m] = append(byName[m], ep.ID)
		}
	}
	byName[taskRunnerMachine] = append(byName[taskRunnerMachine], taskRunnerEndpoint)
	out := map[string]credgate.MachinePolicy{}
	for name, ids := range byName {
		sort.Strings(ids)
		pol := credPolicyOf(settings, name, "")
		_, own := settings[credNodeKey(name)]
		if name == taskRunnerMachine && !own {
			pol.Node = credAllow{}
		}
		m := credgate.MachinePolicy{Machine: name, Endpoints: ids, Node: pol.Node, PodProviders: s.podProvidersFor(settings, name),
			ByHost: name == taskRunnerMachine}
		if isUserPodName(name) && pol.Node.Set && !pol.Node.All && !own {
			owners, err := s.podOwners(name)
			if err != nil {
				return nil, err
			}
			for _, o := range owners {
				m.Owners = append(m.Owners, credgate.OwnerAllow{Principal: o, User: credUserAllowOf(settings, o)})
			}
			m.OwnerGate = len(m.Owners) > 0
		}
		out[name] = m
	}
	return out, nil
}

// podOwners is userPodNodeAllow's owner list, in its order.
func (s *Server) podOwners(machine string) ([]string, error) {
	var owners []string
	if cp, err := s.Store.ClusterPodOf(machine); err == nil && cp.Held() && cp.PrincipalID != "" {
		owners = append(owners, cp.PrincipalID)
	} else if err != nil && !errors.Is(err, store.ErrNoClusterPod) {
		return nil, err
	}
	accts, err := s.Store.ActiveAccountsOn(machine)
	if err != nil {
		return nil, err
	}
	for _, a := range accts {
		owners = append(owners, a.PrincipalID)
	}
	return owners, nil
}

// credPushPrincipals is every principal with a document: recorded people,
// spares, trials, services, and anyone a person-scoped setting names.
func (s *Server) credPushPrincipals(settings map[string]string) ([]string, error) {
	ids, err := s.Store.CredgatePushPrincipals()
	if err != nil {
		return nil, err
	}
	seen := map[string]bool{}
	for _, id := range ids {
		seen[id] = true
	}
	for k := range settings {
		for _, pre := range []string{CredAllowUserPrefix, MachineAllowUserPrefix, PersonBudgetPrefix, MemberLimitsPrefix} {
			if id, ok := strings.CutPrefix(k, pre); ok && id != "" {
				seen[id] = true
			}
		}
	}
	out := make([]string, 0, len(seen))
	for id := range seen {
		if id != "" && id != store.PoolPrincipal {
			out = append(out, id)
		}
	}
	sort.Strings(out)
	return out, nil
}

// principalPolicyDoc is credPolicyFor's person half for pid, its machine
// allowlist, its budget subjects and organization.
func (s *Server) principalPolicyDoc(settings map[string]string, pid string) (credgate.PrincipalPolicy, error) {
	pol := credPolicyOf(settings, "", pid)
	pools, err := s.poolAccessFor(pid)
	if err != nil {
		return credgate.PrincipalPolicy{}, err
	}
	pol.Pools = pools
	if !isSvcPrincipal(pid) {
		s.trialUserAllow(settings, &pol)
		s.trialSourcesAllow(settings, &pol)
	}
	doc := credgate.PrincipalPolicy{Principal: pid, User: pol.User, Sources: pol.Sources, Pools: pol.Pools}
	if store.IsSparePrincipal(pid) && pol.User.Set && !pol.User.All {
		if _, own := settings[credUserKey(pid)]; !own {
			a, err := s.Store.SpareOpInFlight(pid)
			switch {
			case err == nil:
				doc.Spare = &credgate.SpareWindow{From: a.UpdatedAt.Add(-time.Minute), Until: a.UpdatedAt.Add(accountOpLeaseWindow),
					User: spareCredAllowOf(settings)}
			case !errors.Is(err, store.ErrNoPrincipal):
				return credgate.PrincipalPolicy{}, err
			}
		}
	}
	ma := machineAllowOf(settings, pid)
	doc.Machines = credgate.MachineAllow{Set: ma.Set, All: ma.All, Bad: ma.Bad, Names: ma.Names}
	if isSvcPrincipal(pid) {
		return doc, nil
	}
	doc.Trial = s.trialIdentity(settings, pid)
	org, _, err := s.Store.PersonOrg(pid)
	if err != nil {
		return credgate.PrincipalPolicy{}, err
	}
	doc.Org = org
	doc.Budgets = []string{"p:" + pid}
	if org != "" && strings.TrimSpace(settings[OrgBudgetPrefix+org]) != "" {
		doc.Budgets = append(doc.Budgets, "org:"+org)
	}
	return doc, nil
}

// The lines a refusal says, as the hub's own budget code writes them
// (budgetMessage, applyMemberLimits, orgBudgetState, svcBudgetStateOf).
func personBudgetWords(d credgate.BudgetDoc) credgate.BudgetDoc {
	name := map[string]string{"5h": "近 5 小时", "week": "近 7 天"}
	for i := range d.Rules {
		r := &d.Rules[i]
		if r.Window == credgate.WindowRolling {
			r.Words = "已达个人额度：" + name[r.Name] + "已用 {used} / 上限 {limit} token{reset}（" + PersonBudgetExceeded +
				"；额度由管理员设置：fleet config budget）"
			continue
		}
		r.WordsWhy = map[string]string{
			"until":  "试用期已于 {until_cst} 结束：请联系管理员转正后继续使用（" + PersonBudgetExceeded + "）",
			"tokens": "试用额度已用完：已用 {used_zh} / 上限 {limit_zh} tokens，请联系管理员转正或加额度（" + PersonBudgetExceeded + "）",
			"usd":    "试用额度已用完：已用约 ${spent_usd} / 上限 ${limit_usd}，请联系管理员转正或加额度（" + PersonBudgetExceeded + "）",
		}
	}
	return d
}

func orgBudgetWords(org string, d credgate.BudgetDoc) credgate.BudgetDoc {
	name := map[string]string{"5h": "近 5 小时", "week": "近 7 天", "month": "近 30 天"}
	for i := range d.Rules {
		d.Rules[i].Words = "已达组织额度（" + org + "）：" + name[d.Rules[i].Name] + "已用 {used} / 上限 {limit} token{reset}（" +
			OrgBudgetExceeded + "；额度由管理员或组织管理员设置）"
	}
	return d
}

func svcBudgetWords(principal, tenant string, d credgate.BudgetDoc) credgate.BudgetDoc {
	who := principal
	if tenant != "" {
		who += " tenant {tenant}"
	}
	name := map[string]string{"day": "24-hour", "week": "7-day"}
	for i := range d.Rules {
		d.Rules[i].Words = who + " over its " + name[d.Rules[i].Name] + " budget: {used} / {limit} tokens (" + d.Rules[i].Code + "){reset_utc}"
	}
	return d
}

func docSHA(body string) string {
	sum := sha256.Sum256([]byte(body))
	return hex.EncodeToString(sum[:])
}

// PushCredDocs is one whole push (pushPass, every key): what changed is
// pushed, what the hub no longer has is dropped; an error when any document
// did not reach the core. The admin writes credPushGate holds and the
// reconcile use it.
func (s *Server) PushCredDocs(ctx context.Context) error {
	if s.CredRemote == nil {
		return nil
	}
	return s.pushPass(ctx, nil)
}

// credPushTimeout bounds one background pass; credEnsureTimeout the push a
// pass-issuing call waits for (credDocsEnsure).
const (
	credPushTimeout   = 5 * time.Second
	credEnsureTimeout = 2 * time.Second
)

// credPushTries is how many times a pass reads again — another replica
// moved the version under it, or the core holds one as high as its own —
// before it gives up until its next run.
const credPushTries = 4

// pushPass translates the hub's state and pushes the documents keep selects
// (nil: all, and drops), at the database's version (store.CredDocsSeq):
//
//   - a write on this replica since its last pass moves the version first
//     (BumpCredDocsSeq), then the state is read — so a version is never older
//     than what it was read after;
//   - the translation reads the database, not this replica's settings cache
//     (FreshSettings), and is done again when the version moved while it ran;
//   - a key the core already holds at a version as high as this pass's, with
//     another body, or a push it refuses as stale (ErrStaleDoc), means the core
//     was told by a pass that read later: the version is moved past it and the
//     state read again — never pushed over it;
//   - one key that fails does not stop the others; a drop names this pass's
//     version, so a replica that has not seen a new document yet cannot drop it.
//
// Two replicas, or a pass and a request's ensure, may run at once: whatever
// order they land in, the core ends at the newest read. No lock is held across
// a call to the core.
func (s *Server) pushPass(ctx context.Context, keep func(half, key string) bool) error {
	p := &s.credPushed
	if err := p.seqReady(s.Store); err != nil {
		return fmt.Errorf("version table: %w", err)
	}
	var lastErr error
	atLeast := int64(0)
	for try := 0; try < credPushTries; try++ {
		if err := ctx.Err(); err != nil {
			return err
		}
		gen := s.Store.CredDocsGen()
		var seq int64
		var err error
		if p.bumpNeeded(gen) || atLeast > 0 {
			seq, err = s.Store.BumpCredDocsSeq(atLeast)
			if err == nil {
				p.bumped(gen)
			}
		} else {
			seq, err = s.Store.CredDocsSeq()
		}
		if err != nil {
			return fmt.Errorf("version: %w", err)
		}
		s.Store.FreshSettings()
		docs, err := s.CredPushDocs(time.Now())
		if err != nil {
			return fmt.Errorf("translate: %w", err)
		}
		if again, err := s.Store.CredDocsSeq(); err != nil {
			return fmt.Errorf("version: %w", err)
		} else if again != seq {
			continue // another replica moved it while this one read: read again
		}
		stale, err := s.pushDocsWire(ctx, docs, seq, keep)
		if stale == 0 {
			if err == nil && keep == nil {
				p.carried(gen, seq)
			}
			return err
		}
		lastErr = err
		atLeast = stale + 1
	}
	if lastErr == nil {
		lastErr = errors.New("the core kept holding newer documents than this replica read")
	}
	return lastErr
}

// pushDocsWire tells the core docs at version v: every key keep selects whose
// body differs from what the core holds, and (keep nil) drops what the hub no
// longer has. stale > 0 is the highest version the core holds above what this
// pass may write — read again past it; err is every other failure, after
// every key was tried.
func (s *Server) pushDocsWire(ctx context.Context, docs CredDocs, v int64, keep func(half, key string) bool) (stale int64, err error) {
	var errs []error
	for _, half := range []struct {
		name   string
		want   map[string]string
		stamps func(context.Context) (map[string]credgate.DocStamp, error)
		push   func(context.Context, string, []byte, int64) (bool, error)
		drop   func(context.Context, string, int64) (bool, error)
	}{
		{"policy", docs.Policies, s.CredRemote.PolicyStamps, s.CredRemote.PushPolicy, s.CredRemote.DropPolicy},
		{"budget", docs.Budgets, s.CredRemote.BudgetStamps, s.CredRemote.PushBudget, s.CredRemote.DropBudget},
	} {
		have, err := half.stamps(ctx)
		if err != nil {
			errs = append(errs, fmt.Errorf("%s stamps: %w", half.name, err))
			continue
		}
		staleAt := func(cur int64) {
			if cur > stale {
				stale = cur
			}
		}
		keys := make([]string, 0, len(half.want))
		for k := range half.want {
			if keep == nil || keep(half.name, k) {
				keys = append(keys, k)
			}
		}
		sort.Strings(keys)
		for _, k := range keys {
			body := half.want[k]
			st, held := have[k]
			if held && st.SHA == docSHA(body) {
				continue
			}
			if held && st.Version >= v {
				staleAt(st.Version) // told by a pass that read later
				continue
			}
			if _, err := half.push(ctx, k, []byte(body), v); err != nil {
				if errors.Is(err, corestore.ErrStaleDoc) {
					staleAt(v)
					continue
				}
				errs = append(errs, fmt.Errorf("push %s %s: %w", half.name, k, err))
			}
		}
		for k, st := range have {
			if _, ok := half.want[k]; ok || (keep != nil && !keep(half.name, k)) {
				continue
			}
			if st.Version > v {
				staleAt(st.Version) // a document newer than this read: not this pass's to drop
				continue
			}
			if _, err := half.drop(ctx, k, v); err != nil {
				if errors.Is(err, corestore.ErrStaleDoc) {
					staleAt(v)
					continue
				}
				errs = append(errs, fmt.Errorf("drop %s %s: %w", half.name, k, err))
			}
		}
	}
	return stale, errors.Join(errs...)
}

// credPushState is the pusher's bookkeeping on this replica.
type credPushState struct {
	mu        sync.Mutex
	bumpGen   uint64    // the store's CredDocsGen when this replica last moved the version
	bumpOK    bool      // bumpGen holds
	failRun   int       // background passes failed in a row
	failFrom  time.Time // when that run began
	pending   time.Time // the oldest change this replica saw that no good pass has carried yet
	lastGood  time.Time
	lastError string
	down      bool   // the last pass failed because the core did not answer
	seqOK     bool   // credgate_push_seq exists (this process made sure)
	fullOK    bool   // a whole pass went through: fullGen / fullSeq hold
	fullGen   uint64 // this replica's CredDocsGen that pass read after
	fullSeq   int64  // the version it pushed at
}

// carried records a whole pass that went through.
func (p *credPushState) carried(gen uint64, seq int64) {
	p.mu.Lock()
	p.fullOK, p.fullGen, p.fullSeq = true, gen, seq
	p.mu.Unlock()
}

// seqReady makes sure the version table exists, once per process.
func (p *credPushState) seqReady(st *store.Store) error {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.seqOK {
		return nil
	}
	if err := st.EnsureCredDocsSeq(time.Now()); err != nil {
		return err
	}
	p.seqOK = true
	return nil
}

// bumpNeeded: a write on this replica since it last moved the version.
func (p *credPushState) bumpNeeded(gen uint64) bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	return !p.bumpOK || p.bumpGen != gen
}

func (p *credPushState) bumped(gen uint64) {
	p.mu.Lock()
	p.bumpGen, p.bumpOK = gen, true
	p.mu.Unlock()
}

// saw notes a change this replica's pusher has to carry (the oldest stays).
func (p *credPushState) saw(at time.Time) {
	p.mu.Lock()
	if p.pending.IsZero() {
		p.pending = at
	}
	p.mu.Unlock()
}

// outcome counts background passes: every failure past the first is a
// WARNING naming the run's length and its start — the core judges by the
// documents it last took until one goes through — and the first good pass
// after a run says so once. started: when the pass began; a change seen after
// it stays pending.
func (p *credPushState) outcome(err error, started, now time.Time, genAtStart, genNow uint64) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if err == nil {
		if p.failRun > 0 {
			log.Printf("credgate push: the core took the documents again after %d failed pushes (since %s)",
				p.failRun, p.failFrom.UTC().Format(time.RFC3339))
		}
		p.failRun, p.lastGood, p.lastError, p.down = 0, now, "", false
		if genNow == genAtStart {
			p.pending = time.Time{}
		} else {
			p.pending = started
		}
		return
	}
	if p.failRun == 0 {
		p.failFrom = now
	}
	p.failRun++
	p.lastError = err.Error()
	p.down = errors.Is(err, credgate.ErrUnavailable) || errors.Is(err, context.DeadlineExceeded)
	if p.pending.IsZero() {
		p.pending = started
	}
	if p.failRun > 1 {
		log.Printf("WARNING credgate push: %d failed in a row since %s — the core judges by the documents it last took: %v",
			p.failRun, p.failFrom.UTC().Format(time.RFC3339), err)
	} else {
		log.Printf("credgate push: %v", err)
	}
}

// CredPushStatus is what /healthz says of the pusher on a remote hub.
type CredPushStatus struct {
	Failures int           // background passes failed in a row
	Behind   time.Duration // how long the oldest change not yet carried has waited (0: none)
	LastGood time.Time
}

// CredPushState reads the pusher's bookkeeping.
func (s *Server) CredPushState(now time.Time) CredPushStatus {
	p := &s.credPushed
	p.mu.Lock()
	defer p.mu.Unlock()
	st := CredPushStatus{Failures: p.failRun, LastGood: p.lastGood}
	if !p.pending.IsZero() {
		st.Behind = now.Sub(p.pending)
	}
	return st
}

// credCoreDown: on a remote hub, the pusher's last background pass could not
// reach the core (svcDispatch holds new service runs meanwhile).
func (s *Server) credCoreDown() bool {
	if s.CredRemote == nil {
		return false
	}
	p := &s.credPushed
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.failRun > 0 && p.down
}

// credPushHealth adds the pusher's state to /healthz's body (remote only):
// how many background pushes failed in a row and how long the oldest change
// not yet on the core has waited — counts, never a document or its key.
func (s *Server) credPushHealth(body map[string]string, now time.Time) {
	if s.CredRemote == nil {
		return
	}
	st := s.CredPushState(now)
	body["credgate_push"] = "ok"
	if st.Failures > 0 || st.Behind > CredPushEvery {
		body["credgate_push"] = "behind"
	}
	body["credgate_push_failures"] = strconv.Itoa(st.Failures)
	body["credgate_push_behind_s"] = strconv.Itoa(int(st.Behind / time.Second))
}

// RunCredPush is the pusher (remote only): a pass at once when a write on
// this replica wakes it (store.CredDocsWake — every writer of the documents'
// tables, TestCredDocsWritesWakeThePusher), a whole reconcile every
// CredPushEvery. Each pass is bounded by credPushTimeout; after a failure it
// waits 1 s, doubling to CredPushEvery, and a wake meanwhile only waits for
// that (no retry storm against a core that is down). No request ever waits
// for it.
func (s *Server) RunCredPush(ctx context.Context) {
	if s.CredRemote == nil {
		return
	}
	t := time.NewTicker(CredPushEvery)
	defer t.Stop()
	wake := s.Store.CredDocsWake()
	backoff := time.Second
	var hold <-chan time.Time // after a failure: no pass before this fires
	for {
		started := time.Now()
		genAtStart := s.Store.CredDocsGen()
		pctx, cancel := context.WithTimeout(ctx, credPushTimeout)
		err := s.PushCredDocs(pctx)
		cancel()
		if ctx.Err() != nil {
			return
		}
		s.credPushed.outcome(err, started, time.Now(), genAtStart, s.Store.CredDocsGen())
		hold = nil
		if err != nil {
			hold = time.After(backoff)
			backoff = min(2*backoff, CredPushEvery)
		} else {
			backoff = time.Second
		}
		if hold != nil {
			select {
			case <-ctx.Done():
				return
			case <-hold:
				continue
			}
		}
		select {
		case <-ctx.Done():
			return
		case <-t.C:
		case <-wake:
			s.credPushed.saw(time.Now())
		}
	}
}

// credDocsEnsure is the push a call that issues or leases waits for (remote
// only, cred_core.go ensuringCore): the documents this call is judged by —
// the mode, the machine's m:<name>, the person's p:<id> and the person
// template, their source-policy keys, their budgets (p:, org:, svc: and a
// service's tenants) — are pushed now if the core does not hold them as the
// hub has them, within credEnsureTimeout. Nothing is waited for when no write
// on this replica is still uncarried and the version did not move since the
// last good pass. An error means the core could not be told (it answers as
// unavailable); nothing is undone.
func (s *Server) credDocsEnsure(ctx context.Context, principal string, machines ...string) error {
	if s.CredRemote == nil {
		return nil
	}
	if !s.credEnsureNeeded() {
		return nil
	}
	ctx, cancel := context.WithTimeout(ctx, credEnsureTimeout)
	defer cancel()
	ms := map[string]bool{}
	for _, m := range machines {
		if m != "" {
			ms[strings.ToLower(m)] = true
		}
	}
	var budgets map[string]bool // read off the person's own document, once
	keep := func(half, key string) bool {
		if half == "budget" {
			return budgets[key] || principal != "" && (key == "p:"+principal || key == principal || strings.HasPrefix(key, principal+"/"))
		}
		switch {
		case key == credgate.PolicyModeKey, key == credgate.PolicyPersonTemplate:
			return true
		case strings.HasPrefix(key, credgate.PolicyMachineNS):
			return ms[strings.ToLower(strings.TrimPrefix(key, credgate.PolicyMachineNS))]
		case strings.HasPrefix(key, credgate.PolicyPersonNS):
			return principal != "" && strings.TrimPrefix(key, credgate.PolicyPersonNS) == principal
		case strings.Contains(key, ".user."): // a source-policy setting about one person
			return principal != "" && strings.HasSuffix(key, ".user."+principal)
		case strings.Contains(key, ".node."): // … about one machine
			i := strings.LastIndex(key, ".node.")
			return ms[strings.ToLower(key[i+len(".node."):])]
		}
		return true // a fleet-wide source-policy setting
	}
	// the person's budgets (an organization's among them) come from their document
	s.Store.FreshSettings()
	if principal != "" && !isSvcPrincipal(principal) {
		if settings, err := s.Store.FleetSettings(); err == nil {
			if doc, err := s.principalPolicyDoc(settings, principal); err == nil {
				budgets = map[string]bool{}
				for _, b := range doc.Budgets {
					budgets[b] = true
				}
			}
		}
	}
	return s.pushPass(ctx, keep)
}

// credEnsureNeeded: no whole pass went through since a write on this
// replica, or the shared version moved since (another replica's write), or
// the pusher is failing.
func (s *Server) credEnsureNeeded() bool {
	p := &s.credPushed
	p.mu.Lock()
	ok, gen, seq, failing := p.fullOK, p.fullGen, p.fullSeq, p.failRun > 0
	p.mu.Unlock()
	if !ok || failing || gen != s.Store.CredDocsGen() {
		return true
	}
	now, err := s.Store.CredDocsSeq()
	return err != nil || now != seq
}

// credPushPaths are the admin writes a remote core must see before they
// answer: the settings, the cred policy (activation included), the machine
// policy.
var credPushPaths = map[string]bool{"/v1/fleet/settings": true, CredPolicyPath: true, MachinePolicyPath: true}

// CredgatePushFailed is a write undone because the core did not take it.
const CredgatePushFailed = "credgate_push_failed"

// bufferedWriter holds a handler's answer until the push decides it.
type bufferedWriter struct {
	h      http.Header
	status int
	body   []byte
}

func (b *bufferedWriter) Header() http.Header { return b.h }
func (b *bufferedWriter) WriteHeader(code int) {
	if b.status == 0 {
		b.status = code
	}
}
func (b *bufferedWriter) Write(p []byte) (int, error) {
	if b.status == 0 {
		b.status = http.StatusOK
	}
	b.body = append(b.body, p...)
	return len(p), nil
}

// credPushGate makes an admin's policy write wait for the core (§7 ③c
// «跨边界的事务» ActivateCredPolicy): the write lands, the documents are
// pushed in the same request, and a push that fails puts every setting the
// write changed back and answers 503 — the core is never told less than the
// hub holds. Embedded it is not in the chain.
func (s *Server) credPushGate(next http.Handler) http.Handler {
	if s.CredRemote == nil {
		return next
	}
	var mu sync.Mutex // one policy write at a time: its undo is its own
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if !credPushPaths[r.URL.Path] || r.Method == http.MethodGet || r.Method == http.MethodHead {
			next.ServeHTTP(w, r)
			return
		}
		mu.Lock()
		defer mu.Unlock()
		before, err := s.Store.FleetSettings()
		if err != nil {
			httpError(w, http.StatusInternalServerError, err.Error())
			return
		}
		before = cloneSettings(before)
		bw := &bufferedWriter{h: http.Header{}}
		next.ServeHTTP(bw, r)
		if bw.status >= 200 && bw.status < 300 {
			if err := s.PushCredDocs(r.Context()); err != nil {
				log.Printf("credgate push after %s: %v — undoing the write", r.URL.Path, err)
				s.undoSettings(before)
				writeJSON(w, http.StatusServiceUnavailable, map[string]string{"error": CredgatePushFailed,
					"message": "the credential gateway core did not take the change, so it was not made: " + err.Error()})
				return
			}
		}
		for k, v := range bw.h {
			w.Header()[k] = v
		}
		if bw.status == 0 {
			bw.status = http.StatusOK
		}
		w.WriteHeader(bw.status)
		_, _ = w.Write(bw.body)
	})
}

func cloneSettings(m map[string]string) map[string]string {
	out := make(map[string]string, len(m))
	for k, v := range m {
		out[k] = v
	}
	return out
}

// undoSettings puts the settings back as they were.
func (s *Server) undoSettings(before map[string]string) {
	now, err := s.Store.FleetSettings()
	if err != nil {
		log.Printf("credgate push: undo: %v", err)
		return
	}
	at := time.Now()
	for k, v := range now {
		if old, ok := before[k]; !ok || old != v {
			if err := s.Store.SetFleetSetting(k, old, at); err != nil { // "" deletes
				log.Printf("credgate push: undo %s: %v", k, err)
			}
		}
	}
	for k, v := range before {
		if _, ok := now[k]; !ok {
			if err := s.Store.SetFleetSetting(k, v, at); err != nil {
				log.Printf("credgate push: undo %s: %v", k, err)
			}
		}
	}
}
