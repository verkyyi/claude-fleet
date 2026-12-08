package credgate

import (
	"fmt"
	"log"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/shared/pricing"
)

// Budget evaluation (docs/dev/CRED-GATEWAY.md §4), moved from hub/api in P1
// ③b: the hub translates its rules — a person's limit, a trial's terms, an
// organization's and a service's (and its tenants') ceilings — into the
// generic documents below and hands them over in-process; the core sums its
// own ledger against them and answers where each subject stands. A remote core
// (③c) reads the same documents from what the hub pushed (BudgetSource).
//
// The answer is numbers, never words: the refusal line a session shows is the
// hub's, written from the numbers (fleet_person_budget.go and its kin).
// A plan's allowance (tm_pay.go's cursor and grants) is not here yet: its
// ledger cursor lives in the hub's own transaction (§7 «跨边界的事务», ③c).

// Budget windows.
const (
	WindowRolling = "rolling"
	WindowFixed   = "fixed"
)

// Budget ledgers: which of the core's ledgers a rule counts.
const (
	// LedgerPerson: a principal's pool usage in ten-minute buckets (input +
	// cache write + output; requests too) — a person's limit.
	LedgerPerson = "person"
	// LedgerOrg: every row filed under an organization.
	LedgerOrg = "org"
	// LedgerSvc: a service's buckets, every tenant or one (ByTenant).
	LedgerSvc = "svc"
	// LedgerPriced: a principal's pool usage by model since a moment, its
	// tokens counted and priced at API rates — a trial's terms.
	LedgerPriced = "priced"
)

// BudgetSpans are a rolling rule's spans.
var BudgetSpans = map[string]time.Duration{
	"5h":  5 * time.Hour,
	"24h": 24 * time.Hour,
	"7d":  7 * 24 * time.Hour,
	"30d": 30 * 24 * time.Hour,
}

// BudgetDoc is one subject's rules (§4's PutBudget body). The first rule over
// wins, in order.
type BudgetDoc struct {
	Subject string       `json:"subject"`
	Version int64        `json:"version,omitempty"`
	Rules   []BudgetRule `json:"rules"`
}

// BudgetRule is one window held against one ledger.
type BudgetRule struct {
	Window string `json:"window"` // rolling | fixed
	// Name is the caller's word for the window, given back in the answer
	// (5h, week, day, month, trial).
	Name string `json:"name,omitempty"`
	// Span (rolling): 5h | 24h | 7d | 30d.
	Span string `json:"span,omitempty"`
	// Since / Until (fixed): what counts is since Since; past Until the rule
	// is over whatever was used.
	Since *time.Time `json:"since,omitempty"`
	Until *time.Time `json:"until,omitempty"`
	// LimitTokens / LimitUSD: 0 = no limit on that measure (the rule is still
	// summed, for the answer).
	LimitTokens int64   `json:"limit_tokens,omitempty"`
	LimitUSD    float64 `json:"limit_usd,omitempty"`
	Code        string  `json:"code,omitempty"`
	Meter       Meter   `json:"meter"`
	// Words is the line a refusal by this rule says, its numbers filled in
	// by BudgetWords (§4 «文案由文档带», P1 ③c): a remote core has no hub to
	// write it. Embedded the hub writes the line itself and leaves it empty.
	Words string `json:"words,omitempty"`
	// WordsWhy is a fixed rule's line by why it is over (until | tokens |
	// usd), when they differ; Words otherwise.
	WordsWhy map[string]string `json:"words_why,omitempty"`
}

// Meter names the rows a rule counts.
type Meter struct {
	Ledger string `json:"ledger"`
	// ID is the principal / organization / service the rows are filed under.
	ID string `json:"id"`
	// Tenant / ByTenant (svc): only the rows of that tenant ("" too).
	Tenant   string `json:"tenant,omitempty"`
	ByTenant bool   `json:"by_tenant,omitempty"`
}

