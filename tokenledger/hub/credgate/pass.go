package credgate

import (
	"crypto/ed25519"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"net/http"
	"strings"
	"sync"
	"time"
)

// Session passes (fcp-h1 / fcp-h2), moved from hub/api
// (fleet_session_cred.go) in P1 ③a: the codec, the cache of verified rows,
// verification, minting, renewal, revocation, inspection. The hub keeps the
// routes, the node's and the session's authentication, the input checks and
// the audit lines; it hands the core what it proved as Claims.

const (
	// PassPrefix / Pass2Prefix are the two kinds' first segment.
	PassPrefix  = "fcp-h1"
	Pass2Prefix = "fcp-h2"
	// PassKindH2 is what a node asks for to get an fcp-h2.
	PassKindH2 = "fcp-h2"
	// PassTTL is a pass's default (and longest) life; PassMinTTL the
	// shortest a caller may ask for.
	PassTTL    = 4 * time.Hour
	PassMinTTL = 5 * time.Minute
	// PassRenewGrace is how long after its newest expiry a never-revoked pass
	// may still be renewed by its issuing node (claude-fleet#2012).
	PassRenewGrace = 7 * 24 * time.Hour
	// PassCacheTTL bounds how stale a verify may be.
	PassCacheTTL = 30 * time.Second
	// PassOff is the refusal when no pass key is configured.
	PassOff = "session_cred_off"
	// SvcStandingMachine is a service's standing pass's machine.
	SvcStandingMachine = "svc-standing"
	// MachineDisabledWord heads a machine-policy refusal.
	MachineDisabledWord = "已停用（管理员限制）"
	// Refusal codes the pass routes answer.
	RefuseRevoked     = "revoked"
	RefuseNoPrincipal = "no_principal"
	RefuseMachineOff  = "machine_off"
	RefuseVaultLocked = "vault_locked"
)

// PassProviders are what a pass can cover (task J7BN adds DeepSeek).
var PassProviders = []string{Claude, Codex, DeepSeek}

// PassSigBad is the refusal a pass signed with another key gets.
const PassSigBad = "signature does not verify (not issued by this hub)"

// PassClaims is a pass's signed content (the wire form, unchanged).
type PassClaims struct {
	V         int      `json:"v"`
	ID        string   `json:"id"`
	Principal string   `json:"principal"`
	WorkerID  string   `json:"worker_id"`
	Machine   string   `json:"machine"`
	Providers []string `json:"providers"`
	Iat       int64    `json:"iat"`
	Exp       int64    `json:"exp"`
	// A service run's pass (claude-fleet#4006): the service, the tenant and
	// the run its usage is filed under. Empty on a person's pass.
	Svc    string `json:"svc,omitempty"`
	Tenant string `json:"tenant,omitempty"`
	Run    string `json:"run,omitempty"`
}

// PassView is verify's answer (SessionCredView on the wire).
type PassView struct {
	Valid     bool     `json:"valid"`
	Reason    string   `json:"reason,omitempty"`
	ID        string   `json:"id,omitempty"`
	Principal string   `json:"principal,omitempty"`
	WorkerID  string   `json:"worker_id,omitempty"`
	Machine   string   `json:"machine,omitempty"`
	Providers []string `json:"providers,omitempty"`
	Exp       int64    `json:"exp,omitempty"`
	Revoked   bool     `json:"revoked"`
}

// SignPassH1 is the HMAC signature over a pass's claims (fcp-h1).
func SignPassH1(c PassClaims, key []byte) string {
	raw, _ := json.Marshal(c)
	body := PassPrefix + "." + base64.RawURLEncoding.EncodeToString(raw)
	mac := hmac.New(sha256.New, key)
	mac.Write([]byte(body))
	return body + "." + base64.RawURLEncoding.EncodeToString(mac.Sum(nil))
}

// SignPassH2 is an fcp-h2's Ed25519 signature over its claims.
func SignPassH2(c PassClaims, key ed25519.PrivateKey) string {
	raw, _ := json.Marshal(c)
	body := Pass2Prefix + "." + base64.RawURLEncoding.EncodeToString(raw)
	return body + "." + base64.RawURLEncoding.EncodeToString(ed25519.Sign(key, []byte(body)))
}

