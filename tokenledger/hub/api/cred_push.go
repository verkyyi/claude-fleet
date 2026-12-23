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
	"sync/atomic"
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
	return s.credPushDocsCtx(context.Background())
}

// credPushDocsCtx is CredPushDocs bounded by ctx (the hold pass's, L7 of
// #5896's second review: a translation that outlives its pass stops).
func (s *Server) credPushDocsCtx(ctx context.Context) (CredDocs, error) {
	settings, err := s.Store.FleetSettingsNow()
	if err != nil {
		return CredDocs{}, err
	}
	return s.credPushDocsFrom(ctx, settings)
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
	s.credPushed.translations.Add(1)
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
		personBudgetDocs(settings, budgets, pid, p.Org, d.Budgets, s.tmTrialBuyLink())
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
func personBudgetDocs(settings map[string]string, budgets map[string]PersonBudget, pid, org string, out map[string]string, buy string) {
	l, trial := memberLimitsOf(settings, pid)
	out["p:"+pid] = jsonText(personBudgetWords(personBudgetDoc(pid, budgets[pid], l, trial), buy))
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
		svc, err := s.svcStandingDoc(pid)
		if err != nil {
			return credgate.PrincipalPolicy{}, err
		}
		doc.Service = svc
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

// svcStandingDoc is a service's standing as its pushed document carries it
// (credgate.ServiceStanding): enabled, and its tokens' prefixes with their
// ends — what a remote core holds a standing pass the hub minted to, as
// svcStandingRevoked does here. nil: no such service (the core then holds
// none of its passes). Only the prefix, never the token or its hash.
func (s *Server) svcStandingDoc(pid string) (*credgate.ServiceStanding, error) {
	p, err := s.Store.SvcPrincipal(pid)
	if errors.Is(err, store.ErrNoSvcPrincipal) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	toks, err := s.Store.SvcTokens(pid)
	if err != nil {
		return nil, err
	}
	out := &credgate.ServiceStanding{Enabled: p.Enabled}
	// A token that ended (revoked, or expired) longer than a pass lives
	// before the service's latest token event is left out: every pass it
	// minted has ended too, and a prefix the document lacks is refused
	// («gone») as an ended one is — so the document does not grow with every
	// token a service ever had (#5924 review). The cut is the database's own
	// times, never the clock: the same rows give the same document.
	var latest time.Time
	for _, t := range toks {
		if t.Created.After(latest) {
			latest = t.Created
		}
		if t.RevokedAt != nil && t.RevokedAt.After(latest) {
			latest = *t.RevokedAt
		}
	}
	cut := latest.Add(-SessionCredTTL)
	for _, t := range toks {
		if t.Principal != p.ID {
			continue
		}
		if end := svcTokenEnd(t); end != nil && end.Before(cut) {
			continue
		}
		if out.Tokens == nil {
			out.Tokens = map[string]credgate.ServiceToken{}
		}
		out.Tokens[t.Prefix] = credgate.ServiceToken{Expires: utcTime(t.Expires), Revoked: utcTime(t.RevokedAt)}
	}
	return out, nil
}

// svcTokenEnd is when t stopped opening the door (its revocation, else its
// expiry), nil while it may still.
func svcTokenEnd(t store.SvcToken) *time.Time {
	if t.RevokedAt != nil {
		return t.RevokedAt
	}
	return t.Expires
}

// utcTime is t in UTC to the second (nil stays nil): a document's text must
// not change with the database's time zone or its sub-second digits.
func utcTime(t *time.Time) *time.Time {
	if t == nil {
		return nil
	}
	u := t.UTC().Truncate(time.Second)
	return &u
}

// The lines a refusal says, as the hub's own budget code writes them
// (budgetMessage, applyMemberLimits, orgBudgetState, svcBudgetStateOf).
// buy as applyMemberLimits takes it: a spent trial is told what to buy and where.
func personBudgetWords(d credgate.BudgetDoc, buy string) credgate.BudgetDoc {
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
		if buy != "" {
			then := tmTrialBuyWords() + "：" + buy + "（" + PersonBudgetExceeded + "）"
			r.WordsWhy = map[string]string{
				"until":  "Tokenman 试用期已于 {until_cst} 结束。" + then,
				"tokens": "Tokenman 试用额度已用完（已用 {used_zh} / 上限 {limit_zh} tokens）。" + then,
				"usd":    "Tokenman 试用额度已用完（已用约 ${spent_usd} / 上限 ${limit_usd}）。" + then,
			}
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
	// the refusals' shared clock (M1): the same table rule as the version's,
	// the same retry (R6)
	for try := 0; try < 3; try++ {
		if err = s.Store.EnsureCredRefused(); err == nil {
			break
		}
		time.Sleep(100 * time.Millisecond)
	}
	if err != nil {
		return err
	}
	// the ForgetPass calls the core missed (L11): the same rule, the same retry
	for try := 0; try < 3; try++ {
		if err = s.Store.EnsureCredForget(); err == nil {
			break
		}
		time.Sleep(100 * time.Millisecond)
	}
	if err != nil {
		return err
	}
	s.credEnsured.mu.Lock()
	s.credEnsured.lift = s.credHoldLiftLater
	s.credEnsured.mu.Unlock()
	if err := s.credEnsured.useDB(s.Store); err != nil {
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
	case credgateEventsCursor, credgateRetireCursor, podChannelStateKey, releaseHoldKey, credgateQuotaEveryKey:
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
	out, err := s.pushPassOut(ctx)
	return out.refused, err
}

// passOut is one pass's word: each key the core refused ("<half> <key>" →
// why) and the body it refused (its sha; "" for a drop).
type passOut struct {
	refused    map[string]string
	refusedSHA map[string]string
}

func (s *Server) pushPassOut(ctx context.Context) (passOut, error) {
	if err := s.CredRemoteInit(); err != nil {
		return passOut{}, fmt.Errorf("version table: %w", err)
	}
	// the calls to the core run on clocks of their own (credPushTimeout
	// each), never what the translation left of the pass's (L5): a
	// translation that used it all is a slow translation, not the core down;
	// the pass's caller cancelling, or the process stopping, still stops
	// them, and all of them together get credWireMax (L-5)
	wctx, release := s.credWireContext(ctx)
	defer release()
	atLeast := int64(0)
	var res wireResult
	for try := 0; try < credPushTries; try++ {
		if err := ctx.Err(); err != nil {
			return passOut{}, err
		}
		var seq int64
		var err error
		read := time.Now()
		if atLeast > 0 {
			seq, err = s.Store.BumpCredDocsSeq(atLeast)
		} else {
			seq, err = s.Store.CredDocsSeq()
		}
		if err != nil {
			return passOut{}, fmt.Errorf("version: %w", err)
		}
		// the version counter below a version this replica read before:
		// the database went back under it (a restore; #5916 review M-F1) —
		// nothing it remembers of the core holds any more
		s.credCounterBack(ctx, seq)
		s.credPushed.noteSeq(seq)
		settings, err := s.Store.FleetSettingsNow()
		if err != nil {
			return passOut{}, fmt.Errorf("translate: %w", err)
		}
		t0 := time.Now()
		docs, err := s.credPushDocsFrom(ctx, settings)
		if err != nil {
			return passOut{}, fmt.Errorf("translate: %w", err) // slow is not the core down
		}
		if took := time.Since(t0); took > credPushTimeout {
			log.Printf("credgate push: the translation took %s (%d documents)", took.Round(time.Millisecond), len(docs.Policies)+len(docs.Budgets))
		}
		// a pass at this version that went through BEFORE this one began
		// writing: one finishing alongside (a gate's and the pusher's, both
		// reading seq) is no sign the core lost anything (L-4)
		earlier := s.credPushed.passedAt(seq)
		res = s.pushDocsWire(wctx, docs, seq)
		if res.down != nil {
			s.credForgetSeen()
			return passOut{}, &credDown{res.down}
		}
		if res.wrote > 0 && earlier {
			// the core did not hold what a pass at this very version left on
			// it — it came back empty or from an older copy: what this replica
			// remembers of it (a whole pass, each key set's ensure) is not to
			// be trusted until it is confirmed again (L2)
			log.Printf("credgate push: the core lost %d document(s) since the last pass at version %d — this replica asks it again", res.wrote, seq)
			s.credForgetSeen()
		}
		if res.stale == 0 && len(res.ingress) > 0 {
			// keys what stands in front of the core answered for (H1 of
			// #5900's second review): the pass is still a pass for every
			// other key — its word applied (passSaw), holds added and
			// written back after it — and fails only to be counted. Such a
			// key is unknown until it has been so for the window; past it,
			// it is refused from when the ingress began: the core never
			// sees the write, and a tightening it carries must reach the
			// live passes (the hub cannot tell a tightening from a
			// loosening by its body — the safer side, held)
			since := s.credPushed.sawIngress(res.ingress, read, time.Now(), s.credRefusedWindow())
			refused := make(map[string]string, len(res.refused)+len(res.ingress))
			for hk, why := range res.refused {
				refused[hk] = why
				// the pass fails (credIngress), so the pusher's own record of
				// what it saw refused (credPushed.refused) is not updated: the
				// ensures' record carries these meanwhile (credRefusedNow —
				// the alert and /healthz count them)
				s.credEnsured.refuse(hk, res.refusedSHA[hk], why, time.Now())
			}
			unknown := map[string]bool{}
			window := s.credRefusedWindow()
			for hk, st := range res.ingress {
				if t := since[hk]; time.Since(t) > window {
					why := fmt.Sprintf("answered %d by what stands in front of the core since %s", st, t.UTC().Format(time.RFC3339))
					s.credEnsured.refuse(hk, "", why, t)
					refused[hk] = why
				} else {
					unknown[hk] = true
				}
			}
			s.credPushed.sawRefused(res.refusedSHA, read)
			s.credEnsured.passSaw(refused, read, time.Now(), unknown)
			return passOut{res.refused, res.refusedSHA}, &credIngress{res.ingress}
		}
		if res.stale == 0 {
			s.credPushed.sawIngress(nil, read, time.Now(), s.credRefusedWindow())
		}
		if res.stale == 0 {
			s.credPushed.passed(seq)
			s.credPushed.carried(seq, res.refused)
			s.credPushed.sawRefused(res.refusedSHA, read)
			s.credEnsured.passSaw(res.refused, read, time.Now(), nil)
			return passOut{res.refused, res.refusedSHA}, nil
		}
		atLeast = res.stale + 1
	}
	s.credForgetSeen()
	return passOut{res.refused, res.refusedSHA}, errors.New("the core kept holding newer documents than this replica read")
}

// credWireMax is all the time a pass's calls to the core get together — the
// gate holds its lock across them (L-5).
const credWireMax = 2 * time.Minute

// credWireContext is a pass's calls' context: not ctx's deadline (each call
// takes its own credPushTimeout, pushDocsWire) but credWireMax in all; ctx
// being cancelled cancels it, and so does the process stopping
// (RunCredPush's context) — even after ctx's own deadline went by.
func (s *Server) credWireContext(ctx context.Context) (context.Context, func()) {
	wctx, cancel := context.WithTimeout(s.credPushed.baseCtx(), credWireMax)
	stop := context.AfterFunc(ctx, func() {
		if errors.Is(ctx.Err(), context.Canceled) {
			cancel()
		}
	})
	return wctx, func() { stop(); cancel() }
}

// credForgetSeen drops what this replica remembers the core holding — a
// whole pass's version and each key set's ensure (L2): the next call asks
// the core again. A failed pass, and a pass that found the core without what
// a pass at the same version left there, call it.
func (s *Server) credForgetSeen() {
	p := &s.credPushed
	p.mu.Lock()
	p.fullOK, p.fullRefused, p.floors, p.floorAsk, p.maxSeq = false, nil, nil, nil, 0
	p.mu.Unlock()
	e := &s.credEnsured
	e.mu.Lock()
	if len(e.done) > 0 {
		e.done = map[string]*credEnsuredDocs{}
	}
	e.mu.Unlock()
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
	stale      int64
	down       error
	refused    map[string]string
	refusedSHA map[string]string // the body refused: its sha, "" for a drop
	wrote      int               // pushes and drops the core took
	// ingress: each key what stands in front of the core answered for, with
	// a 4xx and no core code — skipped, the pass goes on (credIngressRefused)
	ingress map[string]int
}

// credIngressRefused: one document answered with a 4xx that carries no core
// code — an ingress or a WAF in front of the core, not the core (a timeout
// or a rate limit, 408 / 429, is the core's way being unwell, no answer). It
// is neither a refusal (no clock, no hold) nor the core down: the pass skips
// that key and goes on (medium 1 of #5900's review: a WAF rule on one body
// used to stop every pass at it, and with no good pass no hold was renewed).
func credIngressRefused(err error) bool {
	var u *credgate.Unavailable
	if !errors.As(err, &u) || u.Code != "" {
		return false
	}
	return u.Status >= 400 && u.Status < 500 && u.Status != http.StatusRequestTimeout && u.Status != http.StatusTooManyRequests
}

// credIngress is a pass that reached the core but had keys answered by what
// stands in front of it: not a good pass (no passSaw, no new hold), not the
// core down either (the holds already asserted are renewed).
type credIngress struct{ keys map[string]int }

func (e *credIngress) Error() string {
	keys := make([]string, 0, len(e.keys))
	for k := range e.keys {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	parts := make([]string, 0, len(keys))
	for _, k := range keys {
		parts = append(parts, fmt.Sprintf("%s (%d)", k, e.keys[k]))
	}
	return fmt.Sprintf("%d document(s) answered by what stands in front of the core, not the core: %s", len(keys), strings.Join(parts, ", "))
}

// credReached: a pass's error leaves the core reachable (nil, or only keys
// an ingress answered for).
func credReached(err error) bool {
	var ci *credIngress
	return err == nil || errors.As(err, &ci)
}

// credCoreUnreachable: err is a call that got no verdict from the core on
// that document — the transport failed, timed out or was cancelled; what
// stands in front of the core answered for it (502 · 503 · 504, an ingress's
// 413); or the core answered as a core that is not well (401 / 403 — the hub
// is not let in; 429, its replay table full; a 5xx; an error it encoded that
// is not a verdict, its storage failing). All of these are the core giving no
// answer, never a refusal of the key (M2 of #5896's review: they once counted
// as refusals and fed the M1 clock). Only credKeyRefused is a refusal; a
// stale document (corestore.ErrStaleDoc) is neither.
func credCoreUnreachable(err error) bool {
	return err != nil && !errors.Is(err, corestore.ErrStaleDoc) && !credKeyRefused(err)
}

// credKeyRefused: the core refused this one document — its own 400 for
// arguments it will not take (code "args": an empty or too-long key, an
// empty body, a version too far past its clock; code "body": a request it
// cannot read), or its own 413 for a body over its limit (code "body"). A
// 400 or a 413 without the core's code is what stands in front of it — an
// ingress, a WAF — and is no answer (L1 of #5896's second review).
func credKeyRefused(err error) bool {
	var u *credgate.Unavailable
	if errors.As(err, &u) {
		switch u.Status {
		case http.StatusBadRequest:
			return u.Code == "args" || u.Code == "body"
		case http.StatusRequestEntityTooLarge:
			return u.Code == "body"
		}
		return false
	}
	var r *credgate.Refusal
	if errors.As(err, &r) {
		return r.Status == http.StatusBadRequest
	}
	return false
}

// pushDocsWire tells the core docs at version v: every key whose body differs
// from what the core holds, and drops what the hub no longer has.
func (s *Server) pushDocsWire(ctx context.Context, docs CredDocs, v int64) wireResult {
	r := wireResult{refused: map[string]string{}, refusedSHA: map[string]string{}, ingress: map[string]int{}}
	ceil := credVersionCeil()
	staleAt := func(cur int64) {
		if cur > ceil {
			// a version no hub counter can have reached: a core answering
			// nonsense is never followed there (#5918 review) — one version
			// on, as before M-F1
			log.Printf("WARNING credgate push: the core answered version %d, past this hub's clock — not followed", cur)
			cur = v
		}
		if cur > r.stale {
			r.stale = cur
		}
	}
	for _, half := range s.credHalves(docs) {
		sctx, cancel := context.WithTimeout(ctx, credPushTimeout)
		have, err := half.stamps(sctx)
		cancel()
		if err != nil {
			r.down = fmt.Errorf("%s stamps: %w", half.name, err)
			return r
		}
		keys := make([]string, 0, len(half.want))
		for k := range half.want {
			keys = append(keys, k)
		}
		sort.Strings(keys)
		// floorAt: a push or a drop the stamps did not explain was refused
		// as stale — the table's floor is above v when the hub's counter
		// went back (a database restored from a backup) or a caller set it
		// ahead (#5916 review M-F1). Asked once a half; the pass then reads
		// again past it instead of one version higher a try.
		floorAsked, floorSeen := false, v
		floorAt := func() int64 {
			if floorAsked || s.credPushed.bumpOff(time.Now()) {
				return floorSeen
			}
			floorAsked = true
			// a READ (0: nothing written) — this pass has not carried every
			// document at v yet, and only that raises the floor (#5918
			// review 2, second review G-a)
			fctx, cancel := context.WithTimeout(ctx, credPushTimeout)
			f, err := s.credFloorRead(fctx, half)
			cancel()
			switch {
			case err == nil && f > v:
				s.credFloorAhead(ctx, half.name, f, v)
				floorSeen = f
			case credBumpUnsupported(err):
				s.credPushed.bumpUnsupported(time.Now())
			}
			return floorSeen
		}
		// one call at a time, each its own outcome
		call := func(op, k, sha string, do func(context.Context) error) bool {
			if err := ctx.Err(); err != nil {
				r.down = fmt.Errorf("%s %s documents: %w", op, half.name, err)
				return false
			}
			cctx, cancel := context.WithTimeout(ctx, credPushTimeout)
			err := do(cctx)
			cancel()
			switch {
			case err == nil:
				r.wrote++
			case errors.Is(err, corestore.ErrStaleDoc):
				staleAt(floorAt())
			case credIngressRefused(err):
				var u *credgate.Unavailable
				errors.As(err, &u)
				r.ingress[half.name+" "+k] = u.Status
			case credCoreUnreachable(err):
				r.down = fmt.Errorf("%s %s documents: %w", op, half.name, err)
				return false
			default:
				r.refused[half.name+" "+k] = err.Error()
				r.refusedSHA[half.name+" "+k] = sha
			}
			return true
		}
		push := func(k string) bool {
			body := half.want[k]
			return call("push", k, docSHA(body), func(c context.Context) error { _, err := half.push(c, k, []byte(body), v); return err })
		}
		drop := func(k string) bool {
			return call("drop", k, "", func(c context.Context) error { _, err := half.drop(c, k, v); return err })
		}
		// trusted: the keys this pass left as the core holds them — the same
		// text (at any version), or a read as new as this one
		trusted := map[string]bool{}
		for _, k := range keys {
			body := half.want[k]
			st, held := have[k]
			if held && st.SHA == docSHA(body) {
				trusted[k] = true
				continue
			}
			if held && st.Version >= v {
				staleAt(st.Version) // told by a pass that read later
				continue
			}
			if !push(k) {
				return r
			}
		}
		for k, st := range have {
			if _, ok := half.want[k]; ok {
				continue
			}
			if st.Version >= v {
				staleAt(st.Version) // a document as new as this read: not this pass's to drop
				trusted[k] = true
				continue
			}
			if !drop(k) {
				return r
			}
		}
		if r.stale > 0 {
			continue // read again at a newer version: that pass sets the floor
		}
		// L1: what this pass trusted may have been replaced meanwhile by a
		// push or a drop another replica read earlier, still in the air. The
		// table's floor goes to v — from now on the core refuses any write
		// read before it — and what the core holds is read once more: a key
		// that no longer holds this read's text below v is pushed (or
		// dropped) again. After the floor nothing older can land, so this
		// look is the last one needed. Once per version per table.
		if !s.credPushed.floorAskDue(half.name, v) || s.credPushed.bumpOff(time.Now()) {
			continue
		}
		// neither the floor nor the look after it is ever the pass failing:
		// on any trouble the pass is what it was before L1 (trusted as the
		// core holds it) and the floor is set again next pass
		fctx, cancel := context.WithTimeout(ctx, credPushTimeout)
		f, err := half.floor(fctx, v)
		cancel()
		switch {
		case err == nil && f > v:
			// the core's floor is above this read (M-F1): read again past it
			s.credFloorAhead(ctx, half.name, f, v)
			staleAt(f)
			continue
		case err == nil:
		case credBumpUnsupported(err):
			s.credPushed.bumpUnsupported(time.Now())
			continue
		default:
			log.Printf("credgate push: %s floor at %d: %v — trusted as before, set again next pass", half.name, v, err)
			continue
		}
		sctx, cancel = context.WithTimeout(ctx, credPushTimeout)
		again, err := half.stamps(sctx)
		cancel()
		if err != nil {
			log.Printf("credgate push: %s stamps after the floor: %v — looked at again next pass", half.name, err)
			continue
		}
		for _, k := range keys {
			if !trusted[k] {
				continue
			}
			st, held := again[k]
			if held && (st.SHA == docSHA(half.want[k]) || st.Version >= v) {
				continue
			}
			if !push(k) {
				return r
			}
		}
		for k, st := range again {
			if _, ok := half.want[k]; ok || st.Version >= v {
				continue
			}
			if _, was := have[k]; was && !trusted[k] {
				continue // this pass dropped it already
			}
			if !drop(k) {
				return r
			}
		}
		if r.stale == 0 {
			// what the core set, and v asked: a floor capped below v (more
			// than credgate.FloorAhead above what the table holds) is not v
			// — the ensure keeps bumping that table (#5918 second review
			// G-c) — but this pass's ask at v is done: asked again when the
			// version moves, not every pass (#5919 review)
			s.credPushed.floorSet(half.name, f, v)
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
	bump     func(context.Context, []credgate.DocBump) (map[string]int, error)
	floor    func(context.Context, int64) (int64, error)
}

// credBumpDocs raises the documents of one ensure's key set that the core
// holds with the text the hub translated, at an older version, to this read's
// (credgate.DocBump: L1 of #5896's second review). The pass covers every key
// with one floor per table (pushDocsWire); an ensure runs between passes and
// raises only its own few, and only when this replica's floor for that table
// is below its read (needsFloor) — otherwise nothing read before it can land
// any more. One call per StampsMaxKeys keys, each on credBumpTimeout. It
// answers each key's word (credgate.BumpOther: the core does not hold that
// text — the caller pushes it; BumpNewer: it holds a read as new;
// BumpRaised). A key with no word is trusted as before — a bump is never a
// refusal and never the core not answering: a timeout, an error, a core
// older than the route (404: remembered for credBumpOldFor, logged once) are
// a log line, and the call goes on as it did before L1.
func (s *Server) credBumpDocs(ctx context.Context, half credHalf, bumps []credgate.DocBump) map[string]int {
	words := make(map[string]int, len(bumps))
	if len(bumps) == 0 || s.credPushed.bumpOff(time.Now()) {
		return words
	}
	for len(bumps) > 0 {
		chunk := bumps
		if len(chunk) > credgate.StampsMaxKeys {
			chunk = chunk[:credgate.StampsMaxKeys]
		}
		bumps = bumps[len(chunk):]
		if ctx.Err() != nil {
			return words
		}
		cctx, cancel := context.WithTimeout(ctx, credBumpTimeout)
		got, err := half.bump(cctx, chunk)
		cancel()
		switch {
		case err == nil:
			for _, b := range chunk {
				if w, ok := got[b.Key]; ok {
					words[b.Key] = w
				} else {
					words[b.Key] = credgate.BumpOther
				}
			}
		case credBumpUnsupported(err):
			s.credPushed.bumpUnsupported(time.Now())
			return words
		default:
			log.Printf("credgate push: bump %s documents: %v — trusted as before this time", half.name, err)
			return words
		}
	}
	return words
}

// credVersionAhead is how far past the hub's clock (UnixMicro) a version the
// core answers — a document's, a floor — may run before the hub refuses to
// follow it: the core itself holds every version to its clock + an hour
// (server.MaxVersionAhead), and the hub's counter starts at the clock and
// moves by one a write. A core answering more is broken or not the core.
const credVersionAhead = 2 * time.Hour

func credVersionCeil() int64 { return time.Now().Add(credVersionAhead).UnixMicro() }

// credBumpTimeout bounds one bump call of an ensure: well inside the
// caller's credEnsureTimeout, so a slow core costs the bump, never the call.
const credBumpTimeout = 500 * time.Millisecond

// credBumpOldFor is how long a core that answered a floor or a bump 404 is
// not asked again (an older core: one 404 per pass and per slow ensure
// otherwise).
const credBumpOldFor = 10 * time.Minute

// bumpOff: a core without the floor / bump routes was seen lately.
func (p *credPushState) bumpOff(now time.Time) bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	return now.Before(p.noBumpUntil)
}

// bumpUnsupported remembers a 404 for credBumpOldFor; the WARNING is said
// once per such stretch.
func (p *credPushState) bumpUnsupported(now time.Time) {
	p.mu.Lock()
	say := !now.Before(p.noBumpUntil)
	p.noBumpUntil = now.Add(credBumpOldFor)
	p.mu.Unlock()
	if say {
		log.Printf("WARNING credgate push: the core has no floor / bump route (an older core: hub and core must run the same version) — a document it holds with the same text at an older version is trusted as before; asked again in %s", credBumpOldFor)
	}
}

// credBumpUnsupported: the core does not know the bump route (404 — an older
// core, or what stands in front of it).
func credBumpUnsupported(err error) bool {
	var u *credgate.Unavailable
	return errors.Is(err, credgate.ErrRemoteUnsupported) || errors.As(err, &u) && u.Status == http.StatusNotFound
}

func (s *Server) credHalves(docs CredDocs) []credHalf {
	r := s.CredRemote
	return []credHalf{
		{"policy", docs.Policies, r.PolicyStamps, r.PolicyStampsOf, r.PushPolicy, r.DropPolicy, r.PolicyBump, r.PolicyFloor},
		{"budget", docs.Budgets, r.BudgetStamps, r.BudgetStampsOf, r.PushBudget, r.DropBudget, r.BudgetBump, r.BudgetFloor},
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
	mu          sync.Mutex
	noBumpUntil time.Time // a core without the floor / bump routes: not asked until then (bumpUnsupported)
	// floors: the version each document table's floor was last set to by
	// this replica (needsFloor / floorSet); dropped with the rest of its
	// memory of the core (credForgetSeen)
	floors map[string]int64
	// floorAsk: the version each table's floor was last asked at by this
	// replica's pass (floorAskDue)
	floorAsk map[string]int64
	// floorReadAt1: the core refused a floor read at 0 (credFloorRead)
	floorReadAt1 atomic.Bool
	// maxSeq is the highest version this replica read (noteSeq): a read
	// below it is the database gone back (credCounterBack)
	maxSeq    int64
	failRun   int       // background passes failed in a row
	failFrom  time.Time // when that run began
	pending   time.Time // the oldest change this replica saw that no good pass has carried yet
	lastGood  time.Time
	lastError string
	down      bool              // the last pass failed because the core did not answer
	refused   map[string]string // the keys the last good pass's core refused
	seqOK     bool              // CredRemoteInit ran
	fullOK    bool              // a whole pass went through: fullSeq holds
	fullSeq   int64             // the version it pushed at
	// fullRefused: the keys that pass's core refused ("<half> <key>") — what
	// it did not carry. An ensure none of whose own documents is among them
	// takes the fast path all the same (L4); one with an own key refused
	// takes the slow path and answers it (credOwnRefused)
	fullRefused map[string]bool
	passOK      bool  // a pass went through (refused keys or not): passSeq holds
	passSeq     int64 // the highest version one went through at
	// refusedSHA: what the newest pass applied (by its read, refusedRead)
	// found the core refusing — each key's body; credAckWrite's before
	refusedSHA  map[string]string
	refusedRead time.Time
	base        context.Context // the process's (RunCredPush): stops a pass's calls
	// ingressSince: since when each key has been answered by what stands in
	// front of the core, pass after pass (sawIngress)
	ingressSince map[string]time.Time
	// ingressLast: the last pass failed only because of keys an ingress
	// answered (credIngress) — the core was reached (CredPushStatus.Ingress)
	ingressLast bool
	// ingressAt / otherFailAt: when a pass last failed on the ingress alone,
	// and when one last failed otherwise (the core not answering, the hub's
	// own side) — the alerts' hysteresis when the two alternate (#5912
	// review): zero after a good pass. sinceIngress / sinceOther count the
	// failed passes since each (the hold is by passes AND by time: a pass
	// with its backoff may take a minute)
	ingressAt, otherFailAt   time.Time
	sinceIngress, sinceOther int
	ingressRead              time.Time // the read of the pass ingressSince is as of: an older one changes nothing
	// ingressLogged: when each ingress key was last logged, and whether as
	// the WARNING (credIngressLogDue: one line a key per credIngressLogEvery)
	ingressLogged map[string]ingressLogged
	// translations counts whole translations (credPushDocsFrom): what a
	// request refused before its handler must not cost (tests, M-c)
	translations atomic.Int64
}

// sawIngress records which keys a pass that went through had answered by
// what stands in front of the core: one line each, a WARNING once a key has
// been so for longer than window (its pass fails each time, so
// credgate_push_failures counts it and the error names it).
//
// A pass that read before the latest one recorded here changes nothing (as
// passSaw: a gate's pass and the pusher's may land out of order — a late
// good one used to clear a clock the ingress still ran): it is answered with
// the clocks as they stand, and a key with none is as new (now: unknown for
// the window). The clocks are this replica's memory — a restart starts them
// again (CRED-GATEWAY.md §5.8).
func (p *credPushState) sawIngress(m map[string]int, read, now time.Time, window time.Duration) map[string]time.Time {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.ingressSince == nil {
		p.ingressSince = map[string]time.Time{}
	}
	if read.Before(p.ingressRead) {
		out := make(map[string]time.Time, len(m))
		for hk := range m {
			if t, ok := p.ingressSince[hk]; ok {
				out[hk] = t
			} else {
				out[hk] = now
			}
		}
		return out
	}
	p.ingressRead = read
	for hk := range p.ingressSince {
		if _, still := m[hk]; !still {
			delete(p.ingressSince, hk)
			delete(p.ingressLogged, hk)
		}
	}
	keys := make([]string, 0, len(m))
	for hk := range m {
		keys = append(keys, hk)
	}
	sort.Strings(keys)
	for _, hk := range keys {
		since, ok := p.ingressSince[hk]
		if !ok {
			since = now
			p.ingressSince[hk] = now
		}
		age := now.Sub(since)
		if !p.credIngressLogDue(hk, age > window, now) {
			continue
		}
		if age > window {
			log.Printf("WARNING credgate push: %s answered %d by what stands in front of the core (no core code) for %s — the core never sees it; look at the ingress / WAF", hk, m[hk], age.Round(time.Second))
		} else {
			log.Printf("credgate push: %s answered %d by what stands in front of the core (no core code) — skipped this pass", hk, m[hk])
		}
	}
	out := make(map[string]time.Time, len(m))
	for hk := range m {
		out[hk] = p.ingressSince[hk]
	}
	return out
}

// sawRefused records a pass's refusals unless a newer read did already.
func (p *credPushState) sawRefused(m map[string]string, read time.Time) {
	p.mu.Lock()
	if !read.Before(p.refusedRead) {
		p.refusedSHA, p.refusedRead = m, read
	}
	p.mu.Unlock()
}

func (p *credPushState) baseCtx() context.Context {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.base == nil {
		return context.Background()
	}
	return p.base
}

// passed records a pass that went through at seq.
func (p *credPushState) passed(seq int64) {
	p.mu.Lock()
	if !p.passOK || seq > p.passSeq {
		p.passOK, p.passSeq = true, seq
	}
	p.mu.Unlock()
}

// passedAt: a pass already went through at seq or later.
func (p *credPushState) passedAt(seq int64) bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.passOK && p.passSeq >= seq
}

// needsFloor: the floor this replica saw the core set for half is below v
// — what the ensure's bump asks (a floor capped below v covers nothing up
// to v; #5918 second review G-c).
func (p *credPushState) needsFloor(half string, v int64) bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.floors[half] < v
}

// floorAskDue: this replica's pass has not yet asked half's floor at v or
// later — what the pass's floor step asks: a table the core capped is asked
// again when the version moves, not on every pass at the same v (#5919
// review).
func (p *credPushState) floorAskDue(half string, v int64) bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.floorAsk[half] < v
}

// floorKnown: this replica saw the core set half's floor since its memory
// of the core began (credForgetSeen drops it) — evidence that the floor is
// one of this database's versions, not one ahead of it (#5919 review 1).
func (p *credPushState) floorKnown(half string) bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.floors[half] > 0
}

// floorSet records half's floor as the core set it (f) when asked at v, and
// its look afterwards done.
func (p *credPushState) floorSet(half string, f, v int64) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.floors == nil {
		p.floors, p.floorAsk = map[string]int64{}, map[string]int64{}
	}
	if f > p.floors[half] {
		p.floors[half] = f
	}
	if v > p.floorAsk[half] {
		p.floorAsk[half] = v
	}
}

// credFloorRead reads half's floor, writing nothing (0). A core before
// #5919 refuses 0 (400 args: «a floor is a version > 0») — it is read at 1
// there, which a floor never goes down to (that core's upsert writes the
// row); remembered, so an old core costs one refused call (#5919 review 2).
func (s *Server) credFloorRead(ctx context.Context, half credHalf) (int64, error) {
	if !s.credPushed.floorReadAt1.Load() {
		f, err := half.floor(ctx, 0)
		if err == nil || !credKeyRefused(err) {
			return f, err
		}
		log.Printf("credgate: the core refuses a floor read at 0 (older than the hub) — read at 1 from now on")
		s.credPushed.floorReadAt1.Store(true)
	}
	return half.floor(ctx, 1)
}

// carried records a whole pass that went through at seq, and the keys its
// core refused.
func (p *credPushState) carried(seq int64, refused map[string]string) {
	p.mu.Lock()
	if !p.fullOK || seq >= p.fullSeq { // a later pass at the same version knows more (it may have carried a key refused before)
		p.fullOK, p.fullSeq = true, seq
		p.fullRefused = nil
		for hk := range refused {
			if p.fullRefused == nil {
				p.fullRefused = make(map[string]bool, len(refused))
			}
			p.fullRefused[hk] = true
		}
	}
	p.mu.Unlock()
}

// fullAt: a whole pass carried every document at seq ≥ v that own counts
// as the caller's own (credEnsureOwn) — the keys its core refused are
// others' (a shared one is judged by what the core holds, as on the slow
// path: anyStale covers one refused past the window). own nil: every key.
// credCounterBack: a version s0 this replica read is below one it read
// before — a pass's, failed or not, or an ensure's (noteSeq). Another read
// can finish first, so the counter is read once more: still below it, the
// database went back under this replica (a restore in place) and what it
// remembers of the core goes — the ensure's fast path and its flights'
// memory with it (#5918 review). It answers whether that memory may be used:
// false when the counter could not be read again (#5918 second review G-d).
// Nothing read when s0 is not below it: the fast path costs nothing more.
func (s *Server) credCounterBack(ctx context.Context, s0 int64) bool {
	if !s.credPushed.wentBack(s0) {
		return true
	}
	cur, err := s.Store.CredDocsSeqCtx(ctx)
	if err != nil {
		return false
	}
	if s.credPushed.wentBack(cur) {
		log.Printf("WARNING credgate: the version counter went back to %d, below a version this replica read before — what it remembered of the core is dropped", cur)
		s.credForgetSeen()
	}
	return true
}

// credFloorAhead says a core floor f above this read's v in the log — as a
// restore only when it is above the database's counter too: a floor another
// replica's later pass set is not one (#5918 second review G-b).
func (s *Server) credFloorAhead(ctx context.Context, half string, f, v int64) {
	cur, err := s.Store.CredDocsSeqCtx(ctx)
	if err != nil || f <= cur {
		return // another replica read later and set it: this pass reads again
	}
	log.Printf("WARNING credgate push: the core's %s floor is %d, above this hub's version counter %d (a restored database, or a floor set ahead) — the version jumps past it", half, f, cur)
}

// noteSeq remembers the highest version this replica read (credCounterBack).
func (p *credPushState) noteSeq(seq int64) {
	p.mu.Lock()
	if seq > p.maxSeq {
		p.maxSeq = seq
	}
	p.mu.Unlock()
}

// wentBack: seq is below a version this replica read before — a whole
// pass's, or any read it noted (noteSeq); the counter only moves up.
func (p *credPushState) wentBack(seq int64) bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.fullOK && seq < p.fullSeq || seq < p.maxSeq
}

func (p *credPushState) fullAt(v int64, own func(half, key string) bool) bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	if !p.fullOK || p.fullSeq < v {
		return false
	}
	for hk := range p.fullRefused {
		half, k, _ := strings.Cut(hk, " ")
		if own == nil || own(half, k) {
			return false
		}
	}
	return true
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
		p.failRun, p.lastGood, p.lastError, p.down, p.refused, p.ingressLast = 0, now, "", false, refused, false
		p.ingressAt, p.otherFailAt, p.sinceIngress, p.sinceOther = time.Time{}, time.Time{}, 0, 0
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
	var ci *credIngress
	p.ingressLast = errors.As(err, &ci)
	if p.ingressLast {
		p.ingressAt, p.sinceIngress = now, 0
		p.sinceOther++
	} else {
		p.otherFailAt, p.sinceOther = now, 0
		p.sinceIngress++
	}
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

// credRefusedWarn says, once a pass, every document the core refuses now and
// how long each has been refused (M1: a refusal stays loud for as long as it
// lasts, not one line when the set changes); nothing while none is.
func (s *Server) credRefusedWarn(now time.Time) {
	ages := s.credRefusedAges(now)
	if len(ages) == 0 {
		return
	}
	keys := make([]string, 0, len(ages))
	for hk := range ages {
		keys = append(keys, hk)
	}
	sort.Strings(keys)
	parts := make([]string, 0, len(keys))
	for _, hk := range keys {
		parts = append(parts, hk+" ("+ages[hk].Round(time.Second).String()+")")
	}
	log.Printf("WARNING credgate push: the core refuses %d document(s): %s — a shared one refused past %s fails the calls judged by it (%s)",
		len(keys), strings.Join(parts, ", "), s.credRefusedWindow(), CredRefusedStale)
}

// credRefusedAges is each document refused now (credRefusedNow) with how
// long it has been refused.
func (s *Server) credRefusedAges(now time.Time) map[string]time.Duration {
	ages := s.credEnsured.refusedAges(now)
	out := map[string]time.Duration{}
	for hk := range s.credRefusedNow(now) {
		out[hk] = ages[hk]
	}
	return out
}

// CredPushStatus is what /healthz says of the pusher on a remote hub.
type CredPushStatus struct {
	Failures int           // background passes failed in a row (the core unreachable, or the hub's own read)
	Refused  int           // documents the core refuses: at the last good pass, or an ensure's within credRefusedTTL
	Behind   time.Duration // how long the oldest change not yet carried has waited (0: none)
	LastGood time.Time
	// RefusedOldest is how long the longest-refused of those has been (M1)
	RefusedOldest time.Duration
	// Down: the last pass failed because the core did not answer.
	Down bool
	// Ingress: the keys what stands in front of the core answered for, when
	// that alone failed the last pass (the core was reached); IngressOldest
	// how long the longest of them has been so (P2b, credgate_push_ingress).
	Ingress       []string
	IngressOldest time.Duration
	// IngressAt / OtherFailAt: when a pass last failed on the ingress alone,
	// and when one last failed otherwise; zero since the last good pass.
	// SinceIngress / SinceOther: failed passes since each.
	IngressAt, OtherFailAt   time.Time
	SinceIngress, SinceOther int
}

// CredPushState reads the pusher's bookkeeping.
func (s *Server) CredPushState(now time.Time) CredPushStatus {
	p := &s.credPushed
	p.mu.Lock()
	st := CredPushStatus{Failures: p.failRun, LastGood: p.lastGood, Down: p.down, IngressAt: p.ingressAt, OtherFailAt: p.otherFailAt,
		SinceIngress: p.sinceIngress, SinceOther: p.sinceOther}
	if p.failRun > 0 && p.ingressLast {
		for hk, since := range p.ingressSince {
			st.Ingress = append(st.Ingress, hk)
			st.IngressOldest = max(st.IngressOldest, now.Sub(since))
		}
		sort.Strings(st.Ingress)
	}
	if !p.pending.IsZero() {
		st.Behind = now.Sub(p.pending)
	}
	p.mu.Unlock()
	ages := s.credRefusedAges(now) // the pusher's and the ensures'
	st.Refused = len(ages)
	for _, a := range ages {
		st.RefusedOldest = max(st.RefusedOldest, a)
	}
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
	body["credgate_push_refused_oldest_s"] = strconv.Itoa(int(st.RefusedOldest / time.Second))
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
	s.credPushed.mu.Lock()
	s.credPushed.base = ctx
	s.credPushed.mu.Unlock()
	defer func() { // calls in the air keep the cancel; later ones have their own clock
		s.credPushed.mu.Lock()
		s.credPushed.base = nil
		s.credPushed.mu.Unlock()
	}()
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
		s.credRefusedWarn(time.Now())
		// the passes judged by a document refused past the window are held
		// at the core (M1), after a good pass only (M2)
		// a pass with keys an ingress answered for is a pass for every
		// other key: it adds holds too (H1 of #5900's second review)
		s.credHoldAfterPass(ctx, credReached(err), credReached(err), started)
		if credReached(err) {
			// the ForgetPass calls the core missed — this replica's,
			// another's, one from before a restart (L11): after a pass that
			// reached the core, an ingress' too; off the pusher's goroutine
			go s.credForgetRetry()
		}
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
var credPushPaths = map[string]bool{"/v1/fleet/settings": true, NativeSetupPath: true, CredPolicyPath: true, MachinePolicyPath: true}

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
//
// The writes that can tighten a shared document without this gate
// (credAckPaths: an organization's budget, its members, the pools) are not
// undone (§5.8 已定 1: the hub's database is their source): they are pushed in
// the same request too, and when the core did not take a document the write
// changed, the answer is 202 with credgate_warning instead of a plain 200
// (M1) — the writer is told the tightening is not at the core yet.
func (s *Server) credPushGate(next http.Handler) http.Handler {
	if s.CredRemote == nil {
		return next
	}
	if err := s.CredRemoteInit(); err != nil {
		log.Printf("credgate push: version table: %v (a pass makes sure again)", err)
	}
	var mu sync.Mutex // one policy write at a time: its undo is its own
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodGet || r.Method == http.MethodHead {
			next.ServeHTTP(w, r)
			return
		}
		if credAckPaths[r.URL.Path] {
			s.credAckWrite(w, r, next)
			return
		}
		if !credPushPaths[r.URL.Path] {
			next.ServeHTTP(w, r)
			return
		}
		// a revoking write's ForgetPass runs after the lock (L7): the core
		// forgets its pass cache itself on every document it takes, so the
		// write's own forget is not ordered against the push or the undo —
		// only before the answer (F7)
		forgets := &gateForgets{}
		r = r.WithContext(context.WithValue(r.Context(), gateForgetKey{}, forgets))
		// the before is read and translated only once the request is past
		// its route's authentication and authorisation (credGateAuthed, M-c):
		// a request refused there costs no translation and takes no lock
		st := &credGateState{mu: &mu}
		r = r.WithContext(context.WithValue(r.Context(), credGateKey{}, st))
		bw := &bufferedWriter{h: http.Header{}}
		undone := func() bool {
			defer func() {
				if st.locked {
					mu.Unlock()
				}
			}()
			next.ServeHTTP(bw, r)
			if bw.status < 200 || bw.status >= 300 || st.readErr != nil {
				return false
			}
			if !st.ran {
				// a handler on these paths not wrapped in credGateAuthed: its
				// write is pushed, never undone (there is no before)
				log.Printf("credgate push: %s is not marked for the gate — pushed without an undo", r.URL.Path)
				if err := s.pushForWrite(r.Context(), r.URL.Path, CredDocs{}, errors.New("no before")); err != nil {
					log.Printf("credgate push after %s: %v", r.URL.Path, err)
				}
				return false
			}
			if err := s.pushForWrite(r.Context(), r.URL.Path, st.beforeDocs, st.berr); err != nil {
				log.Printf("credgate push after %s: %v — undoing the write", r.URL.Path, err)
				s.undoSettings(st.before)
				return true
			}
			return false
		}()
		readErr := st.readErr
		forgets.run(s)
		if readErr != nil {
			httpError(w, http.StatusInternalServerError, readErr.Error())
			return
		}
		if undone {
			writeJSON(w, http.StatusServiceUnavailable, map[string]string{"error": CredgatePushFailed,
				"message": "the credential gateway core did not take the change, so it was not made (the hub's log says why)"})
			return
		}
		bw.flush(w)
	})
}

