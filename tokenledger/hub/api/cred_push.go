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

// CredPushDocs translates the hub's state now, read from the database.
func (s *Server) CredPushDocs(now time.Time) (CredDocs, error) {
	settings, err := s.Store.FleetSettingsNow()
	if err != nil {
		return CredDocs{}, err
	}
	return s.credPushDocsFrom(context.Background(), settings)
}

func credModeDoc(settings map[string]string) string {
	return jsonText(credgate.PolicyMode{
		Strict:     settings[CredPolicyModeKey] != "legacy",
		AnyNode:    anyNodePolicy(settings),
		AnyMachine: anyMachinePolicy(settings),
	})
}

// credPushDocsFrom is every document, from settings read off the database.
// credDocsFor is the same for one call's documents: TestCredDocsForIsTheWhole
// holds the two to the same bodies.
//
// ctx bounds it: it is checked before each machine and each principal (the
// translation is a few queries per principal; a pass's caller stops it).
func (s *Server) credPushDocsFrom(ctx context.Context, settings map[string]string) (CredDocs, error) {
	d := CredDocs{Policies: map[string]string{}, Budgets: map[string]string{}}
	d.Policies[credgate.PolicyModeKey] = credModeDoc(settings)
	for k, v := range settings {
		if credgate.IsPolicyKey(k) {
			d.Policies[k] = v
		}
	}
	machines, err := s.credPushMachines(ctx, settings)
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
		if err := ctx.Err(); err != nil {
			return CredDocs{}, err
		}
		p, err := s.principalPolicyDoc(settings, pid)
		if err != nil {
			return CredDocs{}, err
		}
		d.Policies[credgate.PolicyPersonNS+pid] = jsonText(p)
		if isSvcPrincipal(pid) {
			continue
		}
		personBudgetDocs(settings, budgets, pid, p.Org, d.Budgets)
	}
	// a person the hub knows nothing of: what it would answer for one
	tpl, err := s.principalPolicyDoc(settings, credgate.TemplatePrincipal)
	if err != nil {
		return CredDocs{}, err
	}
	d.Policies[credgate.PolicyPersonTemplate] = jsonText(tpl)
	svcBudgetDocs(settings, "", d.Budgets)
	return d, nil
}

// personBudgetDocs adds a person's budget and their organization's.
func personBudgetDocs(settings map[string]string, budgets map[string]PersonBudget, pid, org string, out map[string]string) {
	l, trial := memberLimitsOf(settings, pid)
	out["p:"+pid] = jsonText(personBudgetWords(personBudgetDoc(pid, budgets[pid], l, trial)))
	if org != "" && strings.TrimSpace(settings[OrgBudgetPrefix+org]) != "" {
		b, _ := parseOrgBudget(settings[OrgBudgetPrefix+org])
		out["org:"+org] = jsonText(orgBudgetWords(org, orgBudgetDoc(org, b)))
	}
}

// svcBudgetDocs adds every service's budgets and its tenants' — only one
// service's (only = "svc:<name>") when only is set.
func svcBudgetDocs(settings map[string]string, only string, out map[string]string) {
	for k, v := range settings {
		svc, ok := strings.CutPrefix(k, SvcBudgetPrefix)
		if ok && strings.TrimSpace(v) != "" {
			pr := "svc:" + svc
			if only != "" && pr != only {
				continue
			}
			b, _ := ParseSvcBudget(v)
			out[pr] = jsonText(svcBudgetWords(pr, "", credgate.BudgetDoc{Subject: pr,
				Rules: svcBudgetRules(b, SvcErrQuotaExceeded, credgate.Meter{Ledger: credgate.LedgerSvc, ID: pr})}))
			continue
		}
		rest, ok := strings.CutPrefix(k, SvcTenantBudgetPrefix)
		if !ok || strings.TrimSpace(v) == "" || !svcTenantBudgetKey(k) {
			continue
		}
		name, tenant, distinct := strings.Cut(rest, ".")
		pr := "svc:" + name
		if only != "" && pr != only {
			continue
		}
		sub := pr + "/*"
		if distinct {
			sub = pr + "/" + tenant
		}
		b, _ := ParseSvcBudget(v)
		m := credgate.Meter{Ledger: credgate.LedgerSvc, ID: pr, ByTenant: true}
		out[sub] = jsonText(svcBudgetWords(pr, "tenant", credgate.BudgetDoc{Subject: sub,
			Rules: svcBudgetRules(b, SvcErrTenantLimit, m)}))
	}
}