// RuleState is where one rule stands.
type RuleState struct {
	Name     string  `json:"name"`
	Used     int64   `json:"used"`
	Requests int64   `json:"requests,omitempty"`
	Limit    int64   `json:"limit"`
	SpentUSD float64 `json:"spent_usd,omitempty"`
	LimitUSD float64 `json:"limit_usd,omitempty"`
	Over     bool    `json:"over"`
	// Why a fixed rule is over: until | tokens | usd.
	Why     string     `json:"why,omitempty"`
	ResetAt *time.Time `json:"reset_at,omitempty"`
}

// BudgetEval is where one subject stands: each rule, and the first over.
type BudgetEval struct {
	Subject string      `json:"subject"`
	Rules   []RuleState `json:"rules"`
	Over    bool        `json:"over"`
	Rule    int         `json:"rule"` // the index of the first rule over; -1 none
	Code    string      `json:"code,omitempty"`
}

// BudgetSample is one counted row of a rolling ledger: when it counts (a
// bucket's end, a row's moment), its tokens, requests and tenant.
type BudgetSample struct {
	At       time.Time
	Tokens   int64
	Requests int64
	Tenant   string
}

// EvalRolling holds rows (oldest first) to each rolling rule at now — the
// evaluation EvalBudgets runs over the core's ledger, for a caller that has
// already read the rows through the core (a page showing a service's
// standing beside its usage). Rules that are not rolling come back zero.
func EvalRolling(rules []BudgetRule, rows []BudgetSample, now time.Time) []RuleState {
	out := make([]RuleState, len(rules))
	for i, r := range rules {
		if r.Window != WindowRolling {
			out[i] = RuleState{Name: r.Name, Limit: r.LimitTokens, LimitUSD: r.LimitUSD}
			continue
		}
		out[i] = evalRolling(r, budgetMaxSpan(rules, r.Meter), rows, now)
	}
	return out
}

// evalRolling: the rows inside the rule's span, summed; over at or past the
// limit, freeing up when enough of the oldest rows leave the window. A shorter
// span keeps the rows whose moment is not before now − span; the longest keeps
// the rows its ledger read would have returned at now − span: the ledger reads
// by the whole second (an organization's rows) or by the bucket, whose end is
// never before the read's start — so the cut there is now − span, truncated
// to the second.
//
// The longest span once counted every row it was handed. That was the same
// only while every caller handed in rows read at now − that span; rows from a
// wider read were counted from before the window.
func evalRolling(r BudgetRule, max time.Duration, rows []BudgetSample, now time.Time) RuleState {
	st := RuleState{Name: r.Name, Limit: r.LimitTokens, LimitUSD: r.LimitUSD}
	span := BudgetSpans[r.Span]
	cut := now.Add(-span)
	var in []BudgetSample
	for _, s := range rows {
		if r.Meter.ByTenant && s.Tenant != r.Meter.Tenant {
			continue
		}
		if span != max && s.At.Before(cut) || span == max && s.At.Before(cut.Truncate(time.Second)) {
			continue
		}
		in = append(in, s)
		st.Used += s.Tokens
		st.Requests += s.Requests
	}
	if r.LimitTokens > 0 && st.Used >= r.LimitTokens {
		st.Over = true
		left := st.Used
		for _, s := range in {
			left -= s.Tokens
			if left < r.LimitTokens {
				at := s.At.Add(span)
				st.ResetAt = &at
				break
			}
		}
	}
	return st
}

// SvcSamples is a service's buckets as samples (a bucket counts at its end).
func SvcSamples(rows []SvcUsageRow) []BudgetSample {
	out := make([]BudgetSample, 0, len(rows))
	for _, r := range rows {
		out = append(out, BudgetSample{At: personBucketEnd(r.Bucket), Tokens: r.Tokens(), Requests: r.Requests, Tenant: r.Tenant})
	}
	return out
}

type ledgerKey struct {
	ledger, id string
	since      time.Time
}