func (b *bufferedWriter) flush(w http.ResponseWriter) {
	for k, v := range b.h {
		w.Header()[k] = v
	}
	if b.status == 0 {
		b.status = http.StatusOK
	}
	w.WriteHeader(b.status)
	_, _ = w.Write(b.body)
}

// credGateState is one gated write's before, filled by credGateAuthed.
type credGateState struct {
	mu         *sync.Mutex
	locked     bool
	ran        bool
	readErr    error
	before     map[string]string
	beforeDocs CredDocs
	berr       error
}

type credGateKey struct{}

// credGateAuthed wraps the handler of a credPushPaths route INSIDE its
// authentication and authorisation (remote only; embedded it is the handler
// itself): only a request that reached it takes the gate's lock and has its
// before read — from the database itself, not the 2 s settings cache:
// another replica's write a moment ago is not this write's (L7).
func (s *Server) credGateAuthed(h http.Handler) http.Handler {
	if s.CredRemote == nil {
		return h
	}
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		st, _ := r.Context().Value(credGateKey{}).(*credGateState)
		if st == nil || st.locked {
			h.ServeHTTP(w, r)
			return
		}
		st.mu.Lock()
		st.locked = true
		before, err := s.Store.FleetSettingsNow()
		if err != nil {
			st.readErr = err
			return
		}
		st.before = cloneSettings(before)
		st.beforeDocs, st.berr = s.credPushDocsFrom(r.Context(), st.before)
		st.ran = true
		h.ServeHTTP(w, r)
	})
}

