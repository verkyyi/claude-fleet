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
	"strings"
	"sync"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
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
// When: synchronously after an admin's write to the settings, the cred
// policy or the machine policy (credPushGate — a push that fails undoes the
// write and fails it), and every CredPushEvery for what changes elsewhere
// (an endpoint joining, a pod's owner, an organization, a trial).

// CredPushEvery is the reconcile's period.
const CredPushEvery = 30 * time.Second

// credPushState is what this hub pushed, by key.
type credPushState struct {
	mu   sync.Mutex
	last int64 // the last version handed out

	// sync: one push at a time; what the core was last told, and when
	sync     sync.Mutex
	gen      uint64            // the store's CredDocsGen the last good push translated
	genOK    bool              // gen holds (a push since start went through)
	sent     map[string]string // half+key → body digest, as the last good push left the core
	failRun  int               // pushes failed in a row
	failFrom time.Time         // when that run began
}

// nextVersion is a version above every one this hub handed out, and above the
// wall clock's microseconds (a restarted or second hub keeps going up).
func (p *credPushState) nextVersion(now time.Time) int64 {
	p.mu.Lock()
	defer p.mu.Unlock()
	v := now.UnixMicro()
	if v <= p.last {
		v = p.last + 1
	}
	p.last = v
	return v
}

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

// PushCredDocs pushes what changed and drops what the hub no longer has: an
// error when any document did not reach the core. It always asks the core
// what it holds (the reconcile: a core that lost documents is told again).
func (s *Server) PushCredDocs(ctx context.Context) error {
	if s.CredRemote == nil {
		return nil
	}
	s.credPushed.sync.Lock()
	defer s.credPushed.sync.Unlock()
	return s.credPushLocked(ctx, true)
}

// credDocsSync is the push a write waits for (BREAK-IT credgate-push-lag):
// nothing when no write moved the store's CredDocsGen since the last good
// push, nothing on the wire when the translation is what the core was last
// told, else the same push as the reconcile. Embedded: nothing.
func (s *Server) credDocsSync(ctx context.Context) error {
	if s.CredRemote == nil {
		return nil
	}
	p := &s.credPushed
	p.sync.Lock()
	defer p.sync.Unlock()
	if p.genOK && p.gen == s.Store.CredDocsGen() {
		return nil
	}
	return s.credPushLocked(ctx, false)
}

// credPushLocked is one push (credPushed.sync held): ask = always read the
// core's stamps, else only when the translation differs from what the last
// good push left there. Every outcome is counted (credPushOutcome).
func (s *Server) credPushLocked(ctx context.Context, ask bool) error {
	p := &s.credPushed
	gen := s.Store.CredDocsGen() // before the translation: a write meanwhile is pushed next time
	now := time.Now()
	docs, err := s.CredPushDocs(now)
	if err != nil {
		err = fmt.Errorf("translate: %w", err)
		s.credPushOutcome(err, now)
		return err
	}
	digest := map[string]string{}
	for k, v := range docs.Policies {
		digest["policy "+k] = docSHA(v)
	}
	for k, v := range docs.Budgets {
		digest["budget "+k] = docSHA(v)
	}
	if !ask && p.sent != nil && sameDigests(p.sent, digest) {
		p.gen, p.genOK = gen, true
		s.credPushOutcome(nil, now)
		return nil
	}
	if err := s.pushDocsWire(ctx, docs, now); err != nil {
		s.credPushOutcome(err, now)
		return err
	}
	p.gen, p.genOK, p.sent = gen, true, digest
	s.credPushOutcome(nil, now)
	return nil
}

