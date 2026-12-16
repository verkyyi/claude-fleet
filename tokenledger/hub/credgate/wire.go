package credgate

import (
	"encoding/json"
	"errors"
	"net/http"
	"sort"
	"strings"
	"sync"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate/corestore"
)

// The remote core's wire (docs/dev/CRED-GATEWAY.md §5.1, P1 ③c): one POST
// route per Core method under /v1/gw/, plus the routes only a remote core
// has (pushed documents, events, revoke-by-endpoint, rekey, the ledger).
// Remote (the client) and the server read the same table, so a method's
// path, scope, action and whether it may be retried are written once.
//
// A request's body is {"args": [...]} — the method's arguments in order,
// without its context and without its Claims (the signed claims ARE that
// argument, §3.1). The answer is {"out": [...]} — its results without the
// error — or {"error": {...}} (WireError): a verdict of the core comes back
// as the same error value it is embedded (a Refusal, ErrLocked, …).

// Route is one wire route.
type Route struct {
	// Name is the Core method it carries, or a server-only name (GW*).
	Name string
	Path string
	// Scopes: any one of them opens the route (§5.2).
	Scopes []string
	// Act is the action the route's claims must be signed for (§3.1 act).
	Act string
	// Idem: the call changes nothing, or changes it the same way twice, so a
	// client may retry it on a transport failure.
	Idem bool
	// Long: a lease that may refresh upstream (30 s, §5.3); else 10 s.
	Long bool
}

// Server-only routes: no Core method carries them.
const (
	GWPutPolicy      = "gw.PutPolicy"
	GWDeletePolicy   = "gw.DeletePolicy"
	GWPutBudget      = "gw.PutBudget"
	GWDeleteBudget   = "gw.DeleteBudget"
	GWEvents         = "gw.Events"
	GWRevokeEndpoint = "RevokeEndpointPasses" // Core.RevokeEndpointPasses (④); the server keeps its own handler
	GWHoldStale      = "gw.HoldStale"
	GWRekey          = "gw.Rekey"
	GWLedger         = "gw.Ledger"
	GWPolicyKeys     = "gw.PolicyKeys"
	GWBudgetKeys     = "gw.BudgetKeys"
	GWBumpPolicy     = "gw.BumpPolicy"
	GWBumpBudget     = "gw.BumpBudget"
	GWFloorPolicy    = "gw.FloorPolicy"
	GWFloorBudget    = "gw.FloorBudget"
)

// FloorAhead is how far above the highest version a document table holds
// (a tombstone too) the core sets a floor: the hub's version is a counter
// moved by one a write, so a real floor is within it of the table's last
// change; a floor asked above it is set to it (#5916 review M-F1).
const FloorAhead int64 = 1 << 30

// Actions beyond §3.1's list: every other route is signed for "call" (the
// request hash already names the route).
const ActCall = "call"

var (
	scMint = []string{ScopePassMint}
	scPass = []string{ScopePassMint, ScopePassSelf}
	// a pass is verified by who signs passes; the central proxy (scope
	// proxy) reaches its four callbacks and nothing on /v1/gw/ (⑤a)
	scVerify = []string{ScopePassMint, ScopePassSelf}
	scLease  = []string{ScopeLease}
	scUsage  = []string{ScopeUsageWrite}
	scProxy  = []string{ScopeProxy}
	scRelay  = []string{ScopeRelay}
	scBudR   = []string{ScopeBudgetRead}
	scBudW   = []string{ScopeBudgetWrite}
	scPolW   = []string{ScopePolicyWrite}
	scLedger = []string{ScopeLedgerRead}
	scAdmin  = []string{ScopeSourcesAdmin}
	scEvents = []string{ScopeEventsRead}
)

func rt(name, path, act string, idem bool, sc []string) Route {
	return Route{Name: name, Path: "/v1/gw/" + path, Scopes: sc, Act: act, Idem: idem}
}

// long marks a route that may refresh upstream (§5.3: 30 s).
func long(r Route) Route { r.Long = true; return r }