// gateForgets are the ForgetPass calls of a write the gate holds, run once
// its lock is let go and before its answer (forgetPass).
type gateForgets struct {
	mu  sync.Mutex
	ids []string
}

type gateForgetKey struct{}

func (g *gateForgets) run(s *Server) {
	g.mu.Lock()
	ids := g.ids
	g.ids = nil
	g.mu.Unlock()
	seen := map[string]bool{}
	for _, id := range ids {
		if !seen[id] {
			seen[id] = true
			s.cred().ForgetPass(id)
		}
	}
}

// forgetPass is ForgetPass for a handler on one of the gate's paths: inside
// the gate (remote only) it runs after the gate's lock; anywhere else — and
// always embedded, where the gate is not in the chain — at once, as before.
func (s *Server) forgetPass(r *http.Request, id string) {
	if g, _ := r.Context().Value(gateForgetKey{}).(*gateForgets); g != nil {
		g.mu.Lock()
		g.ids = append(g.ids, id)
		g.mu.Unlock()
		return
	}
	s.cred().ForgetPass(id)
}

// credAckPaths are the writes outside the gate that can tighten a shared
// document (an organization's budget, who is in it, the pools): told in the
// answer when the core did not take what they changed (credAckWrite).
var credAckPaths = map[string]bool{OrgBudgetPath: true, OrgsPath: true, OrgMembersPath: true, PoolsPath: true, PoolMovePath: true}