func sameDigests(a, b map[string]string) bool {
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

// credPushOutcome counts pushes failed in a row: every failure past the
// first is a WARNING naming the run's length and its start — the core judges
// by the documents it last took until one goes through — and the first good
// push after a run says so once.
func (s *Server) credPushOutcome(err error, now time.Time) {
	p := &s.credPushed
	if err == nil {
		if p.failRun > 0 {
			log.Printf("credgate push: the core took the documents again after %d failed pushes (since %s)",
				p.failRun, p.failFrom.UTC().Format(time.RFC3339))
		}
		p.failRun = 0
		return
	}
	if p.failRun == 0 {
		p.failFrom = now
	}
	p.failRun++
	p.sent = nil // what the core holds is unknown now: ask next time
	if p.failRun > 1 {
		log.Printf("WARNING credgate push: %d failed in a row since %s — the core judges by the documents it last took: %v",
			p.failRun, p.failFrom.UTC().Format(time.RFC3339), err)
	}
}

// CredPushFailRun is how many pushes have failed in a row, and since when.
func (s *Server) CredPushFailRun() (int, time.Time) {
	s.credPushed.sync.Lock()
	defer s.credPushed.sync.Unlock()
	return s.credPushed.failRun, s.credPushed.failFrom
}

// pushDocsWire tells the core docs: what differs from its stamps, and drops
// what the hub no longer has.
func (s *Server) pushDocsWire(ctx context.Context, docs CredDocs, now time.Time) error {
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
			return fmt.Errorf("%s stamps: %w", half.name, err)
		}
		keys := make([]string, 0, len(half.want))
		for k := range half.want {
			keys = append(keys, k)
		}
		sort.Strings(keys)
		for _, k := range keys {
			body := half.want[k]
			if st, ok := have[k]; ok && st.SHA == docSHA(body) {
				continue
			}
			v := s.credPushed.nextVersion(now)
			if st, ok := have[k]; ok && v <= st.Version {
				v = st.Version + 1
			}
			if _, err := half.push(ctx, k, []byte(body), v); err != nil {
				return fmt.Errorf("push %s %s: %w", half.name, k, err)
			}
		}
		for k, st := range have {
			if _, ok := half.want[k]; ok {
				continue
			}
			if _, err := half.drop(ctx, k, st.Version); err != nil {
				return fmt.Errorf("drop %s %s: %w", half.name, k, err)
			}
		}
	}
	return nil
}