var routeTable = []Route{
	// the core's state
	rt("Locked", "state/locked", ActCall, true, scVerify),
	rt("CanRefresh", "state/can-refresh", ActCall, true, scAdmin),
	// identity readers (the row is the core's own, re-read by its key)
	rt("CredentialID", "sources/credential-id", ActCall, true, scProxy),
	rt("AccountUUID", "sources/account-uuid", ActCall, true, scProxy),
	rt("PlanMetadata", "sources/plan-metadata", ActCall, true, scAdmin),
	rt("PlanTier", "sources/plan-tier", ActCall, true, scAdmin),
	rt("PlanRegistration", "sources/plan-registration", ActCall, true, scAdmin),
	rt("BedrockKey", "sources/bedrock-key", ActLease, true, scLease),
	rt("UpstreamPaused", "sources/upstream-paused", ActCall, true, scProxy),
	// leases
	long(rt("Lease", "leases/account", ActLease, true, scLease)),
	long(rt("LeaseProbe", "leases/probe", ActLease, true, scLease)),
	long(rt("LeaseIdentified", "leases/identified", ActLease, true, scLease)),
	long(rt("LeaseForMachine", "leases", ActLease, true, scLease)),
	// custody
	rt("Put", "sources/put", ActCall, true, scAdmin),
	rt("BindAccountUUID", "sources/bind-account-uuid", ActCall, true, scAdmin),
	rt("SetPlan", "sources/set-plan", ActCall, true, scAdmin),
	rt("RejectUpstream", "sources/reject-upstream", ActCall, false, scProxy),
	rt("ListSources", "sources", ActCall, true, scAdmin),
	rt("Source", "sources/one", ActCall, true, scAdmin),
	rt("BedrockSources", "sources/bedrock", ActCall, true, scAdmin),
	rt("DeleteSource", "sources/delete", ActCall, true, scAdmin),
	rt("SetSourceClass", "sources/set-class", ActCall, true, scAdmin),
	rt("QuotaRead", "sources/quota", ActCall, true, scAdmin),
	rt("Audit", "audit/write", ActCall, false, scAdmin),
	rt("AuditLog", "audit", ActCall, true, scAdmin),
	rt("Revoked", "revocations/one", ActCall, true, scAdmin),
	rt("Revocations", "revocations/list", ActCall, true, scAdmin),
	rt("Revoke", "revocations", ActRevoke, true, scAdmin),
	rt("Unrevoke", "revocations/lift", ActRevoke, true, scAdmin),
	// logins (§2.16)
	rt("SealNote", "logins/seal", ActCall, true, scAdmin),
	rt("OpenNote", "logins/open", ActCall, true, scAdmin),
	long(rt("Refresh", "logins/refresh", ActCall, false, scAdmin)),
	rt("MarkReauth", "logins/mark-reauth", ActCall, true, scAdmin),
	rt("LiftReauth", "logins/lift-reauth", ActCall, true, scAdmin),
	rt("SpendLoginState", "logins/spend-state", ActCall, false, scAdmin),
	rt("LoginStart", "logins", ActCall, false, scAdmin),
	long(rt("LoginFinish", "logins/finish", ActCall, false, scAdmin)),
	long(rt("ImportToken", "logins/token", ActCall, false, scAdmin)),
	long(rt("PutChecked", "sources/put-checked", ActCall, false, scAdmin)),
	// selection (the hub's views beside the proxy's own routes)
	rt("Verdict", "select/verdict", ActCall, true, scProxy),
	rt("FilterByPolicy", "select/filter", ActCall, true, scProxy),
	rt("Dedup", "select/dedup", ActCall, true, scProxy),
	rt("Sources", "select/sources", ActCall, true, scProxy),
	rt("NoSourceWhy", "select/no-source-why", ActCall, true, scProxy),
	rt("Bind", "select/bind", ActBind, false, scProxy),
	rt("SvcYield", "select/svc-yield", ActCall, true, scProxy),
	rt("AtLimit", "select/at-limit", ActCall, true, scProxy),
	rt("Peak", "select/peak", ActCall, true, scProxy),
	rt("ByHeadroom", "select/by-headroom", ActCall, true, scProxy),
	rt("CodexQuotaFor", "select/codex-quota-for", ActCall, true, scProxy),
	rt("CodexQuota", "select/codex-quota", ActCall, true, scProxy),
	rt("CodexInputs", "select/codex-inputs", ActCall, true, scProxy),
	rt("CodexSelect", "select/codex-select", ActCall, true, scProxy),
	rt("AffinityChoice", "select/affinity-choice", ActCall, true, scProxy),
	rt("AffinityBind", "select/affinity-bind", ActBind, false, scProxy),
	long(rt("Resolve", "select/resolve", ActCall, false, scProxy)),
	long(rt("Rebind", "select/rebind", ActBind, false, scProxy)),
	rt("BedrockFallback", "select/fallback", ActCall, true, scProxy),
	rt("GetBind", "binds/get", ActBind, true, scMint),
	rt("SetBind", "binds/set", ActBind, false, scMint),
	rt("SessionBinds", "binds/list", ActBind, true, scMint),
	// passes (§2.1–2.5)
	rt("PassOn", "passes/on", ActCall, true, scVerify),
	rt("PassPub", "passes/pub", ActCall, true, scVerify),
	rt("PassPubPrev", "passes/pub-prev", ActCall, true, scVerify),
	rt("SignPass", "passes/sign", ActMint, false, scMint),
	rt("ParsePass", "passes/parse", ActCall, true, scVerify),
	rt("VerifyPass", "passes/verify", ActCall, true, scVerify),
	rt("PassEndpoint", "passes/endpoint", ActCall, true, scMint),
	rt("MintPass", "passes", ActMint, false, scPass),
	rt("RenewPass", "passes/renew", ActRenew, false, scMint),
	rt("RevokePass", "passes/revoke", ActRevoke, true, scMint),
	rt("InspectPass", "passes/inspect", ActCall, true, scMint),
	rt("Passes", "passes/list", ActCall, true, scMint),
	rt("PassesSignedBefore", "passes/signed-before", ActCall, true, scMint),
	rt("ForgetPass", "passes/forget", ActCall, true, scMint),
	rt("LiveEndpointPasses", "passes/live-endpoint", ActCall, true, scMint),
	rt("Preflight", "passes/preflight", ActMint, true, scMint),
	// budgets and the ledger (§2.10, §2.12, §2.14)
	rt("EvalBudgets", "budgets/state", ActCall, true, scBudR),
	rt("PersonUsage", "ledger/person", ActCall, true, scLedger),
	rt("PricedUsage", "ledger/priced", ActCall, true, scLedger),
	rt("SvcUsage", "ledger/svc", ActCall, true, scLedger),
	rt("BedrockSpendUSD", "ledger/bedrock-spend", ActCall, true, scLedger),
	rt("UsageFor", "ledger/for", ActCall, true, scLedger),
	rt("UsageBySource", "ledger/by-source", ActCall, true, scLedger),
	rt("UsageByWorker", "ledger/by-worker", ActCall, true, scLedger),
	rt("UsageLastAt", "ledger/last-at", ActCall, true, scLedger),
	rt("RecordUsage", "usage/record", ActUsage, false, scUsage),
	rt("RecordAggregate", "usage", ActUsage, false, scUsage),
	// readings (§8 #6)
	rt("FileLimits", "readings/limits", ActUsage, false, scUsage),
	rt("FileQuota", "readings/quota", ActUsage, false, scUsage),
	rt("NoteQuotaRead", "readings/note-read", ActUsage, true, scUsage),
	rt("AcceptNodeReading", "readings/accept", ActUsage, true, scUsage),
	rt("CapacityCatalog", "capacity/catalog", ActCall, true, scAdmin),
	rt("Capacity", "capacity", ActCall, true, scAdmin),
	rt("SetCapacity", "capacity/set", ActCall, false, scAdmin),
	rt("CodexPreview", "capacity/preview", ActCall, true, scAdmin),
	// relay passes (§2.17)
	rt("MintRelayPass2", "relay-passes", ActRelay, false, scRelay),
	rt("VerifyRelayPass2", "relay-passes/verify", ActRelay, true, scRelay),

	// only a remote core's
	rt(GWPutPolicy, "policies/put", ActCall, true, scPolW),
	rt(GWDeletePolicy, "policies/delete", ActCall, true, scPolW),
	rt(GWPutBudget, "budgets/put", ActCall, true, scBudW),
	rt(GWPolicyKeys, "policies/keys", ActCall, true, scPolW),
	rt(GWBudgetKeys, "budgets/keys", ActCall, true, scBudW),
	rt(GWDeleteBudget, "budgets/delete", ActCall, true, scBudW),
	rt(GWBumpPolicy, "policies/bump", ActCall, true, scPolW),
	rt(GWBumpBudget, "budgets/bump", ActCall, true, scBudW),
	rt(GWFloorPolicy, "policies/floor", ActCall, true, scPolW),
	rt(GWFloorBudget, "budgets/floor", ActCall, true, scBudW),
	rt(GWEvents, "events", ActCall, true, scEvents),
	rt(GWRevokeEndpoint, "passes/revoke-endpoint", ActRevoke, true, scMint),
	rt(GWHoldStale, "passes/hold-stale", ActCall, true, scMint),
	rt(GWRekey, "rekey", ActCall, true, scAdmin),
	rt(GWLedger, "ledger", ActCall, true, scLedger),
}