// ParsePassH2 checks an fcp-h2's shape, signature and life.
func ParsePassH2(tok string, pub ed25519.PublicKey, now time.Time) (*PassClaims, string) {
	parts := strings.Split(strings.TrimSpace(tok), ".")
	if len(parts) != 3 || parts[0] != Pass2Prefix {
		return nil, "malformed"
	}
	sig, err := base64.RawURLEncoding.DecodeString(strings.TrimRight(parts[2], "="))
	if err != nil {
		return nil, "malformed"
	}
	if len(pub) != ed25519.PublicKeySize || !ed25519.Verify(pub, []byte(parts[0]+"."+parts[1]), sig) {
		return nil, PassSigBad
	}
	raw, err := base64.RawURLEncoding.DecodeString(strings.TrimRight(parts[1], "="))
	if err != nil {
		return nil, "malformed"
	}
	var c PassClaims
	if err := json.Unmarshal(raw, &c); err != nil || c.V != 2 || c.ID == "" {
		return nil, "malformed claims"
	}
	if !time.Unix(c.Exp, 0).After(now) {
		return &c, "expired"
	}
	return &c, ""
}

// ParsePassH1 checks an fcp-h1's shape, signature and life — everything
// that needs no row. The reason is what verify reports.
func ParsePassH1(tok string, key []byte, now time.Time) (*PassClaims, string) {
	parts := strings.Split(strings.TrimSpace(tok), ".")
	if len(parts) != 3 || parts[0] != PassPrefix {
		return nil, "malformed"
	}
	got, err := base64.RawURLEncoding.DecodeString(strings.TrimRight(parts[2], "="))
	if err != nil {
		return nil, "malformed"
	}
	mac := hmac.New(sha256.New, key)
	mac.Write([]byte(parts[0] + "." + parts[1]))
	if !hmac.Equal(mac.Sum(nil), got) {
		return nil, PassSigBad
	}
	raw, err := base64.RawURLEncoding.DecodeString(strings.TrimRight(parts[1], "="))
	if err != nil {
		return nil, "malformed"
	}
	var c PassClaims
	if err := json.Unmarshal(raw, &c); err != nil || c.V != 1 || c.ID == "" {
		return nil, "malformed claims"
	}
	if !time.Unix(c.Exp, 0).After(now) {
		return &c, "expired"
	}
	return &c, ""
}

// PassCache keeps each pass's row (and its machine / person revocation) for
// at most PassCacheTTL.
type PassCache struct {
	mu sync.Mutex
	m  map[string]passEntry
}

type passEntry struct {
	row    SessionCred
	revWhy string // a machine / person revocation, "" for none
	// offWhy: the person's machine allowlist leaves this machine out
	// (claude-fleet#3824) — not a revocation.
	offWhy string
	at     time.Time
}

func (c *PassCache) get(id string, now time.Time) (passEntry, bool) {
	c.mu.Lock()
	defer c.mu.Unlock()
	e, ok := c.m[id]
	if !ok || now.Sub(e.at) >= PassCacheTTL || now.Before(e.at) {
		return e, false
	}
	return e, true
}

func (c *PassCache) put(id string, e passEntry) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.m == nil {
		c.m = map[string]passEntry{}
	}
	for k, old := range c.m { // keep it small: drop what has gone stale
		if e.at.Sub(old.at) >= PassCacheTTL {
			delete(c.m, k)
		}
	}
	c.m[id] = e
}

// Drop forgets one pass, or every pass for id "".
func (c *PassCache) Drop(id string) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if id == "" {
		c.m = nil
		return
	}
	delete(c.m, id)
}

// cachedRow is a pass's cached row, if fresh.
func (c *PassCache) cachedRow(id string, now time.Time) (SessionCred, bool) {
	e, ok := c.get(id, now)
	return e.row, ok
}

// PassOn says whether passes are configured here.
func (e embedded) PassOn() bool { return len(e.d.SessionKey) != 0 }