// RunCredPush reconciles the remote core's documents every CredPushEvery,
// and pushes at once when a write outside a request moved the store's
// CredDocsGen (a sweeper, a settle, an identity a report stamped).
func (s *Server) RunCredPush(ctx context.Context) {
	if s.CredRemote == nil {
		return
	}
	t := time.NewTicker(CredPushEvery)
	defer t.Stop()
	wake := s.Store.CredDocsWake()
	var retry <-chan time.Time // a write's push that failed: again soon, not in 30 s
	backoff := time.Second
	for full := true; ; {
		var err error
		if full {
			err = s.PushCredDocs(ctx)
		} else {
			err = s.credDocsSync(ctx)
		}
		retry = nil
		if err != nil {
			log.Printf("credgate push: %v", err)
			if !full {
				retry = time.After(backoff)
				backoff = min(2*backoff, CredPushEvery)
			}
		} else {
			backoff = time.Second
		}
		select {
		case <-ctx.Done():
			return
		case <-t.C:
			full = true
		case <-wake:
			full = false
		case <-retry:
			full = false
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
	var mu sync.Mutex // one policy write at a time: its undo is its own
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodGet || r.Method == http.MethodHead || r.Method == http.MethodOptions {
			next.ServeHTTP(w, r)
			return
		}
		if !credPushPaths[r.URL.Path] {
			s.credPushAnyWrite(w, r, next)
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

// credPushAnyWrite is every other write's push (BREAK-IT credgate-push-lag):
// a request that moved the store's CredDocsGen — a subscription paused, an
// organization's budget, a trial's limits or its lifting, a machine joining,
// a new trial identity, whatever the next writer is — is pushed before its
// answer leaves, so the core judges by it as embedded would at once. A push
// that fails answers 503 credgate_push_failed: when all the request changed
// was settings they are put back (not made), else the write stands and the
// answer says the core does not know it yet (the pusher retries). A node's
// own protocol (/v1/node/…) keeps its answer — a machine cannot act on the
// refusal, and a join refused after it landed would spend its code — and is
// left to the pusher, logged. A write the answer was already on its way for
// (a stream) is the pusher's too: the store's write woke it.
func (s *Server) credPushAnyWrite(w http.ResponseWriter, r *http.Request, next http.Handler) {
	gen0 := s.Store.CredDocsGen()
	before, err := s.Store.FleetSettings()
	if err != nil {
		httpError(w, http.StatusInternalServerError, err.Error())
		return
	}
	pw := &credPushWriter{ResponseWriter: w, s: s, r: r, gen0: gen0, other0: s.Store.NonSettingsGen(), before: before}
	next.ServeHTTP(pw, r)
	if !pw.decided {
		pw.WriteHeader(http.StatusOK)
	}
}

// credPushWriter holds a write's answer at its first byte until the push
// decides it.
type credPushWriter struct {
	http.ResponseWriter
	s       *Server
	r       *http.Request
	gen0    uint64
	other0  uint64 // NonSettingsGen at the start
	before  map[string]string
	decided bool
	refused bool
}

func (pw *credPushWriter) WriteHeader(code int) {
	if pw.refused {
		return
	}
	if !pw.decided {
		pw.decided = true
		if code >= 200 && code < 300 && pw.s.Store.CredDocsGen() != pw.gen0 {
			if err := pw.s.credDocsSync(pw.r.Context()); err != nil && pw.refuse(err) {
				return
			}
		}
	}
	pw.ResponseWriter.WriteHeader(code)
}

func (pw *credPushWriter) Write(b []byte) (int, error) {
	if !pw.decided {
		pw.WriteHeader(http.StatusOK)
	}
	if pw.refused {
		return len(b), nil
	}
	return pw.ResponseWriter.Write(b)
}

func (pw *credPushWriter) Flush() {
	if !pw.decided {
		pw.WriteHeader(http.StatusOK)
	}
	if f, ok := pw.ResponseWriter.(http.Flusher); ok && !pw.refused {
		f.Flush()
	}
}

func (pw *credPushWriter) Unwrap() http.ResponseWriter { return pw.ResponseWriter }

// refuse answers a write whose push failed; false = keep the handler's answer.
func (pw *credPushWriter) refuse(err error) bool {
	path := pw.r.URL.Path
	if strings.HasPrefix(path, "/v1/node/") {
		log.Printf("WARNING credgate push after %s %s: %v — the write stands, the pusher retries", pw.r.Method, path, err)
		return false
	}
	pw.refused = true
	msg := "the change was recorded, but the credential gateway core does not know it yet and judges by what it had (the hub retries): " + err.Error()
	if pw.s.Store.NonSettingsGen() == pw.other0 {
		// settings were all that moved: put them back — the write is not made
		if after, err2 := pw.s.Store.FleetSettings(); err2 == nil {
			pw.s.undoOwnSettings(pw.before, after)
			msg = "the credential gateway core did not take the change, so it was not made: " + err.Error()
		}
	}
	log.Printf("credgate push after %s %s: %v", pw.r.Method, path, err)
	pw.ResponseWriter.Header().Set("Content-Type", "application/json")
	pw.ResponseWriter.Header().Del("Content-Length")
	pw.ResponseWriter.WriteHeader(http.StatusServiceUnavailable)
	b, _ := json.Marshal(map[string]string{"error": CredgatePushFailed, "message": msg})
	_, _ = pw.ResponseWriter.Write(b)
	return true
}

// undoOwnSettings puts back the settings this request changed (before →
// after) — only a key still holding what it wrote, so a concurrent write is
// never undone.
func (s *Server) undoOwnSettings(before, after map[string]string) {
	now, err := s.Store.FleetSettings()
	if err != nil {
		log.Printf("credgate push: undo: %v", err)
		return
	}
	at := time.Now()
	keys := map[string]bool{}
	for k := range before {
		keys[k] = true
	}
	for k := range after {
		keys[k] = true
	}
	for k := range keys {
		if before[k] == after[k] || now[k] != after[k] {
			continue
		}
		if err := s.Store.SetFleetSetting(k, before[k], at); err != nil { // "" deletes
			log.Printf("credgate push: undo %s: %v", k, err)
		}
	}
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
