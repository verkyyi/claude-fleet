package credgate

// Claims is what a caller states about one request to the core
// (docs/dev/CRED-GATEWAY.md §3.1): who it is for, on which machine, at which
// trust, which policies and budgets bind it, and which task it is filed under.
//
// The JSON is the wire form step ③b signs (`fga1.<b64url(claims)>.<sig>`):
// the field names below are §3.1's, so a remote core reads exactly this
// struct. Embedded (③a, today) nothing is signed and nothing crosses a
// network — the hub fills a Claims in its own process and hands it to the
// core; the trust boundary is the process (§3.1 «内嵌接法»).
//
// Envelope fields (Iss, Aud, Iat, Exp, JTI, Act) are only meaningful once
// signed; embedded they are left empty and the core does not read them.
type Claims struct {
	// Envelope (③b): issuer = the caller's id, audience = this core
	// instance, issued / expires (≤ 120 s apart), a nonce the replay cache
	// keys on, and the action the claims were signed for.
	Iss string `json:"iss,omitempty"`
	Aud string `json:"aud,omitempty"`
	Iat int64  `json:"iat,omitempty"`
	Exp int64  `json:"exp,omitempty"`
	JTI string `json:"jti,omitempty"`
	Act string `json:"act,omitempty"`

	// Sub is the subject the request is for: a person's principal id
	// ("gh:<id>"), a service ("svc:<name>"), the shared pool's sentinel.
	// Opaque to the core (§0 «主体»). The hub's p:<pid> prefix is the push's
	// key space (③b); embedded the bare principal id is used, as today.
	Sub string `json:"sub,omitempty"`
	// WorkerID is the session (<fleet uuid>/<fleet id>).
	WorkerID string `json:"worker_id,omitempty"`
	// WorkerKey is the session's readable key (fcs:<prefix> for a service's
	// standing pass); recorded on the pass row, never judged.
	WorkerKey string `json:"worker_key,omitempty"`
	// FleetID is the fleet the session runs in; recorded on the pass row.
	FleetID string `json:"fleet_id,omitempty"`

	// Machine / Endpoint / OSUser: where the request comes from. Machine is
	// the name the endpoint joined as; Endpoint its id; OSUser its login.
	Machine  string `json:"machine,omitempty"`
	Endpoint string `json:"endpoint,omitempty"`
	OSUser   string `json:"os_user,omitempty"`
	// Trust is "trusted" | "untrusted"; required "trusted" only for a lease
	// and a relay pass (§3.2).
	Trust string `json:"trust,omitempty"`
	// Separated: the login's newest heartbeat says its tokens are out of its
	// sessions' reach (credsep=separated) — required for a lease (§2.9). The
	// hub judges it (P1 ③b), as it judges Trust.
	Separated bool `json:"separated,omitempty"`

	// Policies / Budgets are the keys of the pushed source policies and
	// budget rules that bind this request (§3.2, §4: "p:<pid>",
	// "m:<machine>", "org:<id>"). Embedded the core asks the host for the
	// policy instead (Hub.SourcePolicy) and the keys stay empty.
	Policies []string `json:"policies,omitempty"`
	Budgets  []string `json:"budgets,omitempty"`

	// Task / Repo / Issue: what the usage is filed under (§8 #7).
	Task  string `json:"task,omitempty"`
	Repo  string `json:"repo,omitempty"`
	Issue int    `json:"issue,omitempty"`

	// Trial: the subject is a trial identity (§3.2, replaces trialIdentity).
	Trial bool `json:"trial,omitempty"`

	// Svc / Tenant / Run: a service's pass — the service, the tenant its
	// usage is filed under and its run (claude-fleet#4006).
	Svc    string `json:"svc,omitempty"`
	Tenant string `json:"tenant,omitempty"`
	Run    string `json:"run,omitempty"`
}

// Actions a Claims may be signed for (③b; §3.1 "act").
const (
	ActMint   = "mint"
	ActRenew  = "renew"
	ActLease  = "lease"
	ActUsage  = "usage"
	ActRelay  = "relay"
	ActBind   = "bind"
	ActRevoke = "revoke"
)

// Trust levels (§3.1 "trust").
const (
	Trusted   = "trusted"
	Untrusted = "untrusted"
)
