package api

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"log"
	"net/http"
	"regexp"
	"strings"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// A service's standing pass: a long-running in-cluster service (svc:xiaoerge,
// the WeCom agent in kf-bot) calls Codex through the cluster credential proxy
// with a pass bound to its OWN service principal — no svc-run Job per request.
//
//	POST /v1/svc/pass         pass:issue   {ttl_seconds?, kind?, providers?, tenant?} → a pass
//	POST /v1/svc/pass/renew   pass:issue   {cred} → the same pass, a new exp
//
// The pass is a session pass like every other (fcp-h1 / fcp-h2, ≤
// SessionCredTTL, a fleet_session_creds row), with
//
//	principal svc:<name> · worker_id svc-standing/<name> · machine svc-standing
//	providers ["codex"] by default · svc <name> · optional tenant, no run
//
// Codex by default, the owner's original rule: the cluster's subscriptions
// serve Codex. fleet.svc.<name>.providers opens ONE service's standing pass to
// Claude too ("codex,claude") or to Claude alone ("claude"), and to DeepSeek
// ("codex,deepseek", "deepseek" — the proxy's /v1/proxy/deepseek/ route, a
// paid API key) — the service's call, per service (credgate/svcproviders.go).
// `providers` left out is Codex when it is open, else Claude, else DeepSeek
// (DeepSeek is never added unasked beside a subscription provider); a
// provider the service is not opened to is 400. Each provider asked needs a
// credential the service's allowlist permits (403 no_credential): Claude a
// named Claude account ("*" does not cover Claude), DeepSeek a named DeepSeek
// key or "*".
//
// Its usage is metered under svc:<name> and the signed tenant (empty for
// legacy callers). The whole service and effective tenant ceiling hold at
// mint and every resolve. Named tenants must remain on the service allowlist.
// The yield rule (fleet.svc.<name>.yield_pct) is applied at EVERY new Codex
// request of a standing pass, and at every Claude resolve (the proxy's cache
// life, ≤ 30 s), not only its first: a service that never ends would
// otherwise keep, forever, the account it was first bound to (sessionBind,
// credgate.StandingSvcPass).
//
// Refused: session passes off (503 session_cred_off), no pass:issue scope
// (403, svcOnly), no subscription of an asked provider the service's
// allowlist permits (403 no_credential), over the service's budget (429 quota_exceeded). The token
// that minted it is written on the row (worker_key fcs:<prefix>); every verify
// re-reads that token and the principal (cached ≤ sessionCredCacheTTL), so a
// revoked / expired token or a disabled principal ends its passes — new mints
// stop at once at the service door. Audit: svc.pass.issue · svc.pass.renew.

const (
	SvcPassPath      = "/v1/svc/pass"
	SvcPassRenewPath = "/v1/svc/pass/renew"

	// svcStandingMachine is a standing pass's machine.
	svcStandingMachine = credgate.SvcStandingMachine
	// svcStandingWorkerPrefix + <name> is its worker id.
	svcStandingWorkerPrefix = credgate.SvcStandingWorkerPrefix
	// svcStandingTokenWord + <prefix> is the minting token on the row.
	svcStandingTokenWord = credgate.SvcTokenWord
)

// svcStandingProviders is what a standing pass covers when its service is
// not opened to more: Codex alone (fleet.svc.<name>.providers opens it).
var svcStandingProviders = []string{credgate.Codex}

// svcStandingOpen is what principal's standing pass may cover now (DeepSeek
// only under an effective budget, svcBudgetEffective), and the word alone.
func (s *Server) svcStandingOpen(principal string) (usable, opened []string, err error) {
	settings, err := s.Store.FleetSettings()
	if err != nil {
		return nil, nil, err
	}
	opened = credgate.SvcStandingProviders(settings[credgate.SvcProvidersKey(principal)])
	return credgate.SvcStandingUsable(opened, svcBudgetEffective(settings, svcName(principal))), opened, nil
}

