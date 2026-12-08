package api

import (
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net/http"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// Per-person budgets (claude-fleet#1977, EPIC #1967 R2).
//
// Both credential proxies — a login's local one (bin/fleet-cred-proxy.py) and
// the cluster's (shared/credproxy) — count the tokens each response's own
// `usage` names and report them here under the person: the local proxy with
// its node token (POST /v1/node/usage — the person is the login's, never the
// node's say-so), the cluster proxy with its own token (POST
// /v1/fleet/credproxy/usage — one row per request, filed under the session
// pass it carries, claude-fleet#3226; see store.PoolUsage). The
// operator sets a person's budget as fleet.person_budget.<principal> =
// "5h=<tokens>,week=<tokens>" (either half may be left out; "" removes it).
// Over either window, the person's next request is refused with
// person_budget_exceeded — a status neither client retries — and a message
// saying which window and when it frees up; everybody else is untouched.
//
// Tokens counted: input + cache writes + output. Cache reads are left out —
// they are most of a long session's input and the subscription itself weighs
// them lightly. No budget set ⇒ nothing is ever refused; no proxy (the
// FLEET_CRED_PROXY=0 default) ⇒ nothing is reported at all.

// PersonBudgetPrefix is the setting a person's budget lives in.
const PersonBudgetPrefix = "fleet.person_budget."

// PersonBudgetExceeded is the refusal code both proxies answer with.
const PersonBudgetExceeded = "person_budget_exceeded"

// CredProxyUsagePath is where the cluster proxy reports what a person used.
const CredProxyUsagePath = "/v1/fleet/credproxy/usage"

const (
	budgetWindow5h   = 5 * time.Hour
	budgetWindowWeek = 7 * 24 * time.Hour
)

// principalKeyRE is a principal as a setting key's tail: gh:<id>, a drill
// person, a legacy login.
var principalKeyRE = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9:._@-]{0,127}$`)

// PersonBudget is one person's limits, in tokens; 0 = no limit on that window.
type PersonBudget struct {
	H5   int64 `json:"5h,omitempty"`
	Week int64 `json:"week,omitempty"`
}

// parsePersonBudget reads "5h=200k,week=2M" (comma or space separated; k / m
// suffixes; a bare number is tokens).
func parsePersonBudget(v string) (PersonBudget, error) {
	var b PersonBudget
	fields := strings.FieldsFunc(v, func(r rune) bool { return r == ',' || r == ' ' || r == ';' })
	if len(fields) == 0 {
		return b, fmt.Errorf("a person's budget is 5h=<tokens>,week=<tokens> (either half may be left out)")
	}
	for _, f := range fields {
		k, n, ok := strings.Cut(f, "=")
		if !ok {
			return b, fmt.Errorf("%q: want 5h=<tokens> or week=<tokens>", f)
		}
		t, err := parseTokens(n)
		if err != nil {
			return b, fmt.Errorf("%q: %v", f, err)
		}
		switch strings.ToLower(strings.TrimSpace(k)) {
		case "5h":
			b.H5 = t
		case "week", "7d", "w":
			b.Week = t
		default:
			return b, fmt.Errorf("%q: the windows are 5h and week", f)
		}
	}
	return b, nil
}

func parseTokens(s string) (int64, error) {
	s = strings.TrimSpace(s)
	mul := int64(1)
	switch {
	case strings.HasSuffix(s, "k") || strings.HasSuffix(s, "K"):
		mul, s = 1_000, s[:len(s)-1]
	case strings.HasSuffix(s, "m") || strings.HasSuffix(s, "M"):
		mul, s = 1_000_000, s[:len(s)-1]
	}
	f, err := strconv.ParseFloat(s, 64)
	if err != nil || f < 0 || f > 1e12 {
		return 0, fmt.Errorf("a token count (e.g. 200000, 200k, 2M)")
	}
	return int64(f * float64(mul)), nil
}

func (b PersonBudget) String() string {
	var p []string
	if b.H5 > 0 {
		p = append(p, "5h="+strconv.FormatInt(b.H5, 10))
	}
	if b.Week > 0 {
		p = append(p, "week="+strconv.FormatInt(b.Week, 10))
	}
	return strings.Join(p, ",")
}

// PersonBudgetState is a person's standing: what they used, what they may,
// and — when over — why and until when.
type PersonBudgetState struct {
	Principal   string     `json:"principal"`
	DisplayName string     `json:"display_name,omitempty"`
	Budget      string     `json:"budget,omitempty"`
	Limit5h     int64      `json:"limit_5h"`
	LimitWeek   int64      `json:"limit_week"`
	Used5h      int64      `json:"used_5h"`
	UsedWeek    int64      `json:"used_week"`
	Requests5h  int64      `json:"requests_5h"`
	Over        bool       `json:"over"`
	Window      string     `json:"window,omitempty"` // 5h | week, when over
	ResetAt     *time.Time `json:"reset_at,omitempty"`
	Error       string     `json:"error,omitempty"`   // person_budget_exceeded, when over
	Message     string     `json:"message,omitempty"` // the line the session shows
	// A trial member's limits (claude-fleet T789): when the trial ends, its
	// dollar ceiling and what their pool usage since approval comes to.
	TrialUntil    *time.Time `json:"trial_until,omitempty"`
	TrialUSD      float64    `json:"trial_usd,omitempty"`
	TrialSpentUSD float64    `json:"trial_spent_usd,omitempty"`
	// …and, since T796, its token ceiling, the tokens used against it, its
	// session count, when it started, and when the person asked to 转正.
	TrialTokens     int64      `json:"trial_tokens,omitempty"`
	TrialUsedTokens int64      `json:"trial_used_tokens,omitempty"`
	TrialSessions   int        `json:"trial_sessions,omitempty"`
	TrialSince      *time.Time `json:"trial_since,omitempty"`
	UpgradeAsked    *time.Time `json:"upgrade_asked,omitempty"`
	// A Tokenman buyer's plan (tm_plan.go): what they may still use.
	Plan *TmPlanState `json:"plan,omitempty"`
	// Sessions working at once across their machines, their limit and their
	// waiters (claude-fleet#5795); absent when the limit is off and none works.
	Working *WorkingView `json:"working,omitempty"`
}

func (s *Server) budgetClock() time.Time {
	if s.budgetNow != nil {
		return s.budgetNow()
	}
	return time.Now()
}

// personBudgets reads every fleet.person_budget.* setting.
func personBudgets(settings map[string]string) map[string]PersonBudget {
	out := map[string]PersonBudget{}
	for k, v := range settings {
		if !strings.HasPrefix(k, PersonBudgetPrefix) {
			continue
		}
		if b, err := parsePersonBudget(v); err == nil {
			out[k[len(PersonBudgetPrefix):]] = b
		}
	}
	return out
}

// personBudgetStates answers for one person, or everyone with a budget or
// any usage this week when principal is "". The rules are the hub's — a
// person's limit, their trial terms (and their plan, applied here) — and the
// verdict the credential gateway core's: the hub translates each person's
// rules into §4's documents (personBudgetDoc) and the core sums its ledger
// against them (Core.EvalBudgets, P1 ③b). The words are the hub's again.
func (s *Server) personBudgetStates(principal string, now time.Time) ([]PersonBudgetState, error) {
	settings, err := s.Store.FleetSettings()
	if err != nil {
		return nil, err
	}
	budgets := personBudgets(settings)
	var ids []string
	if principal != "" {
		ids = []string{principal}
	} else {
		rows, err := s.cred().PersonUsage("", now.Add(-budgetWindowWeek))
		if err != nil {
			return nil, err
		}
		seen := map[string]bool{}
		for id := range budgets {
			seen[id] = true
		}
		for _, r := range rows {
			seen[r.Principal] = true
		}
		for k := range settings {
			if strings.HasPrefix(k, MemberLimitsPrefix) {
				seen[k[len(MemberLimitsPrefix):]] = true
			}
		}
		for id := range seen {
			ids = append(ids, id)
		}
		sort.Strings(ids)
	}
	type terms struct {
		l  MemberLimits
		ok bool
	}
	lims := make([]terms, len(ids))
	docs := make([]credgate.BudgetDoc, len(ids))
	for i, id := range ids {
		lims[i].l, lims[i].ok = memberLimitsOf(settings, id)
		docs[i] = personBudgetDoc(id, budgets[id], lims[i].l, lims[i].ok)
	}
	evs, err := s.cred().EvalBudgets(docs, now)
	if err != nil {
		return nil, err
	}
	out := make([]PersonBudgetState, 0, len(ids))
	for i, id := range ids {
		st := budgetStateOf(id, budgets[id], evs[i], now)
		if lims[i].ok {
			applyMemberLimits(&st, lims[i].l, evs[i].Rules[2], now)
			st.UpgradeAsked = upgradeAskedOf(settings, id)
		}
		s.applyTmPlan(&st, now)
		out = append(out, st)
	}
	return out, nil
}

// personBudgetState is one person's.
func (s *Server) personBudgetState(principal string, now time.Time) (PersonBudgetState, error) {
	st, err := s.personBudgetStates(principal, now)
	if err != nil || len(st) == 0 {
		return PersonBudgetState{Principal: principal}, err
	}
	// …and their organization's (task PNWW): over it, refused with org_budget_exceeded
	if err := s.applyOrgBudget(&st[0], now); err != nil {
		return st[0], err
	}
	return st[0], nil
}

// personBudgetDoc translates a person's rules into §4's generic document: the
// two rolling windows of their limit over the per-person ledger (always both,
// a window with no limit still summed for the page), then — on a trial — one
// fixed window over their priced pool usage since the trial began.
func personBudgetDoc(id string, b PersonBudget, l MemberLimits, trial bool) credgate.BudgetDoc {
	m := credgate.Meter{Ledger: credgate.LedgerPerson, ID: id}
	d := credgate.BudgetDoc{Subject: "p:" + id, Rules: []credgate.BudgetRule{
		{Window: credgate.WindowRolling, Name: "5h", Span: "5h", LimitTokens: b.H5, Code: PersonBudgetExceeded, Meter: m},
		{Window: credgate.WindowRolling, Name: "week", Span: "7d", LimitTokens: b.Week, Code: PersonBudgetExceeded, Meter: m},
	}}
	if trial {
		r := credgate.BudgetRule{Window: credgate.WindowFixed, Name: "trial", LimitTokens: l.Tokens, LimitUSD: l.USD,
			Code: PersonBudgetExceeded, Meter: credgate.Meter{Ledger: credgate.LedgerPriced, ID: id}}
		if !l.Since.IsZero() {
			since := l.Since
			r.Since = &since
		}
		if !l.Until.IsZero() {
			until := l.Until
			r.Until = &until
		}
		d.Rules = append(d.Rules, r)
	}
	return d
}

// budgetStateOf is one person's standing against their limit, from the core's
// answer: both windows' use, and — over — which, until when and the line.
func budgetStateOf(id string, b PersonBudget, ev credgate.BudgetEval, now time.Time) PersonBudgetState {
	st := PersonBudgetState{Principal: id, Budget: b.String(), Limit5h: b.H5, LimitWeek: b.Week}
	st.Used5h, st.Requests5h, st.UsedWeek = ev.Rules[0].Used, ev.Rules[0].Requests, ev.Rules[1].Used
	if ev.Over && ev.Rule <= 1 {
		r := ev.Rules[ev.Rule]
		var at time.Time
		st.Over, st.Window, st.Error = true, r.Name, PersonBudgetExceeded
		if r.ResetAt != nil {
			at = *r.ResetAt
			st.ResetAt = &at
		}
		st.Message = budgetMessage(r.Name, r.Used, r.Limit, at, now)
	}
	return st
}

func budgetMessage(window string, used, limit int64, at, now time.Time) string {
	name := map[string]string{"5h": "近 5 小时", "week": "近 7 天"}[window]
	msg := fmt.Sprintf("已达个人额度：%s已用 %s / 上限 %s token", name, humanTokens(used), humanTokens(limit))
	if !at.IsZero() {
		d := at.Sub(now).Round(time.Minute)
		if d < time.Minute {
			d = time.Minute
		}
		msg += "，约 " + humanDur(d) + "后恢复"
	}
	return msg + "（" + PersonBudgetExceeded + "；额度由管理员设置：fleet config budget）"
}

func humanTokens(n int64) string {
	switch {
	case n >= 1_000_000:
		return strconv.FormatFloat(float64(n)/1e6, 'f', 1, 64) + "M"
	case n >= 10_000:
		return strconv.FormatInt(n/1000, 10) + "k"
	}
	return strconv.FormatInt(n, 10)
}

func humanDur(d time.Duration) string {
	h, m := int(d.Hours()), int(d.Minutes())%60
	switch {
	case h >= 24:
		return fmt.Sprintf("%d 天 %d 小时", h/24, h%24)
	case h > 0 && m > 0:
		return fmt.Sprintf("%d 小时 %d 分钟", h, m)
	case h > 0:
		return fmt.Sprintf("%d 小时", h)
	}
	return fmt.Sprintf("%d 分钟", m)
}

// usageReport is what a login's local proxy sends: tokens per provider since
// its last report.
// usageReport is a login's local proxy's report (POST /v1/node/usage). An
// entry is either the old aggregate — {provider, tokens, requests}, one per
// provider — or, from a proxy that knows its sessions (claude-fleet#3376), one
// per (session, account, model): the worker_id it minted the session's pass
// for, and the usage by kind. tokens stays in a split entry (an older hub
// counts it); when the split is there, the split is what is filed.
type usageReport struct {
	Usage []usageEntry `json:"usage"`
	// Quota: the pool credentials' readings the machine's proxy holds
	// (fleet_node_pool_quota.go); an older proxy sends none.
	Quota []nodeQuotaReading `json:"quota,omitempty"`
}

type usageEntry struct {
	Provider   string `json:"provider"`
	Tokens     int64  `json:"tokens"`
	Requests   int64  `json:"requests"`
	WorkerID   string `json:"worker_id,omitempty"`
	Account    string `json:"account,omitempty"`
	Model      string `json:"model,omitempty"`
	In         int64  `json:"in,omitempty"`
	CacheWrite int64  `json:"cache_write,omitempty"`
	CacheRead  int64  `json:"cache_read,omitempty"`
	Out        int64  `json:"out,omitempty"`
}

// split reports whether the entry carries its usage by kind.
func (u usageEntry) split() bool {
	return u.In != 0 || u.CacheWrite != 0 || u.CacheRead != 0 || u.Out != 0
}

func (u usageEntry) valid() bool {
	if !hasString(sessionCredProviders, u.Provider) || u.Requests < 0 || u.Requests > 1e6 ||
		len(u.WorkerID) > 256 || len(u.Account) > 128 || len(u.Model) > 128 {
		return false
	}
	for _, n := range []int64{u.Tokens, u.In, u.CacheWrite, u.CacheRead, u.Out} {
		if n < 0 || n > 1e10 {
			return false
		}
	}
	return true
}

// recordUsage files a node report under principal: an aggregate entry as one
// row (its tokens as input — byte for byte the old road), a session's entry as
// its own row with repo / issue frozen from that session's lease at this
// moment, as the cluster proxy's rows are.
func (s *Server) recordUsage(principal string, rep usageReport, now time.Time) error {
	for _, e := range rep.Usage {
		if !e.valid() {
			continue
		}
		if !e.split() {
			if err := s.cred().RecordAggregate(principal, e.Provider, e.Tokens, e.Requests, now); err != nil {
				return err
			}
			continue
		}
		u := store.PoolUsage{Principal: principal, WorkerID: e.WorkerID, Account: e.Account, Provider: e.Provider,
			Model: e.Model, In: e.In, CacheWrite: e.CacheWrite, CacheRead: e.CacheRead, Out: e.Out, Requests: e.Requests, At: now}
		if repo, issue, ok, err := s.Store.LeaseForWorker(e.WorkerID, now); err == nil && ok {
			u.Repo, u.Issue = repo, issue
		}
		if err := s.cred().RecordUsage(u); err != nil {
			return err
		}
		s.trialSpendWrote(principal, now) // 超线提醒 (WACK C6)
	}
	return nil
}

// unownedUsage is a node report from a login no person is mapped to
// (claude-fleet#3376): the pool has no ownerless rows, so nothing is written —
// but it is never dropped in silence either. It raises pool_usage_unowned on
// "<endpoint_id>/<login>" (once; the row keeps the moment it was first seen)
// with what the report carried, for an admin to map the login to its person.
func (s *Server) unownedUsage(ep *store.Endpoint, host, user string, rep usageReport, now time.Time) {
	var tokens, requests int64
	for _, e := range rep.Usage {
		if !e.valid() {
			continue
		}
		if e.split() {
			tokens += e.In + e.CacheWrite + e.Out
		} else {
			tokens += e.Tokens
		}
		requests += e.Requests
	}
	if tokens <= 0 && requests <= 0 {
		return
	}
	b, _ := json.Marshal(map[string]any{"endpoint_id": ep.ID, "hostname": host, "os_user": user,
		"tokens": tokens, "requests": requests})
	sub := ep.ID + "/" + user
	if raised, err := s.Store.RaiseFleetAlert(store.AlertPoolUsageUnowned, sub, string(b), now); err != nil {
		log.Printf("node usage: raise %s %s: %v", store.AlertPoolUsageUnowned, sub, err)
	} else if raised {
		log.Printf("fleet alert: %s %s@%s — %d tokens in %d request(s) on the pool, no person mapped to this login",
			store.AlertPoolUsageUnowned, user, nodeLabel(host), tokens, requests)
	}
}

// poolUsageReport is the cluster proxy's report of ONE forwarded request
// (claude-fleet#3226): the pass it forwarded, what the hub's resolve named
// (principal / worker_id — checked against the pass, never taken from here),
// the account it went out on, and the response's own usage, by kind.
type poolUsageReport struct {
	Cred       string `json:"cred"`
	Principal  string `json:"principal,omitempty"`
	WorkerID   string `json:"worker_id,omitempty"`
	Provider   string `json:"provider"`
	Owner      string `json:"owner,omitempty"`
	Account    string `json:"account,omitempty"`
	Model      string `json:"model,omitempty"`
	In         int64  `json:"in"`
	CacheWrite int64  `json:"cache_write"`
	CacheRead  int64  `json:"cache_read"`
	Out        int64  `json:"out"`
	// Source: "" the subscription pool, "bedrock" the Bedrock fallback (task PNWW).
	Source string `json:"source,omitempty"`
}

// PoolUsageRefused is the usage report's refusal code: no pass, a pass this
// hub did not issue, or one naming another person / session than the report.
const PoolUsageRefused = "pool_usage_refused"

// poolUsagePass is the pass a report rode on, when it may carry usage: one
// that verifies now, or that verified when the request went out and has since
// expired or been revoked (the request was forwarded; its usage is still that
// person's). A pass this hub did not sign, or that its record disowns, is "".
func (s *Server) poolUsagePass(cred, provider string, now time.Time) (*sessionCredClaims, string) {
	v, c := s.verifySessionCred(cred, "", provider, false, now)
	switch {
	case c == nil:
		return nil, v.Reason
	case v.Valid, v.Revoked, v.Reason == "expired":
		return c, ""
	}
	return nil, v.Reason
}

// handleNodeUsage is a login's local proxy: GET = the login's person's
// standing, POST {usage:[…]} = add, then the standing.
func (s *Server) handleNodeUsage(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	if r.Method != http.MethodGet && r.Method != http.MethodPost {
		httpError(w, http.StatusMethodNotAllowed, "GET or POST {usage:[{provider, tokens, requests}]}")
		return
	}
	ep, ok := s.nodeEndpoint(w, r)
	if !ok {
		return
	}
	now := s.budgetClock()
	host, user := s.nodeIdentity(ep)
	var rep usageReport
	if r.Method == http.MethodPost {
		if err := readOptionalJSON(r, &rep); err != nil {
			httpError(w, http.StatusBadRequest, "body must be {usage:[{provider, tokens, requests}]}")
			return
		}
	}
	// the login's owner: the machine's account, else the login row bound to
	// this very endpoint (a node's machine name may drift — claude-fleet#2212)
	principal, err := s.principalOnNode(ep.ID, host, user)
	if r.Method == http.MethodPost && len(rep.Quota) > 0 {
		person := principal
		if err != nil {
			person = ""
		}
		s.nodePoolQuota(ep, person, rep.Quota, time.Now())
	}
	if err != nil {
		// no person for this login: nothing to count against, nothing refused —
		// and its usage raised, never dropped in silence (claude-fleet#3376)
		if errors.Is(err, store.ErrNoPrincipal) {
			s.unownedUsage(ep, host, user, rep, now)
		}
		writeJSON(w, http.StatusOK, PersonBudgetState{Message: "no person is mapped to " + user + "@" + host})
		return
	}
	if r.Method == http.MethodPost {
		if err := s.recordUsage(principal, rep, now); err != nil {
			httpError(w, http.StatusInternalServerError, err.Error())
			return
		}
		if _, err := s.Store.ClearFleetAlert(store.AlertPoolUsageUnowned, ep.ID+"/"+user, now); err != nil {
			log.Printf("node usage: clear %s: %v", store.AlertPoolUsageUnowned, err)
		}
	}
	st, err := s.personBudgetState(principal, now)
	if err != nil {
		httpError(w, http.StatusInternalServerError, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, st)
}

// handleCredProxyUsage is the cluster proxy: POST one forwarded request's
// usage with the pass it rode on (claude-fleet#3226). The row is filed under
// the pass's principal and session — a report with no pass, a pass that does
// not verify, or a principal / worker_id the pass does not carry is refused
// 403 pool_usage_refused and writes nothing — with repo / issue read from the
// session's lease at this moment.
func (s *Server) handleCredProxyUsage(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	if r.Method != http.MethodPost {
		httpError(w, http.StatusMethodNotAllowed, "POST {cred, provider, in, cache_write, cache_read, out, …}")
		return
	}
	if s.CredProxyToken == "" {
		sessionCredRefuse(w, http.StatusServiceUnavailable, CredProxyOff,
			"the cluster credential proxy is off on this hub (no CCQUOTA_FLEET_CREDPROXY_TOKEN)")
		return
	}
	if !constantTimeEqual(bearer(r), s.CredProxyToken) {
		sessionCredRefuse(w, http.StatusUnauthorized, "unauthenticated", "the credential proxy's token is required")
		return
	}
	var rep poolUsageReport
	if err := readOptionalJSON(r, &rep); err != nil || !hasString(sessionCredProviders, rep.Provider) || !store.ValidUsageSource(rep.Source) {
		httpError(w, http.StatusBadRequest, "body must be {cred, provider, in, cache_write, cache_read, out, source?, …}")
		return
	}
	for _, n := range []int64{rep.In, rep.CacheWrite, rep.CacheRead, rep.Out} {
		if n < 0 || n > 1e10 {
			httpError(w, http.StatusBadRequest, "a token count is out of range")
			return
		}
	}
	if rep.Cred == "" {
		sessionCredRefuse(w, http.StatusForbidden, PoolUsageRefused, "a usage report carries the session pass it rode on")
		return
	}
	now := s.budgetClock()
	c, why := s.poolUsagePass(rep.Cred, rep.Provider, time.Now())
	switch {
	case c == nil:
		sessionCredRefuse(w, http.StatusForbidden, PoolUsageRefused, "session pass refused: "+why)
		return
	case rep.Principal != "" && rep.Principal != c.Principal:
		sessionCredRefuse(w, http.StatusForbidden, PoolUsageRefused, "the report names another principal than its pass")
		return
	case rep.WorkerID != "" && rep.WorkerID != c.WorkerID:
		sessionCredRefuse(w, http.StatusForbidden, PoolUsageRefused, "the report names another session than its pass")
		return
	}
	u := store.PoolUsage{Principal: c.Principal, WorkerID: c.WorkerID, Account: rep.Account, Provider: rep.Provider,
		Model: rep.Model, In: rep.In, CacheWrite: rep.CacheWrite, CacheRead: rep.CacheRead, Out: rep.Out, Requests: 1, At: now,
		Source: rep.Source}
	if rep.Owner != "" && rep.Owner != c.Principal {
		u.Account = rep.Owner + "/" + rep.Account
	}
	if repo, issue, ok, err := s.Store.LeaseForWorker(c.WorkerID, now); err == nil && ok {
		u.Repo, u.Issue = repo, issue
	}
	u.Tenant = s.svcPassTenant(c) // a service run's tenant (claude-fleet#4006)
	if err := s.cred().RecordUsage(u); err != nil {
		httpError(w, http.StatusInternalServerError, err.Error())
		return
	}
	s.trialSpendWrote(c.Principal, now) // 超线提醒 (WACK C6)
	st, err := s.personBudgetState(c.Principal, now)
	if err != nil {
		httpError(w, http.StatusInternalServerError, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, st)
}

// handleFleetPersonUsage is GET /v1/fleet/person-usage, cut by role (我的用量,
// claude-fleet#2519): the operator's door and an admin read everyone with a
// budget or usage this week (?principal= narrows it); a user reads only their
// own, whatever ?principal= says, and an admin their own with ?mine=1. One
// person's answer also carries `days`, their tokens per UTC day this week —
// the curve the page draws under the budget.
func (s *Server) handleFleetPersonUsage(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	if r.Method != http.MethodGet {
		httpError(w, http.StatusMethodNotAllowed, "GET")
		return
	}
	now := s.budgetClock()
	pid := principalOf(r.Context())
	mine := memberRole(roleOf(r.Context())) || r.URL.Query().Get("mine") != ""
	if mine && pid == "" {
		// The operator's door asking for its own: it is nobody.
		writeJSON(w, http.StatusOK, map[string]any{"people": []PersonBudgetState{}, "days": []PersonUsageDay{}})
		return
	}
	who := strings.TrimSpace(r.URL.Query().Get("principal"))
	if mine {
		who = pid
	}
	st, err := s.personBudgetStates(who, now)
	if err != nil {
		httpError(w, http.StatusInternalServerError, err.Error())
		return
	}
	for i := range st {
		if p, err := s.Store.Principal(st[i].Principal); err == nil {
			st[i].DisplayName = p.DisplayName
		}
	}
	pids := make([]string, len(st))
	for i := range st {
		pids[i] = st[i].Principal
	}
	views := s.workingViews(pids, now)
	for i := range st {
		if v, ok := views[st[i].Principal]; ok && (v.Limit > 0 || v.Now > 0 || v.Queued > 0) {
			st[i].Working = &v
		}
	}
	out := map[string]any{"people": st}
	if who != "" {
		days, err := s.personUsageDays(who, now)
		if err != nil {
			httpError(w, http.StatusInternalServerError, err.Error())
			return
		}
		out["days"] = days
	}
	writeJSON(w, http.StatusOK, out)
}

// PersonUsageDay is one UTC day of one person's counted tokens.
type PersonUsageDay struct {
	Day    string `json:"day"` // YYYY-MM-DD, UTC
	Tokens int64  `json:"tokens"`
}

// personUsageDays is principal's tokens for each of the 7 UTC days ending
// today, oldest first; a day with nothing is 0.
func (s *Server) personUsageDays(principal string, now time.Time) ([]PersonUsageDay, error) {
	today := now.UTC().Truncate(24 * time.Hour)
	first := today.AddDate(0, 0, -6)
	rows, err := s.cred().PersonUsage(principal, first)
	if err != nil {
		return nil, err
	}
	out := make([]PersonUsageDay, 7)
	for i := range out {
		out[i].Day = first.AddDate(0, 0, i).Format("2006-01-02")
	}
	for _, r := range rows {
		if i := int(store.PersonBucketStart(r.Bucket).Sub(first) / (24 * time.Hour)); i >= 0 && i < len(out) {
			out[i].Tokens += r.Tokens
		}
	}
	return out, nil
}
