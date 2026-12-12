package credgate

import (
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate/corestore"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/model"
)

// Pushed documents (docs/dev/CRED-GATEWAY.md §3.2, §4; P1 ③c): what a
// remote core is told instead of asking its host. The hub translates its
// settings, its endpoints and its people into these documents and pushes them
// (policy:write, budget:write); the core composes a SourcePolicy and judges a
// budget from them alone — PushedHub is the Hub a remote core runs with.
//
// Embedded none of this runs: the hub answers Hub itself, as before.

// Policy document keys.
const (
	PolicyModeKey   = "mode"
	PolicyMachineNS = "m:" // m:<machine>
	PolicyPersonNS  = "p:" // p:<principal> ("p:" alone = no principal)
)

// PolicyMode is the "mode" document: what applies to every machine and
// person, read off the whole settings table.
type PolicyMode struct {
	// Strict: fleet.cred_policy.mode is not legacy — a scope with no list of
	// its own denies.
	Strict bool `json:"strict"`
	// AnyNode: some machine has a subscription allowlist (strict counts).
	AnyNode bool `json:"any_node"`
	// AnyMachine: some person has a machine allowlist.
	AnyMachine bool `json:"any_machine"`
}

// MachinePolicy is an "m:<machine>" document: the machine half of a
// SourcePolicy, and the endpoints that joined as that machine.
type MachinePolicy struct {
	Machine      string          `json:"machine"`
	Endpoints    []string        `json:"endpoints,omitempty"`
	Node         Allow           `json:"node"`
	PodProviders map[string]bool `json:"pod_providers,omitempty"`
	// OwnerGate: a person's own pod with no list of its own — its owner's
	// person allowance stands in for the machine's (claude-fleet#4290);
	// Owners in the hub's order, the asking person first when one of them.
	OwnerGate bool         `json:"owner_gate,omitempty"`
	Owners    []OwnerAllow `json:"owners,omitempty"`
	// ByHost: its endpoints joined as no machine (the shared task runner) —
	// a machine allowlist judges the name a request reports.
	ByHost bool `json:"by_host,omitempty"`
}

// OwnerAllow is one owner of a pod and their person allowance.
type OwnerAllow struct {
	Principal string `json:"principal"`
	User      Allow  `json:"user"`
}

// PrincipalPolicy is a "p:<principal>" document: the person half of a
// SourcePolicy, their machine allowlist and the budget subjects they answer to.
type PrincipalPolicy struct {
	Principal string          `json:"principal"`
	User      Allow           `json:"user"`
	Sources   map[string]bool `json:"sources,omitempty"`
	Pools     *PoolReach      `json:"pools,omitempty"`
	// Spare: a spare's allowance inside its own create / reset, from From to
	// Until (claude-fleet NKTP) — time-bound, so judged by the core at use.
	Spare *SpareWindow `json:"spare,omitempty"`
	// Machines is the person's machine allowlist (fleet.machine_allow.user.).
	Machines MachineAllow `json:"machines"`
	// Budgets are the budget subjects a request of theirs is held to, in
	// order (the person, then the organization).
	Budgets []string `json:"budgets,omitempty"`
	// Org is the organization usage is filed under (pool_usage.org_id).
	Org string `json:"org,omitempty"`
	// Trial: a trial identity (the Bedrock fallback refuses it).
	Trial bool `json:"trial,omitempty"`
	// Service: a service's own standing (svc:<name> only, nil for anyone
	// else) — what holds a standing pass the hub's /v1/svc/pass minted with
	// one of its fcs_ tokens (SvcStandingRevoked).
	Service *ServiceStanding `json:"service,omitempty"`
}

// ServiceStanding is a service as the hub records it: enabled or not, and
// each of its tokens by prefix with when it ran out or was revoked. Never a
// token or its hash: a pass names the prefix that minted it.
type ServiceStanding struct {
	Enabled bool                    `json:"enabled"`
	Tokens  map[string]ServiceToken `json:"tokens,omitempty"`
}

