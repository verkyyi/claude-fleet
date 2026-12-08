package credgate

import (
	"sort"
	"strings"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate/corestore"
)

// SourcePolicy is the allowance that applies to one (machine, person): which
// sources a request may go out on (docs/dev/CRED-GATEWAY.md §3.2). The core
// judges every source by it — the session pick (BindChoices), and the node
// lease / pool manifest / effective view that still live in the hub.
//
// It was hub/api's credPolicy (claude-fleet#3043), moved as is in P1 ③a; the
// hub's rules still BUILD it (credPolicyFor: the allowlist settings, the
// machine an endpoint joined as, a pod's owner and cluster, trial / spare
// overlays, organization pools), and hand it to the core through
// Hub.SourcePolicy. In ③b the same struct is what the core composes from the
// pushed documents ("m:<machine>" = Node + PodProviders, "p:<pid>" = User +
// Sources + Pools, "mode"), so every field is plain data with a JSON name.
type SourcePolicy struct {
	Machine   string `json:"machine,omitempty"`
	Principal string `json:"principal,omitempty"`
	Node      Allow  `json:"node"`
	User      Allow  `json:"user"`
	// NodeUnknown: some machine has a policy but this endpoint's machine
	// cannot be named — denied rather than unrestricted.
	NodeUnknown bool `json:"node_unknown,omitempty"`
	// PodProviders: the machine is a cluster pod and only these providers may
	// be used on it (fleet.cred_pod_providers, claude-fleet#4601); nil = no gate.
	PodProviders map[string]bool `json:"pod_providers,omitempty"`
	// Sources: a trial identity limited by fleet.trial.sources to these
	// source classes (store.Source*, WACK C1); nil = no gate.
	Sources map[string]bool `json:"sources,omitempty"`
	// Pools: the subscription pools this person reaches, in their order
	// (task PNWW); nil = no pool gate (a machine's own scope, a service).
	Pools *PoolReach `json:"pools,omitempty"`
}

// Allow is one scope's allowance.
type Allow struct {
	All  bool            `json:"all,omitempty"`  // explicit grant, including future subscriptions
	Set  bool            `json:"set,omitempty"`  // this scope requires an explicit match or all grant
	None bool            `json:"none,omitempty"` // Set with no key at all: nothing listed yet
	Bad  string          `json:"bad,omitempty"`  // the key's value does not parse: deny all
	IDs  map[string]bool `json:"ids,omitempty"`  // normalised subscription IDs
}

// PoolReach is one person's reach into the subscription pools (task PNWW).
type PoolReach struct {
	Principal string            `json:"principal"`
	Org       string            `json:"org,omitempty"`
	Rank      map[string]int    `json:"rank"`              // reachable pool → its place in the order
	Unreach   map[string]string `json:"unreach,omitempty"` // pool out of reach → why
	Gate      bool              `json:"gate,omitempty"`    // some pool is out of reach
}

// Setting names the refusals quote, so a person knows which list to fix.
const (
	PodProvidersKey = "fleet.cred_pod_providers"
	TrialSourcesKey = "fleet.trial.sources"
)

// NormSubID is a subscription ID as compared: a Claude UUID lowercased.
func NormSubID(id string) string { return strings.ToLower(strings.TrimSpace(id)) }

// IsSvcPrincipal says whether principal is a service (svc:<name>).
func IsSvcPrincipal(principal string) bool {
	return strings.HasPrefix(principal, "svc:") && len(principal) > len("svc:")
}

// Restricted says whether anything narrows this (machine, person).
func (p SourcePolicy) Restricted() bool {
	return p.Node.Set || p.User.Set || p.NodeUnknown || p.PodProviders != nil || p.Sources != nil || p.Pools.Gates()
}