// credPushMachines is every machine an endpoint joined as, with its
// endpoints, and the shared task runner.
func (s *Server) credPushMachines(ctx context.Context, settings map[string]string) (map[string]credgate.MachinePolicy, error) {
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
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		m, err := s.machinePolicyDoc(settings, name, ids)
		if err != nil {
			return nil, err
		}
		out[name] = m
	}
	return out, nil
}

// machinePolicyDoc is one machine's m:<name> document, its endpoints ids.
func (s *Server) machinePolicyDoc(settings map[string]string, name string, ids []string) (credgate.MachinePolicy, error) {
	sort.Strings(ids)
	pol := credPolicyOf(settings, name, "")
	_, own := settings[credNodeKey(name)]
	if name == taskRunnerMachine && !own {
		pol.Node = credAllow{}
	}
	m := credgate.MachinePolicy{Machine: name, Endpoints: ids, Node: pol.Node, PodProviders: s.podProvidersNow(settings, name),
		ByHost: name == taskRunnerMachine}
	if isUserPodName(name) && pol.Node.Set && !pol.Node.All && !own {
		owners, err := s.podOwners(name)
		if err != nil {
			return credgate.MachinePolicy{}, err
		}
		for _, o := range owners {
			m.Owners = append(m.Owners, credgate.OwnerAllow{Principal: o, User: credUserAllowOf(settings, o)})
		}
		m.OwnerGate = len(m.Owners) > 0
	}
	return m, nil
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

// PushCredDocs is one whole push (pushPass): what changed is pushed, what the
// hub no longer has is dropped; an error when any document did not reach the
// core — one the core refused among them (the error names it: it is logged,
// never answered). The admin writes credPushGate holds use it.
func (s *Server) PushCredDocs(ctx context.Context) error {
	if s.CredRemote == nil {
		return nil
	}
	refused, err := s.pushPass(ctx)
	if err == nil && len(refused) > 0 {
		err = fmt.Errorf("the core refused %d document(s): %s", len(refused), refusedWords(refused))
	}
	return err
}

// credPushTimeout bounds a pass's calls to the core and one ensure's push;
// credEnsureTimeout is how long a pass-issuing call waits for its ensure
// (credDocsEnsure).
const (
	credPushTimeout   = 5 * time.Second
	credEnsureTimeout = 2 * time.Second
)

// credPushTries is how many times a pass reads again — the core holds a
// version as high as its own — before it gives up until its next run.
const credPushTries = 4

// CredRemoteInit readies this store for a remote core, once per process: the
// version table (credgate_push_seq), the settings no document reads
// (credDocsQuiet), and every document write moving the version at its
// commit (store.SetCredDocsRemote). The hub calls it at its start; the
// handler, a pass and an ensure make sure. Embedded nothing calls it.
func (s *Server) CredRemoteInit() error {
	p := &s.credPushed
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.seqOK {
		return nil
	}
	var err error
	for try := 0; try < 3; try++ {
		// two replicas starting at once on Postgres: a concurrent CREATE TABLE
		// IF NOT EXISTS can fail one of them — it is there the next time
		if err = s.Store.EnsureCredDocsSeq(time.Now()); err == nil {
			break
		}
		time.Sleep(100 * time.Millisecond)
	}
	if err != nil {
		return err
	}
	s.Store.SetCredDocsQuiet(credDocsQuiet)
	s.Store.SetCredDocsRemote()
	p.seqOK = true
	return nil
}

// credDocsQuiet are the settings a background loop writes that no pushed
// document reads (TestCredDocsQuietKeys holds each to it): writing one wakes
// no pusher and moves no version.
func credDocsQuiet(key string) bool {
	switch key {
	case credgateEventsCursor, credgateRetireCursor, podChannelStateKey, releaseHoldKey:
		return true
	}
	return false
}

// pushPass translates the hub's state and pushes every document at the
// database's version (store.CredDocsSeq), returning the keys the core
// refused:
//
//   - every write that can change a document moves the version right after
//     it commits, on any replica (store.SetCredDocsRemote) — so the version
//     is read first, then the state, and what is pushed at v is never older
//     than v;
//   - the translation reads the database, never this replica's settings
//     cache or pod cache (FleetSettingsNow, podClusterNow);
//   - a key the core already holds at a version as high as this pass's, with
//     another body, or a push it refuses as stale (ErrStaleDoc), means the core
//     was told by a pass that read later: the version is moved past it and the
//     state read again — never pushed over it;
//   - a drop names this pass's version and leaves a tombstone on the core, so
//     a replica that has not seen a new document yet cannot drop it, and a
//     pass that read before the drop cannot bring it back;
//   - one key the core refuses does not stop the others and is not a failed
//     pass; only the stamps or a call that got no answer is (wireResult.down).
//
// Two replicas, or a pass and a request's ensure, may run at once: whatever
// order they land in, the core ends at the newest read. No lock is held across
// a call to the core.
func (s *Server) pushPass(ctx context.Context) (map[string]string, error) {
	if err := s.CredRemoteInit(); err != nil {
		return nil, fmt.Errorf("version table: %w", err)
	}
	atLeast := int64(0)
	var refused map[string]string
	for try := 0; try < credPushTries; try++ {
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		var seq int64
		var err error
		if atLeast > 0 {
			seq, err = s.Store.BumpCredDocsSeq(atLeast)
		} else {
			seq, err = s.Store.CredDocsSeq()
		}
		if err != nil {
			return nil, fmt.Errorf("version: %w", err)
		}
		settings, err := s.Store.FleetSettingsNow()
		if err != nil {
			return nil, fmt.Errorf("translate: %w", err)
		}
		t0 := time.Now()
		docs, err := s.credPushDocsFrom(ctx, settings)
		if err != nil {
			return nil, fmt.Errorf("translate: %w", err) // slow is not the core down
		}
		if took := time.Since(t0); took > credPushTimeout {
			log.Printf("credgate push: the translation took %s (%d documents)", took.Round(time.Millisecond), len(docs.Policies)+len(docs.Budgets))
		}
		wctx, cancel := context.WithTimeout(ctx, credPushTimeout)
		res := s.pushDocsWire(wctx, docs, seq)
		cancel()
		if res.down != nil {
			return nil, &credDown{res.down}
		}
		refused = res.refused
		if res.stale == 0 {
			if len(refused) == 0 {
				s.credPushed.carried(seq)
			}
			return refused, nil
		}
		atLeast = res.stale + 1
	}
	return refused, errors.New("the core kept holding newer documents than this replica read")
}

// credDown is a pass that failed because the core did not answer (its
// stamps, or a call with no answer) — the only failure that says the core is
// down (credCoreDown). The hub's own read or translation failing or being
// slow fails that pass, nothing more (#5881 review round 5, F5).
type credDown struct{ err error }

func (d *credDown) Error() string { return d.err.Error() }
func (d *credDown) Unwrap() error { return d.err }

// wireResult is one pushDocsWire: stale > 0 is the highest version the core
// holds above what the pass may write (read again past it); down is why the
// core could not be reached (its stamps, or a call with no answer — one
// error, never a list of keys); refused is each key the core answered no to,
// "<half> <key>" → why.
type wireResult struct {
	stale   int64
	down    error
	refused map[string]string
}

// credCoreUnreachable: err is a call that got no answer from the core — the
// transport failed, timed out or was cancelled, or what stands in front of
// the core answered for it (502 · 503 · 504). An answer the core gave (a
// 4xx, a 500, an error it encoded) is about that call, not the core.
func credCoreUnreachable(err error) bool {
	if errors.Is(err, context.DeadlineExceeded) || errors.Is(err, context.Canceled) {
		return true
	}
	var u *credgate.Unavailable
	if errors.As(err, &u) {
		switch u.Status {
		case 0, http.StatusBadGateway, http.StatusServiceUnavailable, http.StatusGatewayTimeout:
			return true
		}
	}
	return false
}

// pushDocsWire tells the core docs at version v: every key whose body differs
// from what the core holds, and drops what the hub no longer has.
func (s *Server) pushDocsWire(ctx context.Context, docs CredDocs, v int64) wireResult {
	r := wireResult{refused: map[string]string{}}
	staleAt := func(cur int64) {
		if cur > r.stale {
			r.stale = cur
		}
	}
	for _, half := range s.credHalves(docs) {
		have, err := half.stamps(ctx)
		if err != nil {
			r.down = fmt.Errorf("%s stamps: %w", half.name, err)
			return r
		}
		keys := make([]string, 0, len(half.want))
		for k := range half.want {
			keys = append(keys, k)
		}
		sort.Strings(keys)
		// one call at a time, each its own outcome
		call := func(op, k string, do func() error) bool {
			if err := ctx.Err(); err != nil {
				r.down = fmt.Errorf("%s %s documents: %w", op, half.name, err)
				return false
			}
			err := do()
			switch {
			case err == nil:
			case errors.Is(err, corestore.ErrStaleDoc):
				staleAt(v)
			case credCoreUnreachable(err):
				r.down = fmt.Errorf("%s %s documents: %w", op, half.name, err)
				return false
			default:
				r.refused[half.name+" "+k] = err.Error()
			}
			return true
		}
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
			if !call("push", k, func() error { _, err := half.push(ctx, k, []byte(body), v); return err }) {
				return r
			}
		}
		for k, st := range have {
			if _, ok := half.want[k]; ok {
				continue
			}
			if st.Version >= v {
				staleAt(st.Version) // a document as new as this read: not this pass's to drop
				continue
			}
			if !call("drop", k, func() error { _, err := half.drop(ctx, k, v); return err }) {
				return r
			}
		}
	}
	return r
}