// ServiceToken is one fcs_ token's life.
type ServiceToken struct {
	Expires *time.Time `json:"expires,omitempty"`
	Revoked *time.Time `json:"revoked,omitempty"`
}

// SvcTokenWord marks a standing pass the hub minted with a service's fcs_
// token: the row's worker key is fcs:<token prefix>.
const SvcTokenWord = "fcs:"

// SpareWindow is a spare's allowance while its op is in flight.
type SpareWindow struct {
	From  time.Time `json:"from"`
	Until time.Time `json:"until"`
	User  Allow     `json:"user"`
}

// MachineAllow is a person's machine allowlist (the hub's machineAllow).
type MachineAllow struct {
	Set   bool            `json:"set,omitempty"`
	All   bool            `json:"all,omitempty"`
	Bad   string          `json:"bad,omitempty"`
	Names map[string]bool `json:"names,omitempty"`
}

// NormMachine is a machine name as allowlists compare it: its first label,
// lowercased.
func NormMachine(name string) string {
	name = strings.TrimSpace(name)
	if i := strings.IndexByte(name, '.'); i > 0 {
		name = name[:i]
	}
	return strings.ToLower(name)
}

// Deny is why machine is not open to the person ("" = it is).
func (a MachineAllow) Deny(machine string) string {
	if !a.Set || a.All {
		return ""
	}
	m := NormMachine(machine)
	switch {
	case a.Bad != "":
		return "这个人的机器白名单写坏了（" + a.Bad + "）：暂不开放任何机器"
	case len(a.Names) == 0:
		return "管理员暂未给你开放任何机器"
	case m == "" || !a.Names[m]:
		names := make([]string, 0, len(a.Names))
		for n := range a.Names {
			names = append(names, n)
		}
		sort.Strings(names)
		return "这台机器暂未对你开放，可用：" + strings.Join(names, "、")
	}
	return ""
}

// ComposePolicy is the SourcePolicy for a machine ("" = unknown) and a
// principal from the pushed documents — the order of the hub's credPolicyFor:
// the machine's list and pod gate, a pod owner's list, the person's list,
// pools, trial classes, a spare inside its window.
func ComposePolicy(mode PolicyMode, m *MachinePolicy, p *PrincipalPolicy, principal string, now time.Time) SourcePolicy {
	pol := SourcePolicy{Principal: principal}
	if m != nil {
		pol.Machine = m.Machine
	}
	def := Allow{Set: mode.Strict, None: mode.Strict}
	if IsSvcPrincipal(principal) {
		pol.Machine = ""
		pol.User = Allow{Set: true, None: true}
		if p != nil {
			pol.User, pol.Pools, pol.Sources = p.User, p.Pools, p.Sources
		}
		return pol
	}
	if m != nil {
		pol.Node, pol.PodProviders = m.Node, m.PodProviders
		if m.OwnerGate && pol.Node.Set && !pol.Node.All && len(m.Owners) > 0 {
			owner := m.Owners[0]
			for _, o := range m.Owners {
				if principal != "" && strings.EqualFold(o.Principal, principal) {
					owner = o
					break
				}
			}
			if !IsSvcPrincipal(owner.Principal) && owner.User.Set {
				pol.Node = owner.User
			}
		}
	} else if mode.AnyNode {
		pol.NodeUnknown = true
	}
	if principal != "" {
		pol.User = def
	}
	if p != nil {
		if principal != "" {
			pol.User = p.User
		}
		pol.Pools, pol.Sources = p.Pools, p.Sources
		if w := p.Spare; w != nil && !now.Before(w.From) && !now.After(w.Until) && pol.User.Set && !pol.User.All {
			pol.User = w.User
		}
	}
	return pol
}

// LimitsReader is a remote core's own newest Claude reading of a source.
type LimitsReader interface {
	LatestLimits(account string) (*model.LimitsSnapshot, error)
}