// svcPassProviders is what a mint asking for asked gets for principal, or the
// refusal's words (a 400).
func (s *Server) svcPassProviders(principal string, asked []string) ([]string, string, error) {
	open, opened, err := s.svcStandingOpen(principal)
	if err != nil {
		return nil, "", err
	}
	ps, why := credgate.SvcStandingAsk(asked, open)
	if why != "" && hasString(opened, credgate.DeepSeek) && !hasString(open, credgate.DeepSeek) {
		why += ": " + credgate.SvcNoBudgetWhy(principal)
	}
	return ps, why, nil
}

var svcTenantRE = regexp.MustCompile(`^[a-z0-9-]{1,32}$`)

func svcTenantsKey(principal string) string {
	return "fleet.svc." + svcName(principal) + ".tenants"
}

// Empty is the legacy standing pass, independent of the named app allowlist.
func (s *Server) svcTenantAllowed(principal, tenant string) (bool, error) {
	if tenant == "" {
		return true, nil
	}
	settings, err := s.Store.FleetSettings()
	if err != nil {
		return false, err
	}
	return svcTenantListed(settings[svcTenantsKey(principal)], tenant), nil
}

func svcTenantListed(list, tenant string) bool {
	for _, allowed := range strings.Split(list, ",") {
		if strings.TrimSpace(allowed) == tenant {
			return true
		}
	}
	return false
}

func svcStandingWorker(workerID string) bool {
	return strings.HasPrefix(workerID, credgate.SvcStandingWorkerPrefix)
}

// svcPassMux mounts the standing pass's two routes.
func (s *Server) svcPassMux(m *http.ServeMux) {
	m.Handle(SvcPassPath, s.svcOnly(store.SvcPassIssue, http.HandlerFunc(s.handleSvcPassIssue)))
	m.Handle(SvcPassRenewPath, s.svcOnly(store.SvcPassIssue, http.HandlerFunc(s.handleSvcPassRenew)))
}

