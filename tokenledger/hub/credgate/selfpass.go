package credgate

import (
	"crypto/ed25519"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"net/http"
	"strings"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate/corestore"
)

// A service as the core's own caller (docs/dev/CRED-GATEWAY.md §6.2, P1 ③c):
// a key with pass:self mints the service's standing pass — sub its own
// svc:<id> (or a tenant of it), its tenant list and budgets on its record,
// «its token still holds» = its key still holds. The hub's /v1/svc/pass stays
// as it is until its callers have moved (P2).

// SelfPassRequest is a pass:self caller's mint.
type SelfPassRequest struct {
	Caller    corestore.Caller
	KeyPrefix string
	Tenant    string
	MintRequest
}

// SelfPassPrincipal is the principal a pass:self caller mints for.
func SelfPassPrincipal(c corestore.Caller) string { return "svc:" + c.ID }

// MintSelfPass mints a service's standing pass the way /v1/svc/pass does:
// Codex unless fleet.svc.<id>.providers opens it to Claude or DeepSeek
// (SvcStandingAsk), its tenant on its record, a source its allowance leaves it, under
// its budget (a budget that cannot be read refuses). Refusals: 400
// invalid_argument · 403 tenant_not_allowed · 403 no_credential · 429
// quota_exceeded / tenant_limit · 403 revoked.
func MintSelfPass(c Core, r SelfPassRequest, now time.Time) (PassClaims, string, error) {
	e, ok := c.(embedded)
	if !ok {
		return PassClaims{}, "", errors.New("credgate: a self pass is minted by the core itself")
	}
	if !e.PassOn() {
		return PassClaims{}, "", refuse(http.StatusServiceUnavailable, PassOff, "session passes are off on this core")
	}
	principal := SelfPassPrincipal(r.Caller)
	if r.Tenant != "" {
		listed := false
		for _, t := range r.Caller.Tenants {
			listed = listed || strings.TrimSpace(t) == r.Tenant
		}
		if !listed {
			return PassClaims{}, "", refuse(http.StatusForbidden, "tenant_not_allowed", "tenant is not allowed for this service")
		}
	}
	open, opened, err := e.svcStandingOpen(principal)
	if err != nil {
		return PassClaims{}, "", err
	}
	providers, why := SvcStandingAsk(r.Providers, open)
	if why != "" && svcHas(opened, DeepSeek) && !svcHas(open, DeepSeek) {
		why += ": " + SvcNoBudgetWhy(principal)
	}
	if why != "" {
		return PassClaims{}, "", refuse(http.StatusBadRequest, "invalid_argument", why)
	}
	ttl := r.TTL
	if ttl == 0 {
		ttl = PassTTL
	}
	if ttl < PassMinTTL || ttl > PassTTL {
		return PassClaims{}, "", refuse(http.StatusBadRequest, "invalid_argument",
			fmt.Sprintf("ttl must be %d…%d seconds", int(PassMinTTL.Seconds()), int(PassTTL.Seconds())))
	}
	if rev, err := e.d.Store.RevokedFor("", principal); err != nil {
		return PassClaims{}, "", err
	} else if rev != nil {
		return PassClaims{}, "", refuse(http.StatusForbidden, RefuseRevoked, "revoked at "+rev.RevokedAt.Format(time.RFC3339))
	}
	if svcHas(providers, Claude) {
		pol, err := e.d.Hub.SourcePolicy("", principal)
		if err != nil {
			return PassClaims{}, "", err
		}
		listed, err := e.Sources(principal, "", Claude)
		if err != nil {
			return PassClaims{}, "", err
		}
		if why := SvcStandingClaudeWhy(pol, principal, listed); why != "" {
			return PassClaims{}, "", refuse(http.StatusForbidden, "no_credential", why)
		}
	}
	for _, p := range providers {
		choices, err := e.Sources(principal, "", p)
		if err != nil {
			return PassClaims{}, "", err
		}
		if len(choices) == 0 {
			return PassClaims{}, "", refuse(http.StatusForbidden, "no_credential", "no "+p+" subscription that "+principal+"'s allowlist permits")
		}
	}
	over, code, _, err := PushedBudget(e.d.Hub, &PassClaims{Principal: principal, Tenant: r.Tenant}, now)
	if err != nil {
		return PassClaims{}, "", err
	}
	if over {
		return PassClaims{}, "", refuse(http.StatusTooManyRequests, code, "this service is over its budget")
	}
	var rnd [16]byte
	if _, err := rand.Read(rnd[:]); err != nil {
		return PassClaims{}, "", err
	}
	iat := now.Truncate(time.Second)
	v := 1
	if (r.Kind == "" || r.Kind == PassKindH2) && len(e.d.SignKey) == ed25519.PrivateKeySize {
		v = 2
	}
	worker := SvcStandingWorkerPrefix + r.Caller.ID
	claims := PassClaims{V: v, ID: "sc_" + hex.EncodeToString(rnd[:]), Principal: principal, WorkerID: worker,
		Machine: SvcStandingMachine, Providers: providers, Iat: iat.Unix(), Exp: iat.Add(ttl).Unix(),
		Svc: r.Caller.ID, Tenant: r.Tenant}
	if err := e.d.Store.AddSessionCred(SessionCred{ID: claims.ID, PrincipalID: principal, WorkerID: worker,
		Tenant: r.Tenant, WorkerKey: SelfPassKeyWord + r.KeyPrefix, Machine: SvcStandingMachine, Providers: claims.Providers,
		IssuedAt: iat, ExpiresAt: time.Unix(claims.Exp, 0)}); err != nil {
		return PassClaims{}, "", err
	}
	return claims, e.signPass(claims), nil
}