// pushedHub is the Hub of a remote core: every answer read from what the
// hub pushed, the request's signed claims, the core's own readings, or
// written as an event (§2.11). It never reaches the hub.
type pushedHub struct {
	st      Store
	pol     PolicySource
	bud     BudgetSource
	limits  LimitsReader
	claims  *Claims
	core    func() Core
	keyLive func(principal, prefix string, now time.Time) string
	ownCap  func(principal string) (*BudgetDoc, error)
}

// PushedHubDeps is what PushedHub reads.
type PushedHubDeps struct {
	Store    Store
	Policies PolicySource
	Budgets  BudgetSource
	Limits   LimitsReader
	// Claims are the request's verified claims (nil: none — the proxy's
	// routes, which carry a pass instead).
	Claims *Claims
	// Core is the core this Hub serves (its budget evaluation).
	Core func() Core
	// KeyLive is why a service's caller key no longer holds ("" = it does):
	// a self-minted standing pass lives no longer than its key (§6.2).
	KeyLive func(principal, prefix string, now time.Time) string
	// CallerBudget is a service's own ceiling from its caller record (⑤a;
	// CallerBudgetDoc), held beside the pushed documents; nil = none.
	CallerBudget func(principal string) (*BudgetDoc, error)
}

// PushedHub is a remote core's Hub.
func PushedHub(d PushedHubDeps) Hub {
	return &pushedHub{st: d.Store, pol: d.Policies, bud: d.Budgets, limits: d.Limits, claims: d.Claims, core: d.Core, keyLive: d.KeyLive, ownCap: d.CallerBudget}
}

// readDoc reads one pushed policy document into v; false when there is none.
func readDoc(src PolicySource, key string, v any) (bool, error) {
	body, ok, err := src.Policy(key)
	if err != nil || !ok {
		return false, err
	}
	if err := json.Unmarshal([]byte(body), v); err != nil {
		return false, fmt.Errorf("pushed policy %s: %w", key, err)
	}
	return true, nil
}

// mode is the pushed mode; none pushed yet = the strictest (every scope
// needs a list, every machine is gated): a core never opens before it is told.
func (h *pushedHub) mode() (PolicyMode, error) {
	m := PolicyMode{Strict: true, AnyNode: true, AnyMachine: false}
	_, err := readDoc(h.pol, PolicyModeKey, &m)
	return m, err
}