func (s *Server) handleSvcPassIssue(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	if r.Method != http.MethodPost {
		w.Header().Set("Allow", "POST")
		httpError(w, http.StatusMethodNotAllowed, "POST {ttl_seconds?, kind?}")
		return
	}
	now := time.Now()
	p, prefix, _ := SvcCallerOf(r.Context())
	tenant := ""
	refuse := func(status int, code, msg string) {
		s.svcAudit(p.ID, "svc.pass.issue", p.ID, "REFUSED", fmt.Sprintf("tenant=%q · %s: %s", tenant, code, msg), now)
		svcRunError(w, status, code, msg)
	}
	if !s.passesOn() {
		refuse(http.StatusServiceUnavailable, SessionCredOff, "session passes are off on this hub")
		return
	}
	var req struct {
		Providers  []string `json:"providers"`
		TTLSeconds int      `json:"ttl_seconds"`
		Kind       string   `json:"kind"`
		Tenant     *string  `json:"tenant"`
	}
	if err := readOptionalJSON(r, &req); err != nil {
		svcRunError(w, http.StatusBadRequest, "invalid_argument", "body: "+err.Error())
		return
	}
	if req.Tenant != nil {
		tenant = *req.Tenant
		if !svcTenantRE.MatchString(tenant) {
			refuse(http.StatusBadRequest, "invalid_argument", "tenant must match [a-z0-9-]{1,32}")
			return
		}
	}
	if allowed, err := s.svcTenantAllowed(p.ID, tenant); err != nil {
		httpError(w, http.StatusInternalServerError, err.Error())
		return
	} else if !allowed {
		refuse(http.StatusForbidden, "tenant_not_allowed", "tenant is not allowed for this service")
		return
	}
	providers, why, err := s.svcPassProviders(p.ID, req.Providers)
	if err != nil {
		svcCoreError(w, err)
		return
	}
	if why != "" {
		svcRunError(w, http.StatusBadRequest, "invalid_argument", why)
		return
	}
	ttl := SessionCredTTL
	if req.TTLSeconds != 0 {
		ttl = time.Duration(req.TTLSeconds) * time.Second
		if ttl < sessionCredMinTTL || ttl > SessionCredTTL {
			svcRunError(w, http.StatusBadRequest, "invalid_argument",
				fmt.Sprintf("ttl_seconds must be %d…%d", int(sessionCredMinTTL.Seconds()), int(SessionCredTTL.Seconds())))
			return
		}
	}
	if s.CredRemote != nil {
		// the allowance and the budget below are the core's answers: the
		// service's documents on it first, as MintPass's own ensure does
		ctx, cancel := context.WithTimeout(r.Context(), credEnsureTimeout)
		err := s.credDocsEnsure(ctx, p.ID, svcStandingMachine)
		cancel()
		if err != nil {
			refuse(http.StatusServiceUnavailable, "credgate_unavailable", "the credential gateway core could not be told this service's documents")
			return
		}
	}
	if hasString(providers, credgate.Claude) {
		// "*" does not cover Claude for a standing pass: the allowlist must
		// name Claude accounts (svcproviders.go) — read after the ensure, as
		// the sources below are
		pol, err := s.credPolicyFor("", p.ID)
		if err != nil {
			svcCoreError(w, err)
			return
		}
		listed, err := s.sessionBindChoices(p.ID, "", credgate.Claude)
		if err != nil {
			svcCoreError(w, err)
			return
		}
		if why := credgate.SvcStandingClaudeWhy(pol, p.ID, listed); why != "" {
			refuse(http.StatusForbidden, "no_credential", why)
			return
		}
	}
	for _, pr := range providers {
		choices, err := s.sessionBindChoices(p.ID, "", pr)
		if err != nil {
			svcCoreError(w, err)
			return
		}
		if len(choices) == 0 {
			refuse(http.StatusForbidden, "no_credential", "no "+pr+" subscription that "+p.ID+"'s allowlist permits"+
				s.noBindWhy(p.ID, "", pr))
			return
		}
	}
	if st, over := s.svcBudgetRefusal(p.ID, tenant, s.budgetClock()); over {
		refuse(http.StatusTooManyRequests, st.ErrorCode, "this service is over its budget")
		return
	}
	if s.CredRemote != nil {
		s.svcPassIssueRemote(w, p, prefix, tenant, req.Kind, providers, ttl, now)
		return
	}
	var rnd [16]byte
	if _, err := rand.Read(rnd[:]); err != nil {
		httpError(w, http.StatusInternalServerError, err.Error())
		return
	}
	iat := now.Truncate(time.Second)
	v := 1
	if (req.Kind == "" || req.Kind == SessionCredKindH2) && len(s.RelaySignKey) == ed25519.PrivateKeySize {
		v = 2
	}
	worker := svcStandingWorkerPrefix + p.Name
	claims := sessionCredClaims{V: v, ID: "sc_" + hex.EncodeToString(rnd[:]), Principal: p.ID, WorkerID: worker,
		Machine: svcStandingMachine, Providers: providers, Iat: iat.Unix(), Exp: iat.Add(ttl).Unix(),
		Svc: p.Name, Tenant: tenant}
	if err := s.credStore().AddSessionCred(store.SessionCred{ID: claims.ID, PrincipalID: p.ID, WorkerID: worker,
		Tenant: tenant, WorkerKey: svcStandingTokenWord + prefix, Machine: svcStandingMachine, Providers: claims.Providers,
		IssuedAt: iat, ExpiresAt: time.Unix(claims.Exp, 0)}); err != nil {
		httpError(w, http.StatusInternalServerError, err.Error())
		return
	}
	tok, err := s.signSessionPass(claims)
	if err != nil {
		credInternal(w, err)
		return
	}
	// «ok» once the pass is signed (⑤b): a remote core that refuses to sign
	// leaves no «ok» behind
	s.svcAudit(p.ID, "svc.pass.issue", p.ID, "ok", "pass "+claims.ID+" ("+strings.Join(providers, ",")+") until "+
		time.Unix(claims.Exp, 0).UTC().Format(time.RFC3339)+" · token "+prefix+fmt.Sprintf(" · tenant=%q", tenant), now)
	writeJSON(w, http.StatusOK, sessionCredAnswer(tok, claims))
}

