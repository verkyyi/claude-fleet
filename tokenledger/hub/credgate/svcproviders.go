package credgate

import (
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
		return append([]string(nil), open...), ""
	}
	var out []string
	for _, p := range asked {
		if !svcHas(open, p) {
			return nil, "a standing service pass covers " + strings.Join(open, ", ") +
				" for this service (fleet.svc.<name>.providers opens it to " + strings.Join(SvcStandingProvidersAll, ", ") + ")"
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
// pushed / settings word, read live).
func (e embedded) svcStandingOpen(principal string) ([]string, error) {
	body, _, err := e.d.Policies.Policy(SvcProvidersKey(principal))
	if err != nil {
		return nil, err
	}
	return SvcStandingProviders(body), nil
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
