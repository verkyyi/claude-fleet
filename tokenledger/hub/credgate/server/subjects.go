package server

import (
	"reflect"
	"strings"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate/corestore"
)

// Who may call what (③c security review, rounds 1 and 2). A route is the full
// range's — a caller whose subjects cover everyone (p:* svc:* m:* org:*: the
// hub) — unless it is on narrowRoutes, the short list a narrower caller (a
// service minting its own pass, a core borrowing a lent account) really
// needs. Each listed route is checked by hand in call: the caller's record
// decides, never an argument it sends. Reading every argument of every route
// for subjects could not be finished; refusing the rest is structural.
// TestNarrowCallerRefused holds the list (written out in the test) against
// every route the server registers.

// FullRangeOnly refuses a narrow caller on a route that is not on the list.
const FullRangeOnly = "full_range_only"

// FullRangeSubjects is the subject range that covers everyone — the hub's
// (`ccquota credgate caller add --full-range`).
var FullRangeSubjects = credgate.FullRangeSubjects

// fullRange says whether c may sign for anyone.
func fullRange(c *corestore.Caller) bool {
	for _, want := range FullRangeSubjects {
		if !hasString(c.Subjects, want) {
			return false
		}
	}
	return true
}

// IsFullRange says whether c's subjects cover everyone — whatever flag wrote
// them (`--full-range`, or `--subjects` naming the four or more).
func IsFullRange(c *corestore.Caller) bool { return fullRange(c) }

// FullRangeCallers is the ids of the enabled callers of the full range among
// cs. Only the hub should be one (§5.8, ⑤a): the facts the full range states
// — a budget document's meters, a binding's session and endpoint, a pushed
// document's body — the core cannot check, so a second one is a second hub.
func FullRangeCallers(cs []corestore.Caller) []string {
	var out []string
	for i := range cs {
		if cs[i].Enabled && fullRange(&cs[i]) {
			out = append(out, cs[i].ID)
		}
	}
	return out
}

// narrowRoutes is every route a caller short of the full range may call.
var narrowRoutes = map[string]bool{
	// nothing anyone owns: the vault's lock word, the pass keys' state
	"Locked": true, "PassOn": true, "PassPub": true, "PassPubPrev": true,
	// a pass token is its own proof, judged on the core's clock
	"ParsePass": true, "VerifyPass": true,
	// a service's own standing pass (§6.2): its record's tenants and life
	"MintPass": true,
	// a borrowing core (§6.1): only what its record lends
	"Lease": true, "LeaseProbe": true, "LeaseIdentified": true,
	// a service's own budget standing (⑤a): ownBudgetDocs
	"EvalBudgets": true,
}

// NotOwn refuses a narrow caller's request about something not its own.
const NotOwn = "not_own"

// Bounds of a narrow caller's EvalBudgets: documents, rules each.
const (
	maxOwnBudgetDocs  = 64
	maxOwnBudgetRules = 16
)

// ownBudgetDocs says why docs are not all the narrow caller c's own ("" =
// they are): each document's subject is svc:<c.ID> or svc:<c.ID>/<tenant>
// with the tenant on c's record — never empty, never c:<id>, never another
// service or a person — and each rule counts the service ledger of exactly
// svc:<c.ID> (a tenant, if named, on c's record). One document that is not
// its own refuses the whole call: nothing is answered of a mixed read.
func ownBudgetDocs(c *corestore.Caller, docs []credgate.BudgetDoc) string {
	self := credgate.SelfPassPrincipal(*c)
	tenants := map[string]bool{}
	for _, t := range c.Tenants {
		if t = strings.TrimSpace(t); t != "" && t != "*" {
			tenants[t] = true
		}
	}
	if len(docs) > maxOwnBudgetDocs {
		return "too many documents"
	}
	for _, d := range docs {
		switch {
		case d.Subject == self:
		case strings.HasPrefix(d.Subject, self+"/") && tenants[strings.TrimPrefix(d.Subject, self+"/")]:
		default:
			return "a document about a subject that is not this caller's own service or one of its tenants"
		}
		if len(d.Rules) > maxOwnBudgetRules {
			return "too many rules in a document"
		}
		for _, r := range d.Rules {
			if r.Meter.Ledger != credgate.LedgerSvc || r.Meter.ID != self || (r.Meter.Tenant != "" && !tenants[r.Meter.Tenant]) {
				return "a rule that counts a ledger other than this caller's own service's"
			}
		}
	}
	return ""
}

// ProxyCallbacks are the central proxy's four callbacks: a narrow caller's
// too (⑤a) — a key holding the proxy scope, its claims signed like every
// /v1/gw/ route's; each handler takes the person, the session and the tenant
// from the verified session pass in the body, never from the body's other
// fields (docs/dev/CRED-GATEWAY.md §5.4).
var ProxyCallbacks = []string{ProxyFallbackPath, ProxyRebindPath, ProxyResolvePath, ProxyUsagePath}

// claimsSubjectRoutes are the routes whose subject is the claims' Sub: an
// empty one would read as everyone (LeaseForMachine with Sub "" leased every
// row). RenewPass is not one: its pass token names the person.
var claimsSubjectRoutes = map[string]bool{"MintPass": true, "Preflight": true, "LeaseForMachine": true}

// refusalBefore is the code a request is refused with before it runs, "" =
// it may run (call still checks a narrow caller's record on a listed route).
func refusalBefore(rt credgate.Route, caller *corestore.Caller, cl credgate.Claims) string {
	if claimsSubjectRoutes[rt.Name] && cl.Sub == "" {
		return credgate.ClaimsSubject
	}
	if !fullRange(caller) && !narrowRoutes[rt.Name] {
		return FullRangeOnly
	}
	return ""
}

// notNow is the Core methods whose last time argument is not «now» but a
// moment the caller states (a window's start, a reading's time). Every other
// method's last time.Time argument is now, and the core answers on its own
// clock (round 2, item C). TestNowArguments reads credgate.go's parameter
// names and holds this list to them.
var notNow = map[string]bool{
	"PersonUsage": true, "PricedUsage": true, "SvcUsage": true, "AcceptNodeReading": true,
	"NoteQuotaRead": true, "MarkReauth": true, "LiftReauth": true,
	"UsageFor": true, "UsageBySource": true, "UsageByWorker": true, "UsageLastAt": true,
}

var timeType = reflect.TypeOf(time.Time{})

// nowIndex is which parameter of a Core method is the caller's «now», -1 for
// none.
func nowIndex(name string, mt reflect.Type) int {
	if notNow[name] {
		return -1
	}
	for i := mt.NumIn() - 1; i >= 0; i-- {
		if mt.In(i) == timeType {
			return i
		}
	}
	return -1
}