// handleSvcPassRenew is renewSessionCred for a standing pass: the caller is
// the pass's own principal (any of its live tokens), not a node.
func (s *Server) handleSvcPassRenew(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	if r.Method != http.MethodPost {
		w.Header().Set("Allow", "POST")
		httpError(w, http.StatusMethodNotAllowed, "POST {cred}")
		return
	}
	now := time.Now()
	p, _, _ := SvcCallerOf(r.Context())
	if !s.passesOn() {
		svcRunError(w, http.StatusServiceUnavailable, SessionCredOff, "session passes are off on this hub")
		return
	}
	var req struct {
		Cred string `json:"cred"`
	}
	if err := readOptionalJSON(r, &req); err != nil || req.Cred == "" {
		svcRunError(w, http.StatusBadRequest, "invalid_argument", "body must be {\"cred\": \"fcp-h1.…\" | \"fcp-h2.…\"}")
		return
	}
	tenant := ""
	refuse := func(status int, code, msg string) {
		s.svcAudit(p.ID, "svc.pass.renew", p.ID, "REFUSED", fmt.Sprintf("tenant=%q · %s: %s", tenant, code, msg), now)
		svcRunError(w, status, code, msg)
	}
	at := now
	pc, why := s.parseSessionPass(req.Cred, now)
	if pc != nil {
		tenant = pc.Tenant
	}
	if why == "expired" && pc != nil {
		at = time.Unix(pc.Exp-1, 0) // a lapsed pass is judged as of its last second (#2012)
	}
	v, c := s.verifySessionCred(req.Cred, "", "", true, at)
	if !v.Valid && v.Reason == credgate.UnavailableReason {
		// remote only: the core could not be asked — «try again», never «invalid»
		refuse(http.StatusServiceUnavailable, credgate.UnavailableReason, "the credential gateway core did not answer")
		return
	}
	if !v.Valid {
		refuse(http.StatusForbidden, "invalid", v.Reason)
		return
	}
	if c.Principal != p.ID || c.Machine != svcStandingMachine {
		refuse(http.StatusNotFound, "not_found", "no such standing pass for "+p.ID)
		return
	}
	if s.CredRemote != nil {
		s.svcPassRenewRemote(w, p, req.Cred, refuse, now)
		return
	}
	row, err := s.credStore().SessionCredByID(c.ID)
	if err != nil {
		httpError(w, http.StatusInternalServerError, err.Error())
		return
	}
	lapsed := !row.ExpiresAt.After(now)
	if lapsed && !row.ExpiresAt.Add(SessionCredRenewGrace).After(now) {
		refuse(http.StatusForbidden, "invalid", "the pass ran out "+row.ExpiresAt.UTC().Format(time.RFC3339)+", past the renewal grace")
		return
	}
	ttl := time.Duration(c.Exp-c.Iat) * time.Second
	if ttl < sessionCredMinTTL || ttl > SessionCredTTL {
		ttl = SessionCredTTL
	}
	iat := now.Truncate(time.Second)
	nc := *c
	nc.Iat, nc.Exp = iat.Unix(), iat.Add(ttl).Unix()
	// a renewal keeps only what the service is still opened to
	open, _, err := s.svcStandingOpen(p.ID)
	if err != nil {
		svcCoreError(w, err)
		return
	}
	if nc.Providers = credgate.SvcStandingNarrow(c.Providers, open); len(nc.Providers) == 0 {
		refuse(http.StatusForbidden, "invalid", "the service is opened to none of this pass's providers any more")
		return
	}
	ok, err := s.credStore().RenewSessionCred(c.ID, time.Unix(nc.Exp, 0), now, now.Add(-SessionCredRenewGrace))
	if err != nil {
		httpError(w, http.StatusInternalServerError, err.Error())
		return
	}
	s.cred().ForgetPass(c.ID)
	if !ok {
		refuse(http.StatusForbidden, "invalid", "the pass was revoked or ran out")
		return
	}
	tok, err := s.signSessionPass(nc)
	if err != nil {
		credInternal(w, err)
		return
	}
	s.svcAudit(p.ID, "svc.pass.renew", p.ID, "ok", "pass "+c.ID+optional(" (lapsed)", lapsed)+" until "+
		time.Unix(nc.Exp, 0).UTC().Format(time.RFC3339)+fmt.Sprintf(" · tenant=%q", c.Tenant), now)
	writeJSON(w, http.StatusOK, sessionCredAnswer(tok, nc))
}