// CredgateWarning is the field a 202 names the documents the core has not
// taken in (credAckWrite).
const CredgateWarning = "credgate_warning"

// credAckWrite runs a write of credAckPaths and, when it changed a pushed
// document, waits for a pass in the same request: the write stays whatever
// the core says; when the core could not be reached, has not answered within
// credEnsureTimeout, or refused a body it was not refusing before the write,
// a 2xx becomes 202 and the body gains credgate_warning (a JSON object's
// field; the X-Credgate-Warning header either way). Remote only.
//
// Nothing is translated for it (M-c): before the handler it reads two things
// this replica holds in memory — the documents' write generation
// (store.CredDocsGen, moved by every write of their tables) and the bodies
// the newest pass found refused — so a request the handler refuses (no
// credential, not allowed, bad input) costs nothing more. A write that moved
// no generation answers as it did, waiting for nothing. One that did joins
// the replica's one ack pass (credAckPass: at most one in the air, every
// write since it began carried by the next) — a burst of writes is one or
// two passes, not one each. The generation is the replica's, so a
// concurrent write's change can be read as this one's (a 202 it did not
// cause), and a write that moved it without changing any document (a new
// organization with no budget) is answered 202 too while the core does not
// answer — telling which would take the translation this avoids; a body
// refused before the write and still refused after, unchanged, is not this
// write's.
func (s *Server) credAckWrite(w http.ResponseWriter, r *http.Request, next http.Handler) {
	// the refused bodies are read BEFORE the handler (R3): a pass landing
	// between the write's commit and this read would otherwise count the
	// write's own refusal as one from before it
	t0, gen, before := time.Now(), s.Store.CredDocsGen(), s.credRefusedBodies()
	bw := &bufferedWriter{h: http.Header{}}
	next.ServeHTTP(bw, r)
	if bw.status == 0 || bw.status < 200 || bw.status >= 300 || s.Store.CredDocsGen() == gen {
		bw.flush(w)
		return
	}
	p := s.credAckPass(time.Now())
	// the wait is counted from the request's start (a handler that already
	// waited on the core — ForgetPass — does not wait twice), at least
	// credAckWaitMin for the pass itself
	wait := max(time.Until(t0.Add(credEnsureTimeout)), credAckWaitMin)
	var err error
	select {
	case <-p.done:
		err = p.result(before)
	case <-time.After(wait):
		err = fmt.Errorf("the core has not answered within %s", time.Since(t0).Round(time.Millisecond))
	}
	if err != nil {
		log.Printf("WARNING credgate push after %s: %v — the write stands; the core judges by what it holds until it takes it", r.URL.Path, err)
		warn := "the credential gateway core has not taken this change yet; until it does, sessions are judged by what it holds (the hub's log says why)"
		var m map[string]any
		if json.Unmarshal(bw.body, &m) == nil && m != nil {
			m[CredgateWarning] = warn
			bw.body, _ = json.Marshal(m)
			bw.h.Del("Content-Length")
		}
		bw.h.Set("X-Credgate-Warning", "not-at-core")
		bw.status = http.StatusAccepted
	}
	bw.flush(w)
}