// signPubs are the fcp-h2 verify keys: the current and, while a rotation
// overlaps, the retiring one.
func (e embedded) signPubs() []ed25519.PublicKey {
	if len(e.d.SignKey) != ed25519.PrivateKeySize {
		return nil
	}
	out := []ed25519.PublicKey{e.d.SignKey.Public().(ed25519.PublicKey)}
	if len(e.d.SignPubPrev) == ed25519.PublicKeySize {
		out = append(out, e.d.SignPubPrev)
	}
	return out
}

// PassPub / PassPubPrev are the public halves a verifier checks fcp-h2 with
// ("" = none minted here).
func (e embedded) PassPub() string {
	if !e.PassOn() || len(e.d.SignKey) != ed25519.PrivateKeySize {
		return ""
	}
	return base64.StdEncoding.EncodeToString(e.d.SignKey.Public().(ed25519.PublicKey))
}

func (e embedded) PassPubPrev() string {
	if e.PassPub() == "" || len(e.d.SignPubPrev) != ed25519.PublicKeySize {
		return ""
	}
	return base64.StdEncoding.EncodeToString(e.d.SignPubPrev)
}

// SignPass signs c as its kind says: v 2 → fcp-h2 with the sign key, else
// fcp-h1 with the HMAC key. In process it always signs (the error is a remote
// core's refusal, ④).
func (e embedded) SignPass(c PassClaims) (string, error) { return e.signPass(c), nil }

func (e embedded) signPass(c PassClaims) string {
	if c.V == 2 && len(e.d.SignKey) == ed25519.PrivateKeySize {
		return SignPassH2(c, e.d.SignKey)
	}
	c.V = 1
	return SignPassH1(c, e.d.SessionKey)
}

// ParsePass is either kind's codec, under the current key and — while a
// rotation overlaps (claude-fleet#4138) — the retiring one.
func (e embedded) ParsePass(tok string, now time.Time) (*PassClaims, string) {
	if strings.HasPrefix(strings.TrimSpace(tok), Pass2Prefix+".") {
		c, why := (*PassClaims)(nil), PassSigBad
		for _, pub := range e.signPubs() {
			if c, why = ParsePassH2(tok, pub, now); c != nil || why != PassSigBad {
				break
			}
		}
		return c, why
	}
	c, why := ParsePassH1(tok, e.d.SessionKey, now)
	if c == nil && why == PassSigBad && len(e.d.SessionKeyPrev) > 0 {
		return ParsePassH1(tok, e.d.SessionKeyPrev, now)
	}
	return c, why
}

// ForgetPass drops a pass (or every pass, id "") from the verify cache: a
// change the host made that a cached verdict must not outlive.
func (e embedded) ForgetPass(id string) { e.d.Passes.Drop(id) }

// svcTenantAllowed: an empty tenant is the legacy standing pass; else the
// service's tenants policy must list it.
func (e embedded) svcTenantAllowed(principal, tenant string) (bool, error) {
	if tenant == "" {
		return true, nil
	}
	list, _, err := e.d.Policies.Policy("fleet.svc." + strings.TrimPrefix(principal, "svc:") + ".tenants")
	if err != nil {
		return false, err
	}
	for _, allowed := range strings.Split(list, ",") {
		if strings.TrimSpace(allowed) == tenant {
			return true, nil
		}
	}
	return false, nil
}

func optional(s string, ok bool) string {
	if ok {
		return s
	}
	return ""
}

func hasString(list []string, v string) bool {
	for _, x := range list {
		if x == v {
			return true
		}
	}
	return false
}