// credHalf is one of the core's two document tables, as the hub calls it.
type credHalf struct {
	name     string
	want     map[string]string
	stamps   func(context.Context) (map[string]credgate.DocStamp, error)
	stampsOf func(context.Context, []string) (map[string]credgate.DocStamp, error)
	push     func(context.Context, string, []byte, int64) (bool, error)
	drop     func(context.Context, string, int64) (bool, error)
}

func (s *Server) credHalves(docs CredDocs) []credHalf {
	r := s.CredRemote
	return []credHalf{
		{"policy", docs.Policies, r.PolicyStamps, r.PolicyStampsOf, r.PushPolicy, r.DropPolicy},
		{"budget", docs.Budgets, r.BudgetStamps, r.BudgetStampsOf, r.PushBudget, r.DropBudget},
	}
}

// refusedWords lists refused keys for a log line, sorted.
func refusedWords(refused map[string]string) string {
	keys := make([]string, 0, len(refused))
	for k := range refused {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	parts := make([]string, 0, len(keys))
	for _, k := range keys {
		parts = append(parts, k+" ("+refused[k]+")")
	}
	return strings.Join(parts, ", ")
}

// credPushState is the pusher's bookkeeping on this replica.
type credPushState struct {
	mu        sync.Mutex
	failRun   int       // background passes failed in a row
	failFrom  time.Time // when that run began
	pending   time.Time // the oldest change this replica saw that no good pass has carried yet
	lastGood  time.Time
	lastError string
	down      bool              // the last pass failed because the core did not answer
	refused   map[string]string // the keys the last good pass's core refused
	seqOK     bool              // CredRemoteInit ran
	fullOK    bool              // a whole pass went through with nothing refused: fullSeq holds
	fullSeq   int64             // the version it pushed at
}

// carried records a whole pass that went through.
func (p *credPushState) carried(seq int64) {
	p.mu.Lock()
	if !p.fullOK || seq > p.fullSeq {
		p.fullOK, p.fullSeq = true, seq
	}
	p.mu.Unlock()
}

// fullAt: a whole pass carried every document at seq ≥ v.
func (p *credPushState) fullAt(v int64) bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.fullOK && p.fullSeq >= v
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
// after a run says so once. A pass whose only trouble is keys the core
// refused is a good pass: the keys are kept (CredPushStatus.Refused) and
// logged when they change. started: when the pass began; a change seen after
// it stays pending.
func (p *credPushState) outcome(refused map[string]string, err error, started, now time.Time, genAtStart, genNow uint64) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if err == nil {
		if p.failRun > 0 {
			log.Printf("credgate push: the core took the documents again after %d failed pushes (since %s)",
				p.failRun, p.failFrom.UTC().Format(time.RFC3339))
		}
		if !sameKeys(p.refused, refused) {
			if len(refused) > 0 {
				log.Printf("WARNING credgate push: the core refused %d document(s), the others went through: %s", len(refused), refusedWords(refused))
			} else if len(p.refused) > 0 {
				log.Printf("credgate push: the core takes every document again")
			}
		}
		p.failRun, p.lastGood, p.lastError, p.down, p.refused = 0, now, "", false, refused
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
	var cd *credDown
	p.down = errors.As(err, &cd)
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

func sameKeys(a, b map[string]string) bool {
	if len(a) != len(b) {
		return false
	}
	for k := range a {
		if _, ok := b[k]; !ok {
			return false
		}
	}
	return true
}

// CredPushStatus is what /healthz says of the pusher on a remote hub.
type CredPushStatus struct {
	Failures int           // background passes failed in a row (the core unreachable, or the hub's own read)
	Refused  int           // documents the core refuses: at the last good pass, or an ensure's within credRefusedTTL
	Behind   time.Duration // how long the oldest change not yet carried has waited (0: none)
	LastGood time.Time
}

// CredPushState reads the pusher's bookkeeping.
func (s *Server) CredPushState(now time.Time) CredPushStatus {
	p := &s.credPushed
	p.mu.Lock()
	st := CredPushStatus{Failures: p.failRun, LastGood: p.lastGood}
	if !p.pending.IsZero() {
		st.Behind = now.Sub(p.pending)
	}
	p.mu.Unlock()
	st.Refused = len(s.credRefusedNow(now)) // the pusher's and the ensures'
	return st
}

// credCoreDown: on a remote hub, the pusher's last background pass could not
// reach the core (svcDispatch holds new service runs meanwhile). A key the
// core refused is not the core being down.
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
// how many background pushes failed in a row, how many documents the core
// refused, and how long the oldest change not yet on the core has waited —
// counts, never a document or its key.
func (s *Server) credPushHealth(body map[string]string, now time.Time) {
	if s.CredRemote == nil {
		return
	}
	st := s.CredPushState(now)
	body["credgate_push"] = "ok"
	if st.Failures > 0 || st.Refused > 0 || st.Behind > CredPushEvery {
		body["credgate_push"] = "behind"
	}
	body["credgate_push_failures"] = strconv.Itoa(st.Failures)
	body["credgate_push_refused"] = strconv.Itoa(st.Refused)
	body["credgate_push_behind_s"] = strconv.Itoa(int(st.Behind / time.Second))
}

// credPushDebounce gathers the writes of one burst into one pass.
const credPushDebounce = 50 * time.Millisecond

// RunCredPush is the pusher (remote only): a pass soon after a write on this
// replica wakes it (store.CredDocsWake — every writer of the documents'
// tables, TestCredDocsWritesWakeThePusher — gathered for credPushDebounce), a
// whole reconcile every CredPushEvery. A pass's calls to the core are bounded
// by credPushTimeout, its translation by CredPushEvery (F5). Only a pass that failed — the core did not answer, or the
// hub could not read its own state — waits before the next: 1 s, doubling to
// CredPushEvery; a wake meanwhile is kept and carried by the pass that ends
// the wait (no retry storm against a core that is down). A key the core
// refuses is not a failure and waits for nothing. No request ever waits for
// it.
func (s *Server) RunCredPush(ctx context.Context) {
	if s.CredRemote == nil {
		return
	}
	t := time.NewTicker(CredPushEvery)
	defer t.Stop()
	wake := s.Store.CredDocsWake()
	backoff := time.Second
	for {
		started := time.Now()
		genAtStart := s.Store.CredDocsGen()
		pctx, cancel := context.WithTimeout(ctx, CredPushEvery)
		refused, err := s.pushPass(pctx)
		cancel()
		if ctx.Err() != nil {
			return
		}
		s.credPushed.outcome(refused, err, started, time.Now(), genAtStart, s.Store.CredDocsGen())
		if err != nil {
			hold := time.After(backoff)
			backoff = min(2*backoff, CredPushEvery)
			for waiting := true; waiting; {
				select {
				case <-ctx.Done():
					return
				case <-hold:
					waiting = false
				case <-wake:
					s.credPushed.saw(time.Now()) // carried by the pass that ends the wait
				}
			}
			continue
		}
		backoff = time.Second
		select {
		case <-ctx.Done():
			return
		case <-t.C:
		case <-wake:
			s.credPushed.saw(time.Now())
			select {
			case <-ctx.Done():
				return
			case <-time.After(credPushDebounce):
			}
		}
	}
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
	if err := s.CredRemoteInit(); err != nil {
		log.Printf("credgate push: version table: %v (a pass makes sure again)", err)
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
		beforeDocs, berr := s.credPushDocsFrom(r.Context(), before)
		bw := &bufferedWriter{h: http.Header{}}
		next.ServeHTTP(bw, r)
		if bw.status >= 200 && bw.status < 300 {
			if err := s.pushForWrite(r.Context(), r.URL.Path, beforeDocs, berr); err != nil {
				log.Printf("credgate push after %s: %v — undoing the write", r.URL.Path, err)
				s.undoSettings(before)
				writeJSON(w, http.StatusServiceUnavailable, map[string]string{"error": CredgatePushFailed,
					"message": "the credential gateway core did not take the change, so it was not made (the hub's log says why)"})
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

// pushForWrite is the gate's push: an error when the core could not be
// reached, or refused a document this write changed (one whose translation
// differs from before the write; every refused one when the before could not
// be translated). A refused document the write did not touch is logged and
// counted, never this write's failure (#5881 review round 5, F3).
func (s *Server) pushForWrite(ctx context.Context, path string, before CredDocs, berr error) error {
	refused, err := s.pushPass(ctx)
	if err != nil || len(refused) == 0 {
		return err
	}
	touched := refused
	if berr == nil {
		after, err := s.CredPushDocs(time.Now())
		if err == nil {
			touched = credRefusedTouched(refused, before, after)
		}
	}
	if len(touched) > 0 {
		return fmt.Errorf("the core refused %d document(s) this write changed: %s", len(touched), refusedWords(touched))
	}
	log.Printf("credgate push after %s: the core refused %d document(s) this write did not change: %s", path, len(refused), refusedWords(refused))
	return nil
}

// credRefusedTouched is the refused documents ("<half> <key>") whose
// translation differs between before and after.
func credRefusedTouched(refused map[string]string, before, after CredDocs) map[string]string {
	out := map[string]string{}
	for hk, why := range refused {
		half, k, _ := strings.Cut(hk, " ")
		b, a := before.Policies, after.Policies
		if half == "budget" {
			b, a = before.Budgets, after.Budgets
		}
		bv, bok := b[k]
		av, aok := a[k]
		if bok != aok || bv != av {
			out[hk] = why
		}
	}
	return out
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