// credAckWaitMin is the least an ack write waits for its pass.
const credAckWaitMin = 200 * time.Millisecond

// credRefusedBodies is each key this replica last saw the core refuse and
// the body it refused: the newest pass's, then the ensures'.
func (s *Server) credRefusedBodies() map[string]string {
	out := map[string]string{}
	s.credPushed.mu.Lock()
	for hk, sha := range s.credPushed.refusedSHA {
		out[hk] = sha
	}
	s.credPushed.mu.Unlock()
	e := &s.credEnsured
	e.mu.Lock()
	for hk, r := range e.refused {
		if _, ok := out[hk]; !ok {
			out[hk] = r.sha
		}
	}
	e.mu.Unlock()
	return out
}

// credAckFlight is the replica's ack passes: cur in the air, next waiting
// for it with every write that came after cur began.
type credAckFlight struct {
	mu        sync.Mutex
	cur, next *ackPass
	running   atomic.Int64 // passes in the air (≤ 1)
	most      atomic.Int64 // the most ever at once (tests)
}

type ackPass struct {
	start time.Time
	done  chan struct{}
	out   passOut
	err   error
}

// result is the pass's word for a write: an error when the core could not
// be reached, or refused a body it was not refusing before (before: key →
// body sha).
func (p *ackPass) result(before map[string]string) error {
	if p.err != nil {
		return p.err
	}
	touched := map[string]string{}
	for hk, why := range p.out.refused {
		if sha, was := before[hk]; !was || sha != p.out.refusedSHA[hk] {
			touched[hk] = why
		}
	}
	if len(touched) > 0 {
		return fmt.Errorf("the core refused %d document(s) this write changed: %s", len(touched), refusedWords(touched))
	}
	return nil
}