// VerifyPass is the whole check: signature, life, the row (cached
// ≤ PassCacheTTL unless fresh), its revocation, and the machine's /
// person's. wantPrincipal / wantProvider narrow it when the verifier knows
// whom the request is for, or which provider it is going to.
func (e embedded) VerifyPass(tok, wantPrincipal, wantProvider string, fresh bool, now time.Time) (PassView, *PassClaims) {
	if !e.PassOn() {
		return PassView{Reason: PassOff}, nil
	}
	c, why := e.ParsePass(tok, now)
	if c == nil {
		return PassView{Reason: why}, nil
	}
	v := PassView{ID: c.ID, Principal: c.Principal, WorkerID: c.WorkerID, Machine: c.Machine,
		Providers: c.Providers, Exp: c.Exp}
	if why != "" {
		v.Reason = why
		return v, c
	}
	ent, ok := e.d.Passes.get(c.ID, now)
	if !ok || fresh {
		row, err := e.d.Store.SessionCredByID(c.ID)
		if errors.Is(err, ErrNoSessionCred) {
			v.Reason = "unknown pass"
			return v, c
		}
		if err != nil {
			v.Reason = "hub error: " + err.Error()
			return v, c
		}
		ent = passEntry{row: row, at: now}
		rev, err := e.d.Store.RevokedFor(row.Machine, row.PrincipalID)
		if err != nil {
			v.Reason = "hub error: " + err.Error()
			return v, c
		}
		if rev != nil {
			ent.revWhy = "this machine"
			switch {
			case rev.Hostname != "" && rev.PrincipalID != "":
				ent.revWhy = "this person on this machine"
			case rev.Hostname == "":
				ent.revWhy = "this person"
			}
			ent.revWhy += " was revoked at " + rev.RevokedAt.Format(time.RFC3339)
		}
		if row.Machine == SvcStandingMachine && ent.revWhy == "" {
			// a service's standing pass lives no longer than the token that
			// minted it and its principal (svc_pass.go)
			if ent.revWhy, err = e.d.Hub.SvcStandingRevoked(row, now); err != nil {
				v.Reason = "hub error: " + err.Error()
				return v, c
			}
		}
		mwhy, err := e.d.Hub.MachineDenied(row.EndpointID, row.Machine, row.PrincipalID)
		if err != nil {
			v.Reason = "hub error: " + err.Error()
			return v, c
		}
		if mwhy != "" {
			ent.offWhy = MachineDisabledWord + "：" + mwhy
		}
		e.d.Passes.put(c.ID, ent)
	}
	row := ent.row
	closedWhy := "" // the provider closed on this service since the mint (judged last)
	// Tenant policy is live even when the session row is cached. Run tenants
	// retain their existing contract; only standing passes use this allowlist.
	if row.Machine == SvcStandingMachine {
		if row.Tenant != c.Tenant {
			v.Reason = "does not match the tenant on record"
			return v, c
		}
		allowed, err := e.svcTenantAllowed(c.Principal, c.Tenant)
		if err != nil {
			v.Reason = "hub error: " + err.Error()
			return v, c
		}
		if !allowed {
			v.Revoked, v.Reason = true, "tenant_not_allowed: the service tenant "+c.Tenant+" is disabled"
			return v, c
		}
		// What the service is opened to is live too (fleet.svc.<n>.providers,
		// within the policy cache): a provider closed since the mint — or a
		// renewal — no longer verifies, and Claude needs the allowlist to
		// name its accounts (SvcStandingClaudeWhy). Judged after the pass's
		// own record, as a reason of its own (ProviderClosed): a usage report
		// for a request that went out before the close is still filed.
		if wantProvider != "" && hasString(c.Providers, wantProvider) {
			open, opened, err := e.svcStandingOpen(c.Principal)
			if err != nil {
				v.Reason = "hub error: " + err.Error()
				return v, c
			}
			if !svcHas(open, wantProvider) {
				// closed — or DeepSeek with no effective budget left (a
				// budget cleared behind the settings route, old data): the
				// same soft reason, a request already sent is still filed
				closedWhy = ProviderNotOpenWord + ": the service is no longer opened to " + wantProvider
				if svcHas(opened, wantProvider) {
					closedWhy = ProviderNotOpenWord + ": " + SvcNoBudgetWhy(c.Principal)
				}
			} else if wantProvider == Claude {
				pol, err := e.d.Hub.SourcePolicy("", c.Principal)
				if err != nil {
					v.Reason = "hub error: " + err.Error()
					return v, c
				}
				listed, err := e.Sources(c.Principal, "", Claude)
				if err != nil {
					v.Reason = "hub error: " + err.Error()
					return v, c
				}
				if why := SvcStandingClaudeWhy(pol, c.Principal, listed); why != "" {
					v.Reason = why
					return v, c
				}
			}
		}
	}
	switch {
	case row.PrincipalID != c.Principal || row.WorkerID != c.WorkerID || row.Machine != c.Machine:
		v.Reason = "does not match the pass on record"
	case row.RevokedAt != nil:
		v.Revoked, v.Reason = true, "revoked at "+row.RevokedAt.Format(time.RFC3339)+optional(" by "+row.RevokedBy, row.RevokedBy != "")
	case ent.revWhy != "":
		v.Revoked, v.Reason = true, ent.revWhy
	case ent.offWhy != "":
		v.Reason = ent.offWhy
	case wantPrincipal != "" && wantPrincipal != c.Principal:
		v.Reason = "issued to another principal"
	case wantProvider != "" && !hasString(c.Providers, wantProvider):
		v.Reason = "does not cover " + wantProvider
	case closedWhy != "":
		v.Reason = closedWhy
	default:
		v.Valid = true
	}
	return v, c
}