// LocalOnly are the Core methods with no route: On is the client's own
// (configured or not), ImportBrowser hands the core a function to call back
// (§2.16's LoginFinish / ImportToken is its wire form, left to P2).
var LocalOnly = map[string]bool{"On": true, "ImportBrowser": true}

var (
	routeOnce   sync.Once
	routeByName map[string]Route
)

// Routes is the wire table, sorted by path.
func Routes() []Route {
	out := append([]Route(nil), routeTable...)
	sort.Slice(out, func(i, j int) bool { return out[i].Path < out[j].Path })
	return out
}

// RouteOf is the route carrying name.
func RouteOf(name string) (Route, bool) {
	routeOnce.Do(func() {
		routeByName = map[string]Route{}
		for _, r := range routeTable {
			routeByName[r.Name] = r
		}
	})
	r, ok := routeByName[name]
	return r, ok
}

// WireRequest / WireAnswer are a route's body and answer.
type WireRequest struct {
	Args []json.RawMessage `json:"args"`
}

type WireAnswer struct {
	Out   []json.RawMessage `json:"out,omitempty"`
	Error *WireError        `json:"error,omitempty"`
}

// WireError is an error as it crosses: a Refusal (status, code, message), a
// provider's refusal (status, code), one of the core's sentinel errors (by
// kind, its fixed text), or any other error (InternalWord) — never an
// error's own text (⑤b, EncodeError).
type WireError struct {
	Kind    string `json:"kind"`
	Status  int    `json:"status,omitempty"`
	Code    string `json:"code,omitempty"`
	Message string `json:"message,omitempty"`
	// Body: a provider's answer — no longer sent by a core (⑤b), read
	// from an older one.
	Body string `json:"body,omitempty"`
	// Ref names the core's log line holding the error's own text (⑤b).
	Ref string `json:"ref,omitempty"`
}