// credAckPass is a pass that reads no earlier than after: the one in the air
// when it began then, else the next (started when the one in the air ends).
func (s *Server) credAckPass(after time.Time) *ackPass {
	f := &s.credAcks
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.cur != nil && !f.cur.start.Before(after) {
		return f.cur
	}
	if f.cur == nil {
		f.cur = &ackPass{start: time.Now(), done: make(chan struct{})}
		go s.runAckPass(f.cur)
		return f.cur
	}
	if f.next == nil {
		f.next = &ackPass{done: make(chan struct{})}
	}
	return f.next
}

func (s *Server) runAckPass(p *ackPass) {
	f := &s.credAcks
	for n, m := f.running.Add(1), f.most.Load(); n > m && !f.most.CompareAndSwap(m, n); m = f.most.Load() {
	}
	// its own clock: an answer given at credEnsureTimeout leaves it to finish
	// (or fail) in the background, as the pusher would
	ctx, cancel := context.WithTimeout(context.Background(), CredPushEvery)
	p.out, p.err = s.pushPassOut(ctx)
	cancel()
	f.running.Add(-1)
	close(p.done)
	f.mu.Lock()
	f.cur, f.next = f.next, nil
	if f.cur != nil {
		f.cur.start = time.Now()
		go s.runAckPass(f.cur)
	}
	f.mu.Unlock()
}

// pushForWrite is the gate's push: an error when the core could not be
// reached, or refused a document this write changed (one whose translation
// differs from before the write; every refused one when the before could not
// be translated). A refused document the write did not touch is logged and
// counted, never this write's failure (#5881 review round 5, F3).
func (s *Server) pushForWrite(ctx context.Context, path string, before CredDocs, berr error) error {
	refused, err := s.pushPass(ctx)
	if ci := (*credIngress)(nil); errors.As(err, &ci) {
		// keys an ingress answered for (no core code) fail this write only
		// when it changed them, as a key the core refused (#5900's second
		// review, the open low): an unrelated one the WAF keeps answering
		// no longer turns every gated admin write into a 503 and an undo
		refused, err = credWithIngress(refused, ci.keys), nil
	}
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
	now, err := s.Store.FleetSettingsNow()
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