// ProviderNotOpenWord heads the reason a standing pass gets for a provider
// its service has been closed to since the mint.
const ProviderNotOpenWord = "provider_not_open"

// ProviderClosed says whether a verify reason is only that: the pass is its
// own and on record, but its service no longer opens the provider. New
// requests are refused; a usage report for one already sent is still filed.
func ProviderClosed(reason string) bool {
	return strings.HasPrefix(reason, ProviderNotOpenWord+":")
}

// PassEndpoint is the endpoint pass id was issued to — the machine whose
// subscription allowlist binds its session (claude-fleet#3043); "" when its
// record cannot be read, which machine allowlists then refuse. A
// task-runner pass (no endpoint, machine task-runner) answers
// TaskRunnerEndpoint.
func (e embedded) PassEndpoint(id string, now time.Time) string {
	if row, ok := e.d.Passes.cachedRow(id, now); ok {
		return PolicyEndpointOf(row)
	}
	row, err := e.d.Store.SessionCredByID(id)
	if err != nil {
		return ""
	}
	return PolicyEndpointOf(row)
}

// The shared task runner's fixed machine and policy endpoint (task_runner.go).
const (
	TaskRunnerMachine  = "task-runner"
	TaskRunnerEndpoint = "machine:task-runner"
)

// PolicyEndpointOf is the endpoint a pass's subscription policy is read for.
func PolicyEndpointOf(row SessionCred) string {
	if row.EndpointID == "" && row.Machine == TaskRunnerMachine {
		return TaskRunnerEndpoint
	}
	return row.EndpointID
}

// MintRequest is what a pass is asked for: its providers (checked by the
// caller), its life and its kind.
type MintRequest struct {
	Providers []string
	TTL       time.Duration
	Kind      string
}

// MintPass signs a pass for the session cl names — the person (Sub), the
// session (WorkerID, WorkerKey, FleetID) on the node (Machine, OSUser,
// Endpoint) — unless the person or the machine is revoked, or the machine's
// policy leaves them out. The pass is recorded before it is signed.
// Refusals: 400 invalid_argument · 403 revoked · 403 machine_off. No budget is
// checked (§8 #11).
//
// A service run's pass (CRED-GATEWAY.md §7 ⑤a) carries its service, tenant
// and run in the claims (Svc = the service principal, the same as Sub); the
// pass and its row carry them as svc_runner.go writes them. Nothing the hub
// mints today sets them (fleet_session_cred.go), so its passes are as before.
func (e embedded) MintPass(cl Claims, req MintRequest, now time.Time) (PassClaims, string, error) {
	if (cl.Svc != "" && cl.Svc != cl.Sub) || ((cl.Tenant != "" || cl.Run != "") && cl.Svc == "") {
		return PassClaims{}, "", refuse(http.StatusBadRequest, "invalid_argument", "a service run's pass names its own service as the subject")
	}
	if rev, err := e.d.Store.RevokedFor(cl.Machine, cl.Sub); err != nil {
		return PassClaims{}, "", err
	} else if rev != nil {
		return PassClaims{}, "", refuse(http.StatusForbidden, RefuseRevoked, "revoked at "+rev.RevokedAt.Format(time.RFC3339))
	}
	if mwhy, err := e.d.Hub.MachineDenied(cl.Endpoint, cl.Machine, cl.Sub); err != nil {
		return PassClaims{}, "", err
	} else if mwhy != "" {
		return PassClaims{}, "", refuse(http.StatusForbidden, RefuseMachineOff, MachineDisabledWord+"："+mwhy)
	}
	var rnd [16]byte
	if _, err := rand.Read(rnd[:]); err != nil {
		return PassClaims{}, "", err
	}
	iat := now.Truncate(time.Second)
	v := 1
	if req.Kind == PassKindH2 && len(e.d.SignKey) == ed25519.PrivateKeySize {
		v = 2
	}
	claims := PassClaims{V: v, ID: "sc_" + hex.EncodeToString(rnd[:]), Principal: cl.Sub, WorkerID: cl.WorkerID,
		Machine: cl.Machine, Providers: req.Providers, Iat: iat.Unix(), Exp: iat.Add(req.TTL).Unix(),
		Svc: strings.TrimPrefix(cl.Svc, "svc:"), Tenant: cl.Tenant, Run: cl.Run}
	row := SessionCred{ID: claims.ID, PrincipalID: cl.Sub, WorkerID: cl.WorkerID, WorkerKey: cl.WorkerKey,
		FleetID: cl.FleetID, Machine: cl.Machine, OSUser: cl.OSUser, EndpointID: cl.Endpoint, Providers: req.Providers,
		Tenant: cl.Tenant, IssuedAt: iat, ExpiresAt: time.Unix(claims.Exp, 0)}
	if err := e.d.Store.AddSessionCred(row); err != nil {
		return PassClaims{}, "", err
	}
	return claims, e.signPass(claims), nil
}

