package credgate

import (
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"strconv"
	"strings"
)

// What a service's standing pass may cover (docs/dev/CRED-GATEWAY.md §6.2,
// docs/dev/FLEET-HUB.md «A service's standing pass»). Codex by default — the
// rule the standing pass was born with: the cluster's subscriptions serve
// Codex. fleet.svc.<name>.providers opens it, per service, to Claude as well
// ("codex,claude"), to Claude alone ("claude"), and to DeepSeek
// ("codex,deepseek", "deepseek" …: the central proxy's /v1/proxy/deepseek/
// route, a paid API key; the service's credential allowlist applies as for
// any provider — a named list must name the DeepSeek key, "*" covers it).
// The setting is a policy key (pushed to a core that runs on its own), so
// the hub's /v1/svc/pass and the core's own pass:self mint read the same word.

// SvcStandingProvidersAll is every provider a standing pass can be opened to
// (a subset of PassProviders, in the order the refusal names them).
var SvcStandingProvidersAll = []string{Codex, Claude, DeepSeek}

// SvcProvidersKey is the policy key a service's standing-pass providers live in.
func SvcProvidersKey(principal string) string {
	return "fleet.svc." + strings.TrimPrefix(principal, "svc:") + ".providers"
}

// svcPolicySuffixes are the per-service policy keys (fleet.svc.<name><suffix>).
var svcPolicySuffixes = []string{".tenants", ".yield_pct", ".providers", ".pass_rate"}

// SvcPolicyName is the service a per-service policy key is about
// (fleet.svc.<name>.tenants · .yield_pct · .providers · .pass_rate), ok false for any
// other key.
func SvcPolicyName(k string) (string, bool) {
	rest, ok := strings.CutPrefix(k, "fleet.svc.")
	if !ok {
		return "", false
	}
	for _, suf := range svcPolicySuffixes {
		if name, ok := strings.CutSuffix(rest, suf); ok && name != "" {
			return name, true
		}
	}
	return "", false
}

// SvcStandingProviders reads a providers body: a comma list of codex /
// claude / deepseek. Unknown words are dropped; nothing left (or no setting)
// is the default, Codex alone.
func SvcStandingProviders(body string) []string {
	var out []string
	for _, w := range strings.Split(body, ",") {
		w = strings.ToLower(strings.TrimSpace(w))
		if svcHas(SvcStandingProvidersAll, w) && !svcHas(out, w) {
			out = append(out, w)
		}
	}
	if len(out) == 0 {
		return []string{Codex}
	}
	return out
}

// SvcStandingAsk is what a mint's asked providers become against what the
// service is opened to: nothing asked ⇒ Codex when it is open, else Claude
// when it is open, else DeepSeek (a service opened to DeepSeek alone) —
// DeepSeek, a paid API key, is never added to a pass that did not ask for it
// while a subscription provider is open; each asked provider must be open,
// else the refusal's words (a 400).
func SvcStandingAsk(asked, open []string) ([]string, string) {
	if len(asked) == 0 {
		for _, p := range []string{Codex, Claude, DeepSeek} {
			if svcHas(open, p) {
				return []string{p}, ""
			}
		}
		return nil, "a standing service pass covers nothing for this service (opened to deepseek alone, which needs a service budget)"
	}
	var out []string
	for _, p := range asked {
		if !svcHas(open, p) {
			return nil, "a standing service pass covers " + strings.Join(open, ", ") +
				" for this service (fleet.svc.<name>.providers opens it to " + strings.Join(SvcStandingProvidersAll, ", ") +
				"; deepseek also needs a service budget, fleet.svc_budget.<name>)"
		}
		if !svcHas(out, p) {
			out = append(out, p)
		}
	}
	return out, ""
}

func svcHas(list []string, p string) bool {
	for _, x := range list {
		if x == p {
			return true
		}
	}
	return false
}

// StandingSvcPass says whether a pass is a service's standing pass (its
// principal a service, its worker svc-standing/<name>).
func StandingSvcPass(principal, workerID string) bool {
	return IsSvcPrincipal(principal) && strings.HasPrefix(workerID, SvcStandingWorkerPrefix)
}

// SvcStandingNarrow is have less every provider no longer open (a renewal
// keeps only what the service is still opened to).
func SvcStandingNarrow(have, open []string) []string {
	var out []string
	for _, p := range have {
		if svcHas(open, p) {
			out = append(out, p)
		}
	}
	return out
}