// DocStamp is what a core holds of one pushed document: its version and the
// sha256 of its body (hex) — enough for the hub to push only what changed and
// drop what it no longer has.
type DocStamp struct {
	Version int64  `json:"version"`
	SHA     string `json:"sha"`
}

// DocBump asks the core to hold the body it already holds under Key — the
// one whose sha256 is SHA — at Version: the same text, only a newer read
// (gw.BumpPolicy / gw.BumpBudget). A hub whose translation at Version matches
// what the core holds at an older one raises it, so a push or a drop another
// replica read before Version and that lands later is refused as stale
// (L1 of #5896's second review, docs/dev/CRED-GATEWAY.md §5.8).
type DocBump struct {
	Key     string `json:"key"`
	SHA     string `json:"sha"`
	Version int64  `json:"version"`
}

// The answers to one DocBump.
const (
	// BumpOther: the core does not hold that body under the key (none, a
	// tombstone, another body at Version or older) — the hub pushes it.
	BumpOther = 0
	// BumpRaised: the core holds that body at Version or later now.
	BumpRaised = 1
	// BumpNewer: the core holds another body above Version — a newer read;
	// nothing changed. (A hub bumps to the version before its read, so
	// another body at Version itself is not newer than its read: #5916
	// review M-F3.)
	BumpNewer = 2
)

