package server

import (
	"encoding/json"
	"fmt"
	"strings"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate/corestore"
)

// The subject range of a route's ARGUMENTS (③c security review, item 1). The
// claims header names who a request is for; the arguments name it again — the
// owner of the account leased, the person whose pass is signed, the machine
// revoked. Every argument that says «who», «which machine» or «whose» passes
// MaySign like the claims do. A route that acts on everything, or on an id the
// core cannot attribute (a pass id, an endpoint, a worker), is for a caller
// whose range is everything (fullRange: the hub). A route that is not in the
// table is refused: TestArgSubjectsCoverRoutes reds on one left out.

// ArgsSubject is the refusal code of an argument outside the caller's range.
const ArgsSubject = "args_subject"

// fullRangeSubjects is a range that covers every subject.
var fullRangeSubjects = []string{"p:*", "svc:*", "m:*", "org:*"}

// fullRange says whether c may sign for anyone.
func fullRange(c *corestore.Caller) bool {
	for _, want := range fullRangeSubjects {
		if !hasString(c.Subjects, want) {
			return false
		}
	}
	return true
}

// argScope is one route's arguments read for the subjects they name.
type argScope struct {
	args   []json.RawMessage
	subs   []string
	docs   []string // the subjects of pushed documents (a caller never writes its own)
	global bool
	err    error
}

func (a *argScope) decode(i int, v any) bool {
	if a.err != nil {
		return false
	}
	if i >= len(a.args) {
		a.err = &badArgs{fmt.Sprintf("argument %d missing", i)}
		return false
	}
	if err := json.Unmarshal(a.args[i], v); err != nil {
		a.err = &badArgs{fmt.Sprintf("argument %d", i)}
		return false
	}
	return true
}

// person adds a principal; "" (everyone, or a value the core cannot place)
// needs the full range.
func (a *argScope) person(p string) {
	if p == "" || p == "*" {
		a.global = true
		return
	}
	a.subs = append(a.subs, credgate.SubjectOf(p))
}

func (a *argScope) personOpt(p string) {
	if p != "" {
		a.person(p)
	}
}

func (a *argScope) machineOpt(m string) {
	if m != "" {
		a.subs = append(a.subs, "m:"+strings.ToLower(m))
	}
}

func (a *argScope) personAt(i int) {
	var p string
	if a.decode(i, &p) {
		a.person(p)
	}
}

func (a *argScope) credAt(i int) {
	var c credgate.Credential
	if a.decode(i, &c) {
		a.person(c.PrincipalID)
	}
}

func (a *argScope) credsAt(i int) {
	var cs []credgate.Credential
	if a.decode(i, &cs) {
		for _, c := range cs {
			a.person(c.PrincipalID)
		}
	}
}

func (a *argScope) passClaimsAt(i int) {
	var pc *credgate.PassClaims
	if !a.decode(i, &pc) {
		return
	}
	if pc == nil {
		a.global = true
		return
	}
	a.person(pc.Principal)
	a.machineOpt(pc.Machine)
	if pc.Svc != "" {
		a.person(pc.Svc)
	}
}

// docSubject is the subject a pushed document is about: a person's / a
// service's / a machine's policy, a budget subject; global for a setting, the
// mode, a template ("p:*").
func (a *argScope) docKey(key string, budget bool) {
	n := len(a.subs)
	defer func() { a.docs = append(a.docs, a.subs[n:]...) }()
	switch {
	case strings.Contains(key, "*"):
		a.global = true
	case budget:
		if strings.HasPrefix(key, "p:") || strings.HasPrefix(key, "svc:") || strings.HasPrefix(key, "org:") || strings.HasPrefix(key, "c:") {
			a.subs = append(a.subs, key)
		} else {
			a.global = true
		}
	case strings.HasPrefix(key, credgate.PolicyPersonNS):
		a.person(strings.TrimPrefix(key, credgate.PolicyPersonNS))
	case strings.HasPrefix(key, "m:"):
		a.subs = append(a.subs, key)
	default:
		a.global = true
	}
}

// routeArgs is, per route, what its arguments name. claims marks a route
// whose subject is the claims alone: its claims must name one.
type routeArgs struct {
	claims bool
	read   func(a *argScope)
}