// svcPassIssueRemote mints a standing pass on a core that runs on its own
// (CRED-GATEWAY.md §6.2): the hub judged the service (its token's scope), its
// tenant, its providers and their allowance, and its budget; the core writes the row beside
// the people's passes, on its clock, and holds it to the token that minted
// it — the service's tokens reach the core in its pushed document
// (svcStandingDoc), so a revoked token or a disabled service ends its passes
// there as here. Embedded never runs this.
func (s *Server) svcPassIssueRemote(w http.ResponseWriter, p store.SvcPrincipal, prefix, tenant, kind string, providers []string, ttl time.Duration, now time.Time) {
	if kind == "" {
		kind = SessionCredKindH2 // as embedded: an h2 pass unless h1 is asked
	}
	worker := svcStandingWorkerPrefix + p.Name
	pc, tok, err := s.cred().MintPass(credgate.Claims{Sub: p.ID, WorkerID: worker, WorkerKey: svcStandingTokenWord + prefix,
		Machine: svcStandingMachine, Svc: p.ID, Tenant: tenant},
		credgate.MintRequest{Providers: providers, TTL: ttl, Kind: kind}, now)
	if err == nil && (tok == "" || pc.ID == "") {
		err = ErrRemoteHubPass
	}
	if err != nil {
		st, code, msg := svcCoreRefusal(err)
		s.svcAudit(p.ID, "svc.pass.issue", p.ID, "REFUSED", fmt.Sprintf("tenant=%q · %s: %s", tenant, code, msg), now)
		svcRunError(w, st, code, msg)
		return
	}
	s.svcAudit(p.ID, "svc.pass.issue", p.ID, "ok", "pass "+pc.ID+" ("+strings.Join(providers, ",")+") until "+
		time.Unix(pc.Exp, 0).UTC().Format(time.RFC3339)+" · token "+prefix+fmt.Sprintf(" · tenant=%q", tenant), now)
	writeJSON(w, http.StatusOK, sessionCredAnswer(tok, pc))
}

// svcPassRenewRemote renews a standing pass on a core that runs on its own:
// the hub checked the pass is this service's standing pass; the core checks
// it still holds (fresh, its token too), the grace of a lapsed one, and
// renews its row. The pass has no endpoint: the claims name none, and the
// service as the subject.
func (s *Server) svcPassRenewRemote(w http.ResponseWriter, p store.SvcPrincipal, cred string,
	refuse func(status int, code, msg string), now time.Time) {
	rn, err := s.cred().RenewPass(credgate.Claims{Sub: p.ID, Machine: svcStandingMachine}, cred, now)
	if err == nil && (rn.Token == "" || rn.Claims.ID == "") {
		err = ErrRemoteHubPass
	}
	if err != nil {
		st, code, msg := svcCoreRefusal(err)
		refuse(st, code, msg)
		return
	}
	nc := rn.Claims
	s.svcAudit(p.ID, "svc.pass.renew", p.ID, "ok", "pass "+nc.ID+optional(" (lapsed)", rn.Lapsed)+" until "+
		time.Unix(nc.Exp, 0).UTC().Format(time.RFC3339)+fmt.Sprintf(" · tenant=%q", nc.Tenant), now)
	writeJSON(w, http.StatusOK, sessionCredAnswer(rn.Token, nc))
}