// The sentinel errors a core method may answer, by wire kind. The hub tests
// them with errors.Is; the client hands back an error that Is the same value
// with the same text. store.go adds hub/store's.
var (
	wireMu        sync.RWMutex
	wireSentinels = map[string]error{
		"locked":               ErrLocked,
		"reauth_required":      ErrReauthRequired,
		"refresh_unavailable":  ErrRefreshUnavailable,
		"import_exists":        ErrImportExists,
		"import_missing":       ErrImportMissing,
		"no_credential":        ErrNoCredential,
		"no_session_bind":      ErrNoSessionBind,
		"no_session_cred":      ErrNoSessionCred,
		"capacity_conflict":    ErrCapacityConflict,
		"no_provider_account":  ErrNoProviderAccount,
		"not_bedrock":          ErrNotBedrock,
		"upstream_withdrawn":   ErrUpstreamWithdrawn,
		"setup_token_expired":  ErrSetupTokenExpired,
		"refresh_failed":       ErrRefreshFailed,
		"cred_conflict":        corestore.ErrCredConflict,
		"no_vault_key":         corestore.ErrNoVaultKey,
		"stale_doc":            corestore.ErrStaleDoc,
		"no_caller":            corestore.ErrNoCaller,
		"remote_unsupported":   ErrRemoteUnsupported,
		"credgate_unavailable": ErrUnavailable,
		// a continuation's verdicts (corestore): not the storage failing
		"unknown_reference":   corestore.ErrUnknownReference,
		"expired_reference":   corestore.ErrExpiredReference,
		"ambiguous_reference": corestore.ErrAmbiguousReference,
		"mixed_accounts":      corestore.ErrMixedAccounts,
	}
)

// wireSentinel registers one more sentinel error under kind.
func wireSentinel(kind string, err error) {
	wireMu.Lock()
	wireSentinels[kind] = err
	wireMu.Unlock()
}

// ErrRemoteUnsupported: a Core method a remote core does not carry.
var ErrRemoteUnsupported = errors.New("not available with a remote credential gateway core")

// VaultOffCode is a core's refusal of a route that needs the vault when it
// has none (server.VaultOff).
const VaultOffCode = "vault_off"

// The words a remote core answers with (CRED-GATEWAY.md §7 ⑤b): a caller of
// the core — the hub, the proxy, a service — reads a code and one of these,
// never an error's own text or an upstream's answer. The text stays in the
// core's own log, beside a reference the answer carries too (WireError.Ref).
const (
	// InternalWord is an error that is no verdict of the core.
	InternalWord = "the credential gateway core could not answer"
	// StorageWord is the core's own database failing.
	StorageWord = "the credential gateway core's storage failed"
	// UpstreamWord is a provider's token endpoint (or a lending core) failing.
	UpstreamWord = "the provider's token endpoint failed"
)

// Opaque is an error whose own text stays on the core (⑤b): Error is a fixed
// word and the reference of the log line that holds the text; errors.Is and
// errors.As still see what it wraps, so a verdict keeps its kind.
type Opaque struct {
	Word, Ref string
	Err       error
}

func (e *Opaque) Error() string { return e.Word + refSuffix(e.Ref) }
func (e *Opaque) Unwrap() error { return e.Err }

func refSuffix(ref string) string {
	if ref == "" {
		return ""
	}
	return " (ref " + ref + ")"
}

// IsFixedSentinel says whether err is one of the core's sentinel errors as
// it stands — its own fixed text, nothing added.
func IsFixedSentinel(err error) bool {
	if err == nil {
		return false
	}
	wireMu.RLock()
	defer wireMu.RUnlock()
	for _, s := range wireSentinels {
		if err == s || (errors.Is(err, s) && err.Error() == s.Error()) {
			return true
		}
	}
	return false
}

// sentinelKind is the most specific sentinel kind err Is ("" = none).
func sentinelKind(err error) (string, error) {
	wireMu.RLock()
	defer wireMu.RUnlock()
	// a stable choice: the kinds sorted
	kinds := make([]string, 0, len(wireSentinels))
	for k := range wireSentinels {
		kinds = append(kinds, k)
	}
	sort.Strings(kinds)
	for _, k := range kinds {
		if errors.Is(err, wireSentinels[k]) {
			return k, wireSentinels[k]
		}
	}
	return "", nil
}

// PublicWord is err as a remote core's caller reads it (⑤b): a Refusal's
// message (the core's own words), nothing of a provider's refusal but its
// status and code, a sentinel's own fixed text, else InternalWord. Both ways
// of running the core answer the same word for the same verdict
// (credgate/coretest compares them by it).
func PublicWord(err error) string {
	if err == nil {
		return ""
	}
	var r *Refusal
	if errors.As(err, &r) {
		return r.Message
	}
	var pr *ProviderRefusal
	if errors.As(err, &pr) {
		return ""
	}
	if k, s := sentinelKind(err); k != "" {
		return s.Error()
	}
	return InternalWord
}