// EvalBudgets evaluates each document over the core's ledger at now. A
// rolling ledger that cannot be read is an error; a trial's priced read that
// fails counts nothing (it is logged), as the hub's reading did.
func (e embedded) EvalBudgets(docs []BudgetDoc, now time.Time) ([]BudgetEval, error) {
	cache := map[ledgerKey][]BudgetSample{}
	// one read of the person ledger for a batch (the everyone list): every
	// document's person rules read from the same moment
	var persons []string
	var since time.Time
	same := true
	for _, d := range docs {
		for _, r := range d.Rules {
			if r.Window != WindowRolling || r.Meter.Ledger != LedgerPerson {
				continue
			}
			s := now.Add(-budgetMaxSpan(d.Rules, r.Meter))
			if len(persons) > 0 && !s.Equal(since) {
				same = false
			}
			persons, since = append(persons, r.Meter.ID), s
			break
		}
	}
	if len(persons) > 1 && same {
		rows, err := e.d.Store.PersonUsageSince("", since)
		if err != nil {
			return nil, err
		}
		for _, p := range persons {
			cache[ledgerKey{LedgerPerson, p, since}] = nil
		}
		for _, r := range rows {
			k := ledgerKey{LedgerPerson, r.Principal, since}
			if _, asked := cache[k]; asked {
				cache[k] = append(cache[k], BudgetSample{At: personBucketEnd(r.Bucket), Tokens: r.Tokens, Requests: r.Requests})
			}
		}
	}
	out := make([]BudgetEval, 0, len(docs))
	for _, d := range docs {
		ev := BudgetEval{Subject: d.Subject, Rule: -1, Rules: make([]RuleState, len(d.Rules))}
		for i, r := range d.Rules {
			st := RuleState{Name: r.Name, Limit: r.LimitTokens, LimitUSD: r.LimitUSD}
			switch r.Window {
			case WindowRolling:
				if _, ok := BudgetSpans[r.Span]; !ok {
					return nil, fmt.Errorf("budget %s: unknown span %q", d.Subject, r.Span)
				}
				rows, err := e.budgetRows(cache, r.Meter, now.Add(-budgetMaxSpan(d.Rules, r.Meter)))
				if err != nil {
					return nil, err
				}
				st = evalRolling(r, budgetMaxSpan(d.Rules, r.Meter), rows, now)
			case WindowFixed:
				if r.LimitTokens > 0 || r.LimitUSD > 0 {
					var since time.Time
					if r.Since != nil {
						since = *r.Since
					}
					rows, err := e.d.Store.PersonModelUsageSince(r.Meter.ID, since)
					if err != nil {
						log.Printf("fleet: member limits of %s: %v", r.Meter.ID, err)
						rows = nil
					}
					if r.LimitTokens > 0 {
						for _, m := range rows {
							st.Used += m.In + m.CacheWrite + m.Out
						}
					}
					if r.LimitUSD > 0 {
						st.SpentUSD = PriceUsage(rows)
					}
				}
				switch {
				case r.Until != nil && !now.Before(*r.Until):
					st.Over, st.Why = true, "until"
				case r.LimitTokens > 0 && st.Used >= r.LimitTokens:
					st.Over, st.Why = true, "tokens"
				case r.LimitUSD > 0 && st.SpentUSD >= r.LimitUSD:
					st.Over, st.Why = true, "usd"
				}
			default:
				return nil, fmt.Errorf("budget %s: unknown window %q", d.Subject, r.Window)
			}
			ev.Rules[i] = st
			if st.Over && !ev.Over {
				ev.Over, ev.Rule, ev.Code = true, i, r.Code
			}
		}
		out = append(out, ev)
	}
	return out, nil
}

// budgetMaxSpan is the longest rolling span over m in rules.
func budgetMaxSpan(rules []BudgetRule, m Meter) time.Duration {
	var max time.Duration
	for _, r := range rules {
		if r.Window == WindowRolling && r.Meter.Ledger == m.Ledger && r.Meter.ID == m.ID && BudgetSpans[r.Span] > max {
			max = BudgetSpans[r.Span]
		}
	}
	return max
}

const personUsageBucket = 10 * time.Minute