// Check is "" when subscription uuid of provider may be used, else why not.
func (p SourcePolicy) Check(provider, uuid string, aliases ...string) string {
	if provider == GitHub || !p.Restricted() {
		return ""
	}
	if p.NodeUnknown {
		return "this machine's identity is unknown (no enrolled name) and machine allowlists are in force"
	}
	if why := p.PodProviderWhy(provider); why != "" {
		return why
	}
	u := NormSubID(uuid)
	who := "person " + p.Principal
	if IsSvcPrincipal(p.Principal) {
		who = "service " + p.Principal
	}
	for _, sc := range []struct {
		what string
		a    Allow
	}{{"machine " + p.Machine, p.Node}, {who, p.User}} {
		if !sc.a.Set || sc.a.All {
			continue
		}
		allowed := sc.a.IDs[u]
		for _, alias := range aliases {
			allowed = allowed || sc.a.IDs[NormSubID(alias)]
		}
		switch {
		case sc.a.None:
			return sc.what + " has no allowlist: every subscription denied until one is set"
		case sc.a.Bad != "":
			return sc.what + "'s allowlist is malformed (" + sc.a.Bad + "): denied"
		case len(sc.a.IDs) == 0:
			return sc.what + "'s allowlist is empty: every subscription denied"
		case u == "":
			return "no account UUID recorded for it — it cannot match " + sc.what + "'s allowlist (record one: credentials action=bind)"
		case !allowed:
			return "not in " + sc.what + "'s allowlist"
		}
	}
	return ""
}

// PodProviderWhy is why provider is refused on this policy's cluster pod, ""
// when it may be used there.
func (p SourcePolicy) PodProviderWhy(provider string) string {
	if p.PodProviders == nil || p.PodProviders[provider] {
		return ""
	}
	ps := make([]string, 0, len(p.PodProviders))
	for k := range p.PodProviders {
		ps = append(ps, k)
	}
	sort.Strings(ps)
	only := strings.Join(ps, ",")
	label := only
	switch only {
	case Codex:
		label = "Codex"
	case Claude:
		label = "Claude"
	case "":
		label = "nothing"
	}
	return "cluster pods are " + label + "-only (" + PodProvidersKey + "=" + only + "): machine " + p.Machine + " may not use a " + provider + " subscription"
}

// SourcesWhy is "" when c's class is in p's sources, else the readable
// refusal the lease, the proxy and the policy view carry.
func (p SourcePolicy) SourcesWhy(c Credential) string {
	if p.Sources == nil || c.Provider == GitHub || p.Sources[c.Source()] {
		return ""
	}
	if p.Sources[SourceBYO] && len(p.Sources) == 1 {
		return "trials use only their own subscription now (" + TrialSourcesKey + "=byo): connect your own Claude or ChatGPT subscription · 试用现在只用你自己的订阅：请先接上自己的 Claude 或 ChatGPT 订阅"
	}
	return "a " + c.Source() + " subscription is not a source trials may use (" + TrialSourcesKey + "=" + SourcesWords(p.Sources) + ") · 试用不能用这类订阅"
}

// SourcesWords is a source-class set as the refusals spell it.
func SourcesWords(cls map[string]bool) string {
	var w []string
	for c := range cls {
		w = append(w, c)
	}
	sort.Strings(w)
	return strings.Join(w, ",")
}

// Permits says whether this one scope's allowance lets subscription uuid
// through (the other scope, revocation and the gates are not its question).
func (a Allow) Permits(uuid string) bool {
	if !a.Set || a.All {
		return true
	}
	return a.Bad == "" && uuid != "" && a.IDs[NormSubID(uuid)]
}

// Gates says whether this reach narrows anything.
func (a *PoolReach) Gates() bool { return a != nil && a.Gate }

// Why is "" when c's pool is the person's to use, else why not.
func (a *PoolReach) Why(c Credential) string {
	if !a.Gates() {
		return ""
	}
	id := corestore.EffectivePoolID(c)
	if _, ok := a.Rank[id]; ok {
		return ""
	}
	if w := a.Unreach[id]; w != "" {
		return w
	}
	return "pool " + id + " is not one of " + a.Principal + "'s pools"
}

// Order sorts rows by their pool's place (stable: the caller's order inside
// one pool is kept); a row of no reachable pool goes last.
func (a *PoolReach) Order(rows []Credential) []Credential {
	if a == nil || len(rows) < 2 {
		return rows
	}
	place := func(c Credential) int {
		if r, ok := a.Rank[corestore.EffectivePoolID(c)]; ok {
			return r
		}
		return len(a.Rank)
	}
	out := append([]Credential(nil), rows...)
	sort.SliceStable(out, func(i, j int) bool { return place(out[i]) < place(out[j]) })
	return out
}
