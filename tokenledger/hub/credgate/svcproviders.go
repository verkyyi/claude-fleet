package credgate

import "strings"

// What a service's standing pass may cover (docs/dev/CRED-GATEWAY.md §6.2,
// docs/dev/FLEET-HUB.md «A service's standing pass»). Codex by default — the
// rule the standing pass was born with: the cluster's subscriptions serve
// Codex. fleet.svc.<name>.providers opens it, per service, to Claude as well
// ("codex,claude") or to Claude alone ("claude"). The setting is a policy key
// (pushed to a core that runs on its own), so the hub's /v1/svc/pass and the
// core's own pass:self mint read the same word.

// SvcStandingProvidersAll is every provider a standing pass can be opened to.
var SvcStandingProvidersAll = []string{Codex, Claude}

// SvcProvidersKey is the policy key a service's standing-pass providers live in.
func SvcProvidersKey(principal string) string {
	return "fleet.svc." + strings.TrimPrefix(principal, "svc:") + ".providers"
}

// svcPolicySuffixes are the per-service policy keys (fleet.svc.<name><suffix>).
var svcPolicySuffixes = []string{".tenants", ".yield_pct", ".providers"}

// SvcPolicyName is the service a per-service policy key is about
// (fleet.svc.<name>.tenants · .yield_pct · .providers), ok false for any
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
// claude. Unknown words are dropped; nothing left (or no setting) is the
// default, Codex alone.
func SvcStandingProviders(body string) []string {
	var out []string
	for _, w := range strings.Split(body, ",") {
		w = strings.ToLower(strings.TrimSpace(w))
		if (w == Codex || w == Claude) && !svcHas(out, w) {
			out = append(out, w)
		}
	}
	if len(out) == 0 {
		return []string{Codex}
	}
	return out
}

// SvcStandingAsk is what a mint's asked providers become against what the
// service is opened to: nothing asked ⇒ Codex when it is open, else every
// open provider (a service opened to Claude alone); each asked provider must
// be open, else the refusal's words (a 400).
func SvcStandingAsk(asked, open []string) ([]string, string) {
	if len(asked) == 0 {
		if svcHas(open, Codex) {
			return []string{Codex}, ""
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