var (
	argsNone   = routeArgs{read: func(*argScope) {}}
	argsGlobal = routeArgs{read: func(a *argScope) { a.global = true }}
	argsClaims = routeArgs{claims: true, read: func(*argScope) {}}
)

func personArg(i int) routeArgs { return routeArgs{read: func(a *argScope) { a.personAt(i) }} }
func credArg(i int) routeArgs   { return routeArgs{read: func(a *argScope) { a.credAt(i) }} }
func credsArg(i int) routeArgs  { return routeArgs{read: func(a *argScope) { a.credsAt(i) }} }

func pushArgs(budget bool) routeArgs {
	return routeArgs{read: func(a *argScope) {
		var d PushDoc
		if a.decode(0, &d) {
			a.docKey(d.Key, budget)
		}
	}}
}

func dropArgs(budget bool) routeArgs {
	return routeArgs{read: func(a *argScope) {
		var key string
		if a.decode(0, &key) {
			a.docKey(key, budget)
		}
	}}
}

// routeSubjects is every route's argument reading, by route name.
var routeSubjects = map[string]routeArgs{
	// nothing anyone owns
	"Locked": argsNone, "CanRefresh": argsNone, "PassOn": argsNone, "PassPub": argsNone, "PassPubPrev": argsNone,

	// a pass token is its own proof; a narrowing principal is checked
	"ParsePass": argsNone, "VerifyRelayPass2": argsNone, "RenewPass": argsNone,
	"VerifyPass": {read: func(a *argScope) {
		var want string
		if a.decode(1, &want) {
			a.personOpt(want)
		}
	}},
	"Resolve": argsNone,
	"Rebind": {read: func(a *argScope) {
		var req credgate.RebindRequest
		if a.decode(0, &req) {
			a.personOpt(req.Owner)
		}
	}},

	// the claims are the subject
	"MintPass": argsClaims, "Preflight": argsClaims, "LeaseForMachine": argsClaims,

	// one credential / a list of them: their owners
	"CredentialID": credArg(0), "AccountUUID": credArg(0), "PlanMetadata": credArg(0), "PlanTier": credArg(0),
	"PlanRegistration": credArg(0), "BedrockKey": credArg(0), "UpstreamPaused": credArg(0), "Verdict": credArg(0),
	"AtLimit": credArg(0), "Peak": credArg(0), "CodexQuotaFor": credArg(0), "CodexQuota": credArg(0),
	"FilterByPolicy": credsArg(0), "Dedup": credsArg(0), "ByHeadroom": credsArg(0), "CodexInputs": credsArg(0),
	"CodexSelect": credsArg(0),
	"SvcYield":    {read: func(a *argScope) { a.personAt(0); a.credsAt(1) }},

	// a principal / an owner argument
	"Lease": personArg(0), "LeaseProbe": personArg(0), "LeaseIdentified": personArg(0),
	"Put": personArg(0), "BindAccountUUID": personArg(0), "SetPlan": personArg(0), "RejectUpstream": personArg(0),
	"Sources": personArg(0), "NoSourceWhy": personArg(0), "AffinityChoice": personArg(0),
	"ListSources": personArg(0), "Source": personArg(0), "DeleteSource": personArg(0), "SetSourceClass": personArg(0),
	"AuditLog": personArg(0), "MarkReauth": personArg(0), "LiftReauth": personArg(0),
	"PersonUsage": personArg(0), "PricedUsage": personArg(0), "RecordAggregate": personArg(0),
	"Bind": personArg(1), "AffinityBind": personArg(1), "SealNote": personArg(1), "AcceptNodeReading": personArg(1),
	"OpenNote": personArg(2),
	"SvcUsage": {read: func(a *argScope) {
		var p, tenant string
		if a.decode(0, &p) && a.decode(1, &tenant) {
			a.person(p)
			if p != "" && tenant != "" {
				a.subs = append(a.subs, credgate.SubjectOf(p)+"/"+tenant)
			}
		}
	}},
	"Revoked": revocationArgs, "Revoke": revocationArgs, "Unrevoke": revocationArgs,
	"Audit": {read: func(a *argScope) {
		var e credgate.CredAudit
		if a.decode(0, &e) {
			a.person(e.PrincipalID)
		}
	}},
	"RecordUsage": {read: func(a *argScope) {
		var u credgate.PoolUsage
		if a.decode(0, &u) {
			a.person(u.Principal)
			if u.OrgID != "" {
				a.subs = append(a.subs, "org:"+u.OrgID)
			}
		}
	}},
	"EvalBudgets": {read: func(a *argScope) {
		var docs []credgate.BudgetDoc
		if a.decode(0, &docs) {
			for _, d := range docs {
				a.docKey(d.Subject, true)
			}
		}
	}},
	"SignPass":        {read: func(a *argScope) { a.passClaimsAt(0) }},
	"BedrockFallback": {read: func(a *argScope) { a.passClaimsAt(1) }},
	"MintRelayPass2": {read: func(a *argScope) {
		var m, login, p string
		if a.decode(0, &m) && a.decode(1, &login) && a.decode(2, &p) {
			if m == "" {
				a.global = true
			}
			a.machineOpt(m)
			a.person(p)
		}
	}},

	// ids the core cannot place on a person, or every row: the full range
	"GetBind": argsGlobal, "SetBind": argsGlobal, "PassEndpoint": argsGlobal, "RevokePass": argsGlobal,
	"InspectPass": argsGlobal, "Passes": argsGlobal, "PassesSignedBefore": argsGlobal, "ForgetPass": argsGlobal,
	"BedrockSources": argsGlobal, "Revocations": argsGlobal, "Refresh": argsGlobal, "SpendLoginState": argsGlobal,
	"QuotaRead": argsGlobal, "FileLimits": argsGlobal, "FileQuota": argsGlobal, "NoteQuotaRead": argsGlobal,
	"CapacityCatalog": argsGlobal, "Capacity": argsGlobal, "SetCapacity": argsGlobal, "CodexPreview": argsGlobal,
	"BedrockSpendUSD": argsGlobal,

	// the server's own routes
	credgate.GWPutPolicy: pushArgs(false), credgate.GWDeletePolicy: dropArgs(false),
	credgate.GWPutBudget: pushArgs(true), credgate.GWDeleteBudget: dropArgs(true),
	credgate.GWPolicyKeys: argsGlobal, credgate.GWBudgetKeys: argsGlobal, credgate.GWEvents: argsGlobal,
	credgate.GWRevokeEndpoint: argsGlobal, credgate.GWLedger: argsGlobal,
	credgate.GWRekey: {read: func(a *argScope) { a.personAt(0); a.personAt(1) }},
}