// Renewal is a renewed pass: its new claims and token, its row, and whether
// it had lapsed.
type Renewal struct {
	Claims PassClaims
	Token  string
	Row    SessionCred
	Lapsed bool
}

// RenewPass hands the issuing node (cl.Endpoint) the same pass with a new
// expiry — as long as it still holds (fresh read, not the cache) and the
// login is still that person. A lapsed pass (#2012) is checked as of its own
// last second and renewed within PassRenewGrace.
// Refusals: 403 invalid · 404 not_found · 403 no_principal.
func (e embedded) RenewPass(cl Claims, tok string, now time.Time) (Renewal, error) {
	at := now
	if pc, why := e.ParsePass(tok, now); why == "expired" && pc != nil {
		at = time.Unix(pc.Exp-1, 0)
	}
	v, c := e.VerifyPass(tok, "", "", true, at)
	if !v.Valid {
		return Renewal{}, refuse(http.StatusForbidden, "invalid", v.Reason)
	}
	row, err := e.d.Store.SessionCredByID(c.ID)
	if err != nil {
		return Renewal{}, err
	}
	// The grace runs from the newest expiry on record — the session may
	// still hold the string it was born with, older than its last renewal.
	lapsed := !row.ExpiresAt.After(now)
	if lapsed && !row.ExpiresAt.Add(PassRenewGrace).After(now) {
		return Renewal{}, refuse(http.StatusForbidden, "invalid", "the pass ran out "+row.ExpiresAt.UTC().Format(time.RFC3339)+", past the renewal grace")
	}
	if row.EndpointID != cl.Endpoint {
		return Renewal{}, refuse(http.StatusNotFound, "not_found", "no such pass on this node")
	}
	if p, err := e.d.Hub.PrincipalForLease(row.EndpointID, row.Machine, row.OSUser, now); err != nil || p != row.PrincipalID {
		return Renewal{}, refuse(http.StatusForbidden, RefuseNoPrincipal, row.OSUser+" on "+row.Machine+" is no longer "+row.PrincipalID)
	}
	ttl := time.Duration(c.Exp-c.Iat) * time.Second
	if ttl < PassMinTTL || ttl > PassTTL {
		ttl = PassTTL
	}
	iat := now.Truncate(time.Second)
	nc := *c
	nc.Iat, nc.Exp = iat.Unix(), iat.Add(ttl).Unix()
	if row.Machine == SvcStandingMachine {
		// a standing pass keeps only what its service is still opened to
		open, _, err := e.svcStandingOpen(c.Principal)
		if err != nil {
			return Renewal{}, err
		}
		if nc.Providers = SvcStandingNarrow(c.Providers, open); len(nc.Providers) == 0 {
			return Renewal{}, refuse(http.StatusForbidden, "invalid", "the service is opened to none of this pass's providers any more")
		}
	}
	ok, err := e.d.Store.RenewSessionCred(c.ID, time.Unix(nc.Exp, 0), now, now.Add(-PassRenewGrace))
	if err != nil {
		return Renewal{}, err
	}
	e.d.Passes.Drop(c.ID)
	if !ok {
		return Renewal{}, refuse(http.StatusForbidden, "invalid", "the pass was revoked or ran out")
	}
	return Renewal{Claims: nc, Token: e.signPass(nc), Row: row, Lapsed: lapsed}, nil
}