// machineOf is the pushed machine document an endpoint joined as; nil when
// no document names it. Two documents naming it (one the hub has not
// dropped the endpoint from yet): the one for the machine the request's
// claims name, else the first by key (#5881 review round 5, BREAK-IT
// credgate-machine-renamed).
func (h *pushedHub) machineOf(endpointID string) (*MachinePolicy, error) {
	if endpointID == "" {
		return nil, nil
	}
	docs, err := h.pol.Policies(PolicyMachineNS)
	if err != nil {
		return nil, err
	}
	keys := make([]string, 0, len(docs))
	for k := range docs {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	want := ""
	if h.claims != nil && h.claims.Endpoint == endpointID {
		want, _, _ = strings.Cut(strings.TrimSpace(h.claims.Machine), ".")
	}
	var first *MachinePolicy
	for _, k := range keys {
		var m MachinePolicy
		if err := json.Unmarshal([]byte(docs[k]), &m); err != nil {
			return nil, fmt.Errorf("pushed policy %s: %w", k, err)
		}
		for _, e := range m.Endpoints {
			if e != endpointID {
				continue
			}
			if want == "" {
				return &m, nil
			}
			if strings.EqualFold(m.Machine, want) {
				return &m, nil
			}
			if first == nil {
				mm := m
				first = &mm
			}
		}
	}
	return first, nil
}

func (h *pushedHub) principalDoc(principal string) (*PrincipalPolicy, error) {
	var p PrincipalPolicy
	ok, err := readDoc(h.pol, PolicyPersonNS+principal, &p)
	if err != nil {
		return nil, err
	}
	if !ok && principal != "" && !IsSvcPrincipal(principal) {
		// a person the hub has no document for (yet): the hub's template —
		// what it would answer for anyone it knows nothing about
		body, ok, err := h.pol.Policy(PolicyPersonTemplate)
		if err != nil || !ok {
			return nil, err
		}
		id, _ := json.Marshal(principal)
		body = strings.ReplaceAll(body, TemplatePrincipal, string(id[1:len(id)-1]))
		if err := json.Unmarshal([]byte(body), &p); err != nil {
			return nil, fmt.Errorf("pushed policy %s: %w", PolicyPersonTemplate, err)
		}
		return &p, nil
	}
	if !ok {
		return nil, nil
	}
	return &p, nil
}

// PolicyPersonTemplate is the document for a person the hub pushed nothing
// for, TemplatePrincipal standing for their id.
const (
	PolicyPersonTemplate = "p:*"
	TemplatePrincipal    = "{principal}"
)

// SourcePolicy: composed from the pushed "mode", "m:<machine>" (by the
// endpoint) and "p:<principal>" documents (§3.2).
func (h *pushedHub) SourcePolicy(endpointID, principal string) (SourcePolicy, error) {
	mode, err := h.mode()
	if err != nil {
		return SourcePolicy{}, err
	}
	m, err := h.machineOf(endpointID)
	if err != nil {
		return SourcePolicy{}, err
	}
	p, err := h.principalDoc(principal)
	if err != nil {
		return SourcePolicy{}, err
	}
	return ComposePolicy(mode, m, p, principal, time.Now()), nil
}

// MachineDenied: the person's pushed machine allowlist, held to the machine
// the endpoint joined as (else the name it reports).
func (h *pushedHub) MachineDenied(endpointID, machine, principal string) (string, error) {
	if principal == "" {
		return "", nil
	}
	mode, err := h.mode()
	if err != nil || !mode.AnyMachine {
		return "", err
	}
	p, err := h.principalDoc(principal)
	if err != nil {
		return "", err
	}
	if p == nil || !p.Machines.Set || p.Machines.All {
		if p == nil {
			return "", nil
		}
		return "", nil
	}
	name := NormMachine(machine)
	if m, err := h.machineOf(endpointID); err != nil {
		return "", err
	} else if m != nil && m.Machine != "" && !m.ByHost {
		name = m.Machine
	}
	return p.Machines.Deny(name), nil
}

// SvcStandingRevoked: a standing pass a service minted with its own key
// (§6.2) holds while that key does; one the hub minted with the service's
// fcs_ token holds while the hub's pushed document says the token and the
// service do — the same words as the hub's own check. Any other standing
// pass was not minted by this core.
func (h *pushedHub) SvcStandingRevoked(row SessionCred, now time.Time) (string, error) {
	if prefix, ok := strings.CutPrefix(row.WorkerKey, SvcTokenWord); ok {
		return h.svcTokenRevoked(row.PrincipalID, prefix, now)
	}
	prefix, ok := strings.CutPrefix(row.WorkerKey, SelfPassKeyWord)
	if !ok || h.keyLive == nil {
		return "its service key is not on record", nil
	}
	return h.keyLive(row.PrincipalID, prefix, now), nil
}

// svcTokenRevoked is why the hub's token prefix of principal no longer holds
// a standing pass, from principal's pushed document: no document (the hub
// pushed none yet, or the service is gone) holds nothing.
func (h *pushedHub) svcTokenRevoked(principal, prefix string, now time.Time) (string, error) {
	var p PrincipalPolicy
	ok, err := readDoc(h.pol, PolicyPersonNS+principal, &p)
	if err != nil {
		return "", err
	}
	if !ok || p.Service == nil {
		return "the service " + principal + " is not on record", nil
	}
	t, ok := p.Service.Tokens[prefix]
	switch {
	case !ok:
		return "its service token " + prefix + " is gone", nil
	case t.Revoked != nil || (t.Expires != nil && !now.Before(*t.Expires)):
		return "its service token " + prefix + " was revoked or ran out", nil
	case !p.Service.Enabled:
		return "the service " + principal + " is disabled", nil
	}
	return "", nil
}

// PrincipalForLease: the claims' sub — the hub judged the login (§3.2).
func (h *pushedHub) PrincipalForLease(endpointID, machine, osUser string, now time.Time) (string, error) {
	if h.claims == nil || h.claims.Sub == "" || h.claims.Endpoint != endpointID {
		return "", errNoLeasePrincipal
	}
	return h.claims.Sub, nil
}

var errNoLeasePrincipal = errors.New("no principal is mapped to this login")

// Budget refusal codes as the resolve verdict answers them (the hub's).
const (
	PersonBudgetExceeded = "person_budget_exceeded"
	OrgBudgetExceeded    = "org_budget_exceeded"
	SvcQuotaExceeded     = "quota_exceeded"
	SvcTenantLimit       = "tenant_limit"
)

// BudgetSubjects is the budget documents a pass answers to, in order: the
// person's pushed subjects (themselves, their organization), or a service's
// own and its tenant's.
func (h *pushedHub) budgetSubjects(c *PassClaims) ([]string, error) {
	if IsSvcPrincipal(c.Principal) {
		// the whole service, then its tenant's (a run with no tenant is held
		// to the uniform tenant ceiling over its tenant-less rows, as the hub)
		return []string{c.Principal, c.Principal + "/" + c.Tenant}, nil
	}
	p, err := h.principalDoc(c.Principal)
	if err != nil || p == nil {
		return nil, err
	}
	return p.Budgets, nil
}

// budgetDocs reads the pushed documents for subjects (a tenant's falls back
// to the service's uniform "svc:<name>/*"), the meters filled for the subject.
func (h *pushedHub) budgetDocs(subjects []string) ([]BudgetDoc, error) {
	var out []BudgetDoc
	for _, s := range subjects {
		body, ok, err := h.bud.Budget(s)
		if err != nil {
			return nil, err
		}
		tenant := ""
		if IsSvcPrincipal(s) {
			if svc, t, cut := strings.Cut(s, "/"); cut {
				tenant = t
				if !ok {
					if body, ok, err = h.bud.Budget(svc + "/*"); err != nil {
						return nil, err
					}
				}
			}
		}
		if !ok {
			continue
		}
		var d BudgetDoc
		if err := json.Unmarshal([]byte(body), &d); err != nil {
			return nil, fmt.Errorf("pushed budget %s: %w", s, err)
		}
		d.Subject = s
		for i := range d.Rules {
			if d.Rules[i].Meter.ByTenant {
				d.Rules[i].Meter.Tenant = tenant
			}
		}
		out = append(out, d)
	}
	return out, nil
}

// BudgetVerdict: the pushed documents the pass answers to, evaluated over the
// core's own ledger; the first rule over wins and its words are the line.
// A ledger that cannot be read refuses nothing (as embedded).
func (h *pushedHub) BudgetVerdict(c *PassClaims) (bool, string, string) {
	over, code, msg, err := h.budgetVerdict(c, time.Now())
	if err != nil {
		log.Printf("credgate: budget of %s: %v", c.Principal, err)
		return false, "", ""
	}
	return over, code, msg
}

func (h *pushedHub) budgetVerdict(c *PassClaims, now time.Time) (bool, string, string, error) {
	over, code, msg, err := h.budgetRaw(c, now)
	if over && (code == SvcQuotaExceeded || code == SvcTenantLimit || code == "") {
		// the resolve verdict answers a service's ceiling as the person code
		// (the hub's credHub did)
		code = PersonBudgetExceeded
	}
	return over, code, msg, err
}

// budgetRaw is the first rule over, with the code its document gave it.
func (h *pushedHub) budgetRaw(c *PassClaims, now time.Time) (bool, string, string, error) {
	subs, err := h.budgetSubjects(c)
	if err != nil {
		return false, "", "", err
	}
	docs, err := h.budgetDocs(subs)
	if err != nil {
		return false, "", "", err
	}
	if h.ownCap != nil && IsSvcPrincipal(c.Principal) {
		// the service's own ceiling on its caller record, beside what was
		// pushed: the first over refuses, so the stricter holds (⑤a)
		own, err := h.ownCap(c.Principal)
		if err != nil {
			// a ceiling on record that cannot be read is OVER, on every road
			// — resolve too (unlike a pushed document's read error, which
			// resolve lets pass as embedded does): ⑤a review
			log.Printf("credgate: the own ceiling of %s: %v", c.Principal, err)
			return true, SvcQuotaExceeded, "this service's own ceiling on this core cannot be read (" + SvcQuotaExceeded + ")", nil
		}
		if own != nil {
			docs = append(docs, *own)
		}
	}
	if len(docs) == 0 {
		return false, "", "", nil
	}
	evs, err := h.core().EvalBudgets(docs, now)
	if err != nil {
		return false, "", "", err
	}
	for i, ev := range evs {
		if ev.Over {
			return true, ev.Code, BudgetWords(docs[i].Rules[ev.Rule], ev.Rules[ev.Rule], now), nil
		}
	}
	return false, "", "", nil
}

// PushedBudget is a remote core's budget question for a pass: over, the code
// its document gave (quota_exceeded / tenant_limit for a service), the line.
// strict: a ledger or document that cannot be read is an error (the Bedrock
// fallback and a service's self-minted pass fail closed on it).
func PushedBudget(h Hub, c *PassClaims, now time.Time) (over bool, code, msg string, err error) {
	ph, ok := h.(*pushedHub)
	if !ok {
		return false, "", "", errors.New("credgate: not a remote core's hub")
	}
	return ph.budgetRaw(c, now)
}

// PushedBudgetVerdict is BudgetVerdict at now (its codes as the resolve
// answers them): one clock for a caller that compares it with another.
func PushedBudgetVerdict(h Hub, c *PassClaims, now time.Time) (over bool, code, msg string, err error) {
	ph, ok := h.(*pushedHub)
	if !ok {
		return false, "", "", errors.New("credgate: not a remote core's hub")
	}
	return ph.budgetVerdict(c, now)
}

// PushedPrincipal is the pushed "p:<principal>" document; nil when none.
func PushedPrincipal(h Hub, principal string) (*PrincipalPolicy, error) {
	ph, ok := h.(*pushedHub)
	if !ok {
		return nil, errors.New("credgate: not a remote core's hub")
	}
	return ph.principalDoc(principal)
}

// LimitsSnapshot: the core's own newest reading of the source.
func (h *pushedHub) LimitsSnapshot(c Credential) *model.LimitsSnapshot {
	if h.limits == nil {
		return nil
	}
	core := h.core()
	id := core.CredentialID(c)
	if id == "" {
		return nil
	}
	snap, err := h.limits.LatestLimits(id)
	if err != nil || snap == nil {
		return nil
	}
	return snap
}

// Event kinds (§2.11).
const (
	EventAuditWorker  = "audit_worker"
	EventPoolResolve  = "pool_resolve"
	EventCredsChanged = "creds_changed"
)

// AuditWorkerEvent is an audit_worker event's body.
type AuditWorkerEvent struct {
	Actor, WorkerID, WorkerKey, Action, FleetID, Detail string
	At                                                  time.Time
}

// PoolResolveEvent is a pool_resolve event's body.
type PoolResolveEvent struct {
	Principal string
	At        time.Time
}

func (h *pushedHub) event(kind string, body any, at time.Time) {
	b, err := json.Marshal(body)
	if err == nil {
		_, err = h.st.AddCredgateEvent(corestore.Event{At: at, Kind: kind, Body: string(b)})
	}
	if err != nil {
		log.Printf("credgate: event %s: %v", kind, err)
	}
}

// NotePoolResolve: an event the hub pulls (§2.11).
func (h *pushedHub) NotePoolResolve(principal string, now time.Time) {
	if principal == "" {
		return
	}
	h.event(EventPoolResolve, PoolResolveEvent{Principal: principal, At: now}, now)
}

// AuditWorker: an event the hub pulls and files in its fleet audit (§2.11).
func (h *pushedHub) AuditWorker(actor, workerID, workerKey, action, fleetID, detail string, now time.Time) {
	h.event(EventAuditWorker, AuditWorkerEvent{Actor: actor, WorkerID: workerID, WorkerKey: workerKey, Action: action,
		FleetID: fleetID, Detail: detail, At: now}, now)
}

// SelfPassKeyWord marks a standing pass a service minted with its own caller
// key (§6.2): the row's worker key is fgk:<key prefix>.
const SelfPassKeyWord = "fgk:"

// BudgetWords is a rule's line when it is over: its Words with the numbers
// filled in —
//
//	{used} {limit}        tokens as the person pages say them (1.2M, 34k)
//	{used_zh} {limit_zh}  tokens as the trial line says them (120 万)
//	{spent_usd}           dollars, two decimals; {limit_usd} as written
//	{reset}               "，约 2 小时 5 分钟后恢复" — or nothing
//	{reset_utc}           ", frees up at <RFC3339>" — or nothing
//	{until_cst}           the rule's end, China time, to the minute
//	{tenant}              the tenant a service's rule was read for
func BudgetWords(r BudgetRule, st RuleState, now time.Time) string {
	if w, ok := r.WordsWhy[st.Why]; ok {
		r.Words = w
	}
	if r.Words == "" {
		return fmt.Sprintf("%s over budget (%s)", r.Name, r.Code)
	}
	reset, resetUTC := "", ""
	if st.ResetAt != nil {
		d := st.ResetAt.Sub(now).Round(time.Minute)
		if d < time.Minute {
			d = time.Minute
		}
		reset = "，约 " + HumanDur(d) + "后恢复"
		resetUTC = ", frees up at " + st.ResetAt.UTC().Format(time.RFC3339)
	}
	until := ""
	if r.Until != nil {
		until = r.Until.In(chinaTZ).Format("2006-01-02 15:04")
	}
	return strings.NewReplacer(
		"{used}", HumanTokens(st.Used), "{limit}", HumanTokens(st.Limit),
		"{used_zh}", ZhTokens(st.Used), "{limit_zh}", ZhTokens(r.LimitTokens),
		"{spent_usd}", fmt.Sprintf("%.2f", st.SpentUSD), "{limit_usd}", strconv.FormatFloat(r.LimitUSD, 'f', -1, 64),
		"{reset}", reset, "{reset_utc}", resetUTC, "{until_cst}", until, "{tenant}", r.Meter.Tenant,
	).Replace(r.Words)
}

var chinaTZ = time.FixedZone("CST", 8*3600)

// HumanTokens is a token count as the budget lines say it: 1.2M, 34k, 999.
func HumanTokens(n int64) string {
	switch {
	case n >= 1_000_000:
		return strconv.FormatFloat(float64(n)/1e6, 'f', 1, 64) + "M"
	case n >= 10_000:
		return strconv.FormatInt(n/1000, 10) + "k"
	}
	return strconv.FormatInt(n, 10)
}

// ZhTokens is a token count as the trial line says it: 120 万, 3500.
func ZhTokens(n int64) string {
	if n >= 10000 {
		return strconv.FormatFloat(float64(n)/10000, 'f', -1, 64) + " 万"
	}
	return strconv.FormatInt(n, 10)
}

// HumanDur is a wait as the budget lines say it.
func HumanDur(d time.Duration) string {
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