var revocationArgs = routeArgs{read: func(a *argScope) {
	var m, p string
	if a.decode(0, &m) && a.decode(1, &p) {
		if m == "" && p == "" {
			a.global = true
		}
		a.machineOpt(m)
		a.personOpt(p)
	}
}}

// scopeArgs refuses a request whose arguments name a subject outside the
// caller's range: a refusal code, or "" = in range; an argument it cannot read
// is a *badArgs (400), never let through.
func scopeArgs(rt credgate.Route, caller *corestore.Caller, cl credgate.Claims, args []json.RawMessage) (string, error) {
	ra, ok := routeSubjects[rt.Name]
	if !ok {
		return ArgsSubject, nil
	}
	if ra.claims && len(credgate.ClaimsSubjects(cl)) == 0 {
		return credgate.ClaimsSubject, nil
	}
	if !credgate.HasScope(caller, credgate.ScopePassMint) {
		switch rt.Name {
		case "Lease", "LeaseProbe", "LeaseIdentified":
			return "", nil // a borrower: its record's Lends decides (call)
		}
	}
	a := &argScope{args: args}
	ra.read(a)
	if a.err != nil {
		return "", a.err
	}
	if a.global && !fullRange(caller) {
		return ArgsSubject, nil
	}
	for _, sub := range a.subs {
		if !credgate.MaySign(caller, sub) {
			return ArgsSubject, nil
		}
	}
	for _, sub := range a.docs {
		if ownSubject(caller.ID, sub) {
			return SelfDocument, nil
		}
	}
	return "", nil
}

// SelfDocument refuses a caller writing a document about itself: a pushed
// p:svc:<self> would win over its own caller record (callerPolicies), a
// svc:<self> budget would lift its own limit.
const SelfDocument = "self_document"

func ownSubject(id, sub string) bool {
	self := "svc:" + id
	return sub == self || strings.HasPrefix(sub, self+"/") || sub == credgate.CallerSelf(id)
}