func personBucketStart(b int64) time.Time {
	return time.Unix(b*int64(personUsageBucket/time.Second), 0).UTC()
}

func personBucketEnd(b int64) time.Time { return personBucketStart(b).Add(personUsageBucket) }

// budgetRows reads one rolling ledger since since, once per call.
func (e embedded) budgetRows(cache map[ledgerKey][]BudgetSample, m Meter, since time.Time) ([]BudgetSample, error) {
	k := ledgerKey{m.Ledger, m.ID, since}
	if rows, ok := cache[k]; ok {
		return rows, nil
	}
	var out []BudgetSample
	switch m.Ledger {
	case LedgerPerson:
		rows, err := e.d.Store.PersonUsageSince(m.ID, since)
		if err != nil {
			return nil, err
		}
		for _, r := range rows {
			out = append(out, BudgetSample{At: personBucketEnd(r.Bucket), Tokens: r.Tokens, Requests: r.Requests})
		}
	case LedgerOrg:
		rows, err := e.d.Store.OrgUsageSince(m.ID, since)
		if err != nil {
			return nil, err
		}
		for _, r := range rows {
			out = append(out, BudgetSample{At: r.At, Tokens: r.Tokens})
		}
	case LedgerSvc:
		// the service ledger is read from the start of since's bucket
		from := personBucketStart(since.Unix() / int64(personUsageBucket/time.Second))
		rows, err := e.d.Store.SvcUsageSince(m.ID, "", from, time.Time{})
		if err != nil {
			return nil, err
		}
		out = SvcSamples(rows)
	default:
		return nil, fmt.Errorf("budget: unknown ledger %q", m.Ledger)
	}
	cache[k] = out
	return out, nil
}

// UnpricedRates is what a model with no rates is priced at: the Opus tier.
var UnpricedRates = pricing.Rates{Input: 5, Output: 25, CacheWrite5m: 6.25, CacheRead: 0.5}

// PriceUsage prices usage rows at API rates (pricing.RatesFor; a model the
// table lacks at UnpricedRates).
func PriceUsage(rows []PersonModelUsage) float64 {
	const perM = 1_000_000.0
	var usd float64
	for _, r := range rows {
		rt, ok := pricing.RatesFor(r.Model)
		if !ok {
			rt = UnpricedRates
		}
		cw := rt.CacheWrite5m
		if cw == 0 {
			cw = rt.Input
		}
		usd += float64(r.In)/perM*rt.Input + float64(r.Out)/perM*rt.Output +
			float64(r.CacheWrite)/perM*cw + float64(r.CacheRead)/perM*rt.CacheRead
	}
	return usd
}

// PersonUsage is the per-person ledger's buckets since since (§2.14), for one
// person or everyone ("").
func (e embedded) PersonUsage(principal string, since time.Time) ([]PersonUsageRow, error) {
	return e.d.Store.PersonUsageSince(principal, since)
}

// PricedUsage is principal's pool usage by model since since (§2.14).
func (e embedded) PricedUsage(principal string, since time.Time) ([]PersonModelUsage, error) {
	return e.d.Store.PersonModelUsageSince(principal, since)
}

// SvcUsage is a service's buckets (one tenant, or every one for "") in
// [since, until) — until zero = open (§2.14).
func (e embedded) SvcUsage(principal, tenant string, since, until time.Time) ([]SvcUsageRow, error) {
	return e.d.Store.SvcUsageSince(principal, tenant, since, until)
}

// RecordUsage files one row of the ledger (§2.10). The caller has stamped it
// (task, tenant) and checked it.
func (e embedded) RecordUsage(u PoolUsage) error { return e.d.Store.AddPoolUsage(u) }

// RecordAggregate files a login's local proxy's aggregate report (its tokens
// as input, requests as reported), as one ledger row (§2.10).
func (e embedded) RecordAggregate(principal, provider string, tokens, requests int64, now time.Time) error {
	return e.d.Store.AddPersonUsage(principal, provider, tokens, requests, now)
}