// svcStandingOpen is what principal's standing pass may cover now (the
// pushed / settings word, read live), DeepSeek only under an effective
// budget (svcBudgeted); opened is the word alone.
func (e embedded) svcStandingOpen(principal string) (usable, opened []string, err error) {
	body, _, err := e.d.Policies.Policy(SvcProvidersKey(principal))
	if err != nil {
		return nil, nil, err
	}
	opened = SvcStandingProviders(body)
	if !svcHas(opened, DeepSeek) {
		return opened, opened, nil
	}
	budgeted, err := e.svcBudgeted(principal)
	if err != nil {
		return nil, nil, err
	}
	return SvcStandingUsable(opened, budgeted), opened, nil
}

// SvcStandingClaudeWhy is "" when the service's allowlist names the Claude
// subscriptions its standing pass may draw, else why not. listed is the
// service's Claude sources (Sources(principal, "", Claude)): under a named
// list those are exactly the Claude accounts it names, so an ID that is a
// Codex or DeepSeek credential (cred:<sha> like any other) never counts as a
// Claude one. "*" (or no list) does not name Claude here: before a standing
// pass could cover Claude, many services were given "*", and opening Claude
// must not hand them the whole Claude pool (svc runs keep "*" as they were).
func SvcStandingClaudeWhy(pol SourcePolicy, principal string, listed []Credential) string {
	u := pol.User
	if u.Set && !u.All && !u.None && u.Bad == "" && len(listed) > 0 {
		return ""
	}
	name := strings.TrimPrefix(principal, "svc:")
	return "service " + principal + "'s allowlist (fleet.cred_allow.user." + principal + ") names no Claude subscription it can use: " +
		"for a standing pass \"*\" does not cover Claude — list the Claude accounts " + name + " may use"
}

// A service's standing pass at the central proxy: its own per-pass limit,
// fleet.svc.<name>.pass_rate — "<rate>/<burst>" (requests a second per proxy
// replica, at least 0.01; the bucket's size), "<rate>" (burst = rate), or "off" (none of its
// own: the proxy's replica-wide limit, as for every other pass). No setting is
// the default, 30/s with a burst of 120: one pass carries all of a service's
// traffic, and a loop in it must not run the pool dry. A person's pass and a
// service's run pass carry no limit of their own (as before).
const (
	SvcPassRateDefault  = 30
	SvcPassBurstDefault = 120
	SvcPassRateMin      = 0.01
)

// SvcPassRateKey is the policy key a service's standing-pass limit lives in.
func SvcPassRateKey(principal string) string {
	return "fleet.svc." + strings.TrimPrefix(principal, "svc:") + ".pass_rate"
}

// SvcPassRate reads a pass_rate body: rate, burst, ok. "" ⇒ the default;
// "off" ⇒ 0, 0; anything unreadable ⇒ ok false.
func SvcPassRate(body string) (float64, int, bool) {
	body = strings.ToLower(strings.TrimSpace(body))
	switch body {
	case "":
		return SvcPassRateDefault, SvcPassBurstDefault, true
	case "off":
		return 0, 0, true
	}
	r, b, slash := strings.Cut(body, "/")
	rate, err := strconv.ParseFloat(strings.TrimSpace(r), 64)
	// at least 0.01/s: the proxy's wait is (1-tokens)/rate as a Duration,
	// which a smaller rate overflows
	if err != nil || math.IsNaN(rate) || rate < SvcPassRateMin || rate > 100000 {
		return 0, 0, false
	}
	burst := int(math.Ceil(rate))
	if slash {
		n, err := strconv.Atoi(strings.TrimSpace(b))
		if err != nil || n < 1 || n > 1000000 {
			return 0, 0, false
		}
		burst = n
	}
	return rate, burst, true
}

// svcPassLimit is the limit a resolve answer carries for this pass: a
// service's standing pass gets its service's (read live — a change reaches
// the proxy within its cache life), every other pass 0, 0. A setting that
// cannot be read (or a word written past the hub's check) is the default.
func (e embedded) svcPassLimit(principal, workerID string) (float64, int) {
	if !StandingSvcPass(principal, workerID) {
		return 0, 0
	}
	body, _, err := e.d.Policies.Policy(SvcPassRateKey(principal))
	if err != nil {
		return SvcPassRateDefault, SvcPassBurstDefault
	}
	rate, burst, ok := SvcPassRate(body)
	if !ok {
		return SvcPassRateDefault, SvcPassBurstDefault
	}
	return rate, burst
}