// EncodeError is err as it crosses the wire (⑤b): a Refusal with its status,
// code and the core's own message; a provider's refusal with its status and
// code (its body never); a sentinel by kind with its fixed text; anything
// else as InternalWord. keep, when set, is handed err whenever its own text
// is not what crosses — it logs the text on the core and answers the
// reference the WireError carries (nil: no reference, nothing logged).
func EncodeError(err error, keep func(raw error) (ref string)) *WireError {
	if err == nil {
		return nil
	}
	ref := func() string {
		if keep == nil {
			return ""
		}
		return keep(err)
	}
	var r *Refusal
	if errors.As(err, &r) {
		return &WireError{Kind: "refusal", Status: r.Status, Code: r.Code, Message: r.Message}
	}
	var pr *ProviderRefusal
	if errors.As(err, &pr) {
		return &WireError{Kind: "provider_refusal", Status: pr.Status, Code: pr.Code, Ref: ref()}
	}
	if k, s := sentinelKind(err); k != "" {
		w := &WireError{Kind: k, Message: s.Error()}
		if err.Error() != s.Error() {
			w.Ref = ref()
		}
		return w
	}
	return &WireError{Kind: "error", Message: InternalWord, Ref: ref()}
}

// Err is the error w stands for: its reference, when it carries one, at the
// end of the text (the hub's log line names the core's).
func (w *WireError) Err() error {
	if w == nil {
		return nil
	}
	switch w.Kind {
	case "refusal":
		return &Refusal{Status: w.Status, Code: w.Code, Message: w.Message}
	case "provider_refusal":
		body := w.Body
		if w.Ref != "" {
			body = "ref " + w.Ref
		}
		return &ProviderRefusal{Status: w.Status, Code: w.Code, Body: body}
	case "error":
		return errors.New(w.Message + refSuffix(w.Ref))
	}
	wireMu.RLock()
	base, ok := wireSentinels[w.Kind]
	wireMu.RUnlock()
	if !ok {
		return errors.New(w.Message + refSuffix(w.Ref))
	}
	return &wireErr{base: base, msg: w.Message + refSuffix(w.Ref)}
}

// wireErr is a sentinel error that crossed: its own text, Is its sentinel.
type wireErr struct {
	base error
	msg  string
}

func (e *wireErr) Error() string {
	if e.msg == "" {
		return e.base.Error()
	}
	return e.msg
}
func (e *wireErr) Unwrap() error { return e.base }

// ErrUnavailable is a remote core that did not answer: unreachable, timed
// out, or an answer that was not the core's (§5.3). It Is
// ErrRefreshUnavailable (a lease's «try again») and reads as a 503
// credgate_unavailable Refusal, so a hub route answers «could not answer» —
// never «no credential», never «revoked».
var ErrUnavailable = errors.New("credgate_unavailable")

// Unavailable is a core that could not be asked; Why is safe to log (never
// a key, a token or a claim).
type Unavailable struct {
	Why string
	// Status is the HTTP status the core's address answered with; 0 when
	// nothing answered (the transport failed or timed out) or the call never
	// left this process.
	Status int
	// Code is the code word of the core's own refusal answer (its JSON
	// "code", word characters only); "" when the answer carried none — a
	// proxy's or an ingress's page in front of the core.
	Code string
}

func (e *Unavailable) Error() string { return "the credential gateway core did not answer: " + e.Why }

func (e *Unavailable) Is(target error) bool {
	return target == ErrUnavailable || target == ErrRefreshUnavailable
}

func (e *Unavailable) As(target any) bool {
	if r, ok := target.(**Refusal); ok {
		*r = &Refusal{Status: http.StatusServiceUnavailable, Code: "credgate_unavailable", Message: e.Error()}
		return true
	}
	return false
}

// routeName is a path's route, "" when none.
func routeName(path string) string {
	for _, r := range routeTable {
		if r.Path == path {
			return r.Name
		}
	}
	return ""
}

// KnownRoute says whether path is a /v1/gw/ route of the table.
func KnownRoute(path string) bool { return strings.HasPrefix(path, "/v1/gw/") && routeName(path) != "" }