// RevokePass revokes one pass: the issuing node's (endpointID) or the
// operator's (endpointID ""). It answers the row and whether this call
// revoked it (false = it already was). Refusal: 404 not_found.
func (e embedded) RevokePass(id, endpointID, actor, reason string, now time.Time) (SessionCred, bool, error) {
	row, err := e.d.Store.SessionCredByID(id)
	if errors.Is(err, ErrNoSessionCred) || (err == nil && endpointID != "" && row.EndpointID != endpointID) {
		return row, false, refuse(http.StatusNotFound, "not_found", "no such pass"+optional(" on this node", endpointID != ""))
	}
	if err != nil {
		return row, false, err
	}
	ok, err := e.d.Store.RevokeSessionCred(id, actor, reason, now)
	if err != nil {
		return row, false, err
	}
	e.d.Passes.Drop(id)
	return row, ok, nil
}

// Passes lists pass records, metadata only (never a pass).
func (e embedded) Passes(liveOnly bool, now time.Time, limit int) ([]SessionCred, error) {
	return e.d.Store.SessionCreds(liveOnly, now, limit)
}

// PassesSignedBefore is how many passes a node may still renew were last
// signed before t (claude-fleet#4138).
func (e embedded) PassesSignedBefore(t, now time.Time) (int, error) {
	return e.d.Store.SessionCredsSignedBefore(t, now.Add(-PassRenewGrace))
}

// InspectRequest asks to attest an already held pass.
type InspectRequest struct {
	Original  string
	Effective string
	WorkerID  string
	Provider  string
}

// InspectPass attests an already held pass without issuing, renewing,
// choosing an account, or forwarding a provider request. The original pass
// may have expired, but only a valid held renewal of that SAME scope, held by
// the issuing node (endpointID), can prove it. ok false = unverified.
func (e embedded) InspectPass(_ Claims, req InspectRequest, endpointID string, now time.Time) (map[string]any, bool) {
	original, why := e.ParsePass(req.Original, now)
	if original == nil || (why != "" && why != "expired") {
		return nil, false
	}
	v, effective := e.VerifyPass(req.Effective, original.Principal, req.Provider, true, now)
	if !v.Valid || effective == nil || original.ID != effective.ID || original.WorkerID != effective.WorkerID ||
		original.Machine != effective.Machine || original.Principal != effective.Principal ||
		strings.Join(original.Providers, "\x00") != strings.Join(effective.Providers, "\x00") || effective.WorkerID != req.WorkerID {
		return nil, false
	}
	row, err := e.d.Store.SessionCredByID(effective.ID)
	if err != nil || row.EndpointID != endpointID || row.RevokedAt != nil || !row.ExpiresAt.After(now) ||
		row.PrincipalID != effective.Principal || row.WorkerID != effective.WorkerID || row.Machine != effective.Machine ||
		strings.Join(row.Providers, "\x00") != strings.Join(effective.Providers, "\x00") {
		return nil, false
	}
	if principal, err := e.d.Hub.PrincipalForLease(row.EndpointID, row.Machine, row.OSUser, now); err != nil || principal != row.PrincipalID {
		return nil, false
	}
	bind, err := e.d.Store.SessionBindFor(req.WorkerID, req.Provider)
	if err != nil && !errors.Is(err, ErrNoSessionBind) {
		return nil, false
	}
	var binding any
	if err == nil {
		binding = bind
	}
	return map[string]any{"id": row.ID, "principal": row.PrincipalID,
		"worker_id": row.WorkerID, "machine": row.Machine, "endpoint_id": row.EndpointID,
		"provider": req.Provider, "binding": binding}, true
}