// A standing pass open to DeepSeek — a paid API key — needs its service to
// have an effective budget: without one only its pass_rate would cap the
// spend. "Effective" is one rule, read the same way by the hub's two setting
// writes (providers, svc_budget), its mint, the core's self-mint and every
// verify: at least one window with a positive ceiling.

// SvcBudgetKeyPrefix + <name> is a service's whole budget (the hub's
// fleet.svc_budget.<name>).
const SvcBudgetKeyPrefix = "fleet.svc_budget."

// ParseTokens reads a token count: 200000, 200k, 2M.
func ParseTokens(s string) (int64, error) {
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
		return 0, errors.New("a token count (e.g. 200000, 200k, 2M)")
	}
	return int64(f * float64(mul)), nil
}

// ParseSvcBudget reads a service budget body, "day=2M,week=10M" (either half
// may be left out): its day and week ceilings, 0 = none on that window.
func ParseSvcBudget(v string) (day, week int64, err error) {
	fields := strings.FieldsFunc(v, func(r rune) bool { return r == ',' || r == ' ' || r == ';' })
	if len(fields) == 0 {
		return 0, 0, errors.New("a service budget is day=<tokens>,week=<tokens> (either half may be left out)")
	}
	for _, f := range fields {
		k, n, ok := strings.Cut(f, "=")
		if !ok {
			return 0, 0, fmt.Errorf("%q: want day=<tokens> or week=<tokens>", f)
		}
		t, err := ParseTokens(n)
		if err != nil {
			return 0, 0, fmt.Errorf("%q: %v", f, err)
		}
		switch strings.ToLower(strings.TrimSpace(k)) {
		case "day", "24h", "1d", "d":
			day = t
		case "week", "7d", "w":
			week = t
		default:
			return 0, 0, fmt.Errorf("%q: the windows are day and week", f)
		}
	}
	return day, week, nil
}

// SvcBudgetEffective says whether a service budget body caps anything: it
// reads, and some window has a positive ceiling ("", "day=0" do not).
func SvcBudgetEffective(body string) bool {
	day, week, err := ParseSvcBudget(body)
	return err == nil && (day > 0 || week > 0)
}

func budgetRulesEffective(rules []BudgetRule) bool {
	for _, r := range rules {
		if r.LimitTokens > 0 || r.LimitUSD > 0 {
			return true
		}
	}
	return false
}

// SvcStandingUsable is open less DeepSeek when the service has no effective
// budget: what a standing pass may actually cover.
func SvcStandingUsable(open []string, budgeted bool) []string {
	if budgeted || !svcHas(open, DeepSeek) {
		return open
	}
	var out []string
	for _, p := range open {
		if p != DeepSeek {
			out = append(out, p)
		}
	}
	return out
}

// SvcNoBudgetWhy is the words for DeepSeek dropped for want of a budget.
func SvcNoBudgetWhy(principal string) string {
	return "deepseek is a paid API key and service " + principal + " has no budget (" + SvcBudgetKeyPrefix + strings.TrimPrefix(principal, "svc:") + ")"
}

// svcBudgeted says whether principal has an effective budget: the hub's
// setting (an embedded core reads fleet.svc_budget.<name>), the pushed
// svc:<name> document (a core on its own), or a pass:self caller's own
// ceiling on its record.
func (e embedded) svcBudgeted(principal string) (bool, error) {
	if body, ok, err := e.d.Budgets.Budget(SvcBudgetKeyPrefix + strings.TrimPrefix(principal, "svc:")); err != nil {
		return false, err
	} else if ok && SvcBudgetEffective(body) {
		return true, nil
	}
	if body, ok, err := e.d.Budgets.Budget(principal); err != nil {
		return false, err
	} else if ok {
		var d BudgetDoc
		if json.Unmarshal([]byte(body), &d) == nil && budgetRulesEffective(d.Rules) {
			return true, nil
		}
	}
	if ph, ok := e.d.Hub.(*pushedHub); ok && ph.ownCap != nil {
		own, err := ph.ownCap(principal)
		if err != nil {
			return false, err
		}
		if own != nil && budgetRulesEffective(own.Rules) {
			return true, nil
		}
	}
	return false, nil
}