// SvcTellCore, with the core on its own, puts the service's document (its
// tokens, enabled or not) on the core — the core judges a standing pass
// against it on every verify — and then drops the core's verify cache as the
// embedded route drops its own (a cached row is read again). Every road that revokes
// a service token or disables / enables a service calls it (the admin route,
// ccquota svc); an error means the core was NOT told, and the caller says so
// — the core keeps judging by the old document until the pusher's next pass
// gets through. Embedded: nothing (nil).
func (s *Server) SvcTellCore(ctx context.Context, principal string) error {
	if s.CredRemote == nil {
		return nil
	}
	ctx, cancel := context.WithTimeout(ctx, credEnsureTimeout)
	defer cancel()
	if err := s.credDocsEnsure(ctx, principal); err != nil {
		log.Printf("svc %s: its document could not be pushed now: %v", principal, err)
		return err
	}
	s.cred().ForgetPass("")
	return nil
}

// svcNotTold answers an admin write the hub made but the core was not told
// of (remote only): 503 credgate_not_told — the write stands on the hub, the
// core's verdict on the service's passes does not move until a push gets
// through; the op "push" retries it.
func svcNotTold(w http.ResponseWriter, what, principal string, err error) {
	writeJSON(w, http.StatusServiceUnavailable, map[string]string{"error_code": "credgate_not_told",
		"error": what + " is done on the hub, but the credential gateway core was not told (" + err.Error() +
			"): its passes keep verifying there until it is — POST {\"op\":\"push\",\"principal\":\"" + principal + "\"} to retry"})
}

// svcCoreError answers a route's unexpected error in the service door's
// words: a remote core that did not answer is 503 credgate_unavailable
// ({error_code, error}, as the door's other refusals); anything else — and
// everything embedded — the 500 with its text it always was.
func svcCoreError(w http.ResponseWriter, err error) {
	if errors.Is(err, credgate.ErrUnavailable) {
		svcRunError(w, http.StatusServiceUnavailable, "credgate_unavailable", err.Error())
		return
	}
	httpError(w, http.StatusInternalServerError, err.Error())
}

// svcCoreRefusal is a core's refusal in the service door's words: its
// status and code, a core that did not answer 503 credgate_unavailable.
func svcCoreRefusal(err error) (status int, code, msg string) {
	var r *credgate.Refusal
	if errors.As(err, &r) {
		return r.Status, r.Code, r.Message
	}
	if errors.Is(err, credgate.ErrUnavailable) {
		return http.StatusServiceUnavailable, "credgate_unavailable", err.Error()
	}
	return http.StatusInternalServerError, "", err.Error()
}

// svcStandingRevoked is why a standing pass no longer holds — the token that
// minted it is revoked or expired, or its principal disabled or gone — or "".
func (s *Server) svcStandingRevoked(row store.SessionCred, now time.Time) (string, error) {
	prefix, ok := strings.CutPrefix(row.WorkerKey, svcStandingTokenWord)
	if !ok {
		return "its service token is not on record", nil
	}
	t, err := s.Store.SvcTokenByPrefix(prefix)
	if errors.Is(err, store.ErrNoSvcToken) {
		return "its service token " + prefix + " is gone", nil
	}
	if err != nil {
		return "", err
	}
	if t.Principal != row.PrincipalID {
		return "its service token is another principal's", nil
	}
	if !t.Live(now) {
		return "its service token " + prefix + " was revoked or ran out", nil
	}
	p, err := s.Store.SvcPrincipal(row.PrincipalID)
	if errors.Is(err, store.ErrNoSvcPrincipal) {
		return "the service " + row.PrincipalID + " is gone", nil
	}
	if err != nil {
		return "", err
	}
	if !p.Enabled {
		return "the service " + row.PrincipalID + " is disabled", nil
	}
	return "", nil
}
