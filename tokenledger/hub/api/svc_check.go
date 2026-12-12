package api

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"sort"
	"strings"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/credproxy"
)

// The cutover's check of the service door (docs/dev/CREDGATE-CUTOVER.md; the
// cloud switch fell back because no check before the proxies moved asked the
// services): with the core on its own, every service in use — enabled, with a
// live token used within SvcCheckInUse — is asked the way it will be after
// the switch, through the hub's OWN routes (the handlers a service's call
// runs, svcOnly's scope check included; only the token's own lookup is left
// out — the check holds no service's token, it names the service's newest
// live token's prefix):
//
//   - a service that mints standing passes (pass:issue): POST /v1/svc/pass
//     (the core's documents ensured, the core mints), /v1/svc/pass/renew (the
//     core renews), the renewed pass resolved by the core as the central proxy
//     resolves it (a Codex access), and the pass revoked on the core again;
//   - a service that borrows the Codex pool (creds:lease): POST
//     /v1/svc/credentials — the core's real lease of each pool Codex row;
//   - every standing pass already on the core (a row the migration copied or
//     one minted since): the core judges it as the hub does — one the hub
//     still holds verifies on the core (signed from its row, verified fresh,
//     nothing written), one the hub holds no more (its token revoked or run
//     out, its service disabled) the core refuses too.
//
// A service with no allowlist of its own is refused a pass by the hub in
// either wiring: it is a skip line (not the switch's), never a FAIL. A check
// that asked no service at all FAILs unless the caller says that is expected
// (AllowNone): a check that asks nothing passes nothing (#5924 review).
//
// Nothing a service holds is used and nothing secret is printed or kept: a
// pass, a renewed pass and a lent access live in this function's variables
// and go with it. What it leaves: each check pass as a REVOKED row on the
// core (revoked by "svc-check", the reason saying so — a `migrate --back`
// carries it to the hub as the revoked row it is), and the route's own audit
// lines (svc.call, svc.pass.issue / renew, the lend's credential audit).

// SvcCheckLine is one line of the check: a service, what was asked, and
// whether the core answered it (Skip: asked of nobody, and why).
type SvcCheckLine struct {
	Principal string
	What      string
	OK        bool
	Skip      bool
	Detail    string
}

func (l SvcCheckLine) String() string {
	word := "ok  "
	switch {
	case l.Skip:
		word = "skip"
	case !l.OK:
		word = "FAIL"
	}
	return fmt.Sprintf("%s %s %s: %s", word, l.Principal, l.What, l.Detail)
}

// Failed is whether the line fails the check.
func (l SvcCheckLine) Failed() bool { return !l.OK && !l.Skip }

// SvcCheckRevokedBy is who a check pass is revoked by on the core.
const SvcCheckRevokedBy = "svc-check"

// SvcCheckInUse is how recently a service's token was used for the service
// to be in use (a service nobody runs is not asked; its standing passes on
// the core still are).
const SvcCheckInUse = 30 * 24 * time.Hour

// SvcCheckOptions: AllowNone — no service in use is expected (a hub with no
// service traffic); without it a check that asked no service FAILs.
type SvcCheckOptions struct {
	AllowNone bool
}

// CredgateSvcCheck runs the check (remote only: embedded the hub itself is
// the core, and nothing is asked).
func (s *Server) CredgateSvcCheck(ctx context.Context, now time.Time, opt SvcCheckOptions) ([]SvcCheckLine, error) {
	if s.CredRemote == nil {
		return nil, errors.New("this hub's credential gateway core is embedded: nothing to check")
	}
	ps, err := s.Store.SvcPrincipals()
	if err != nil {
		return nil, err
	}
	settings, err := s.Store.FleetSettings()
	if err != nil {
		return nil, err
	}
	var out []SvcCheckLine
	asked := 0
	for _, p := range ps {
		if err := ctx.Err(); err != nil {
			return out, err
		}
		tok, live, err := svcNewestLiveToken(s.Store, p.ID, now)
		if err != nil {
			return out, err
		}
		if !p.Enabled || !live || !svcUsedSince(s.Store, p.ID, now.Add(-SvcCheckInUse)) {
			continue
		}
		if p.Has(store.SvcPassIssue) {
			if !credAllowOf(settings, credUserKey(p.ID)).Set {
				out = append(out, SvcCheckLine{Principal: p.ID, What: "standing pass", Skip: true,
					Detail: "no allowlist of its own — the hub refuses its passes in either wiring, not the switch's"})
			} else {
				out = append(out, s.svcCheckPass(ctx, p, tok.Prefix))
				asked++
			}
		}
		if p.Has(store.SvcCredsLease) {
			out = append(out, s.svcCheckLend(ctx, p, tok.Prefix))
			asked++
		}
	}
	held, err := s.svcCheckStanding(s.CredRemote, now)
	out = append(out, held...)
	if err == nil && asked == 0 && !opt.AllowNone {
		out = append(out, SvcCheckLine{Principal: "-", What: "services in use",
			Detail: fmt.Sprintf("no service in use was asked (%d on record; in use = enabled, a live token used within %s) — "+
				"a check that asks nothing passes nothing: say --allow-none only when this hub has no service traffic",
				len(ps), SvcCheckInUse)})
	}
	return out, err
}

// svcNewestLiveToken is principal's newest live token.
func svcNewestLiveToken(st *store.Store, principal string, now time.Time) (store.SvcToken, bool, error) {
	toks, err := st.SvcTokens(principal)
	if err != nil {
		return store.SvcToken{}, false, err
	}
	for _, t := range toks { // newest first
		if t.Live(now) {
			return t, true, nil
		}
	}
	return store.SvcToken{}, false, nil
}

// svcUsedSince: one of principal's tokens was used at or after since.
func svcUsedSince(st *store.Store, principal string, since time.Time) bool {
	toks, err := st.SvcTokens(principal)
	if err != nil {
		return true // unreadable: asked rather than skipped
	}
	for _, t := range toks {
		if t.LastUsed != nil && !t.LastUsed.Before(since) {
			return true
		}
	}
	return false
}

// svcCheckRoute runs one service-door route in this process as p calling
// with its token prefix — the handler and svcOnly's scope check, as a real
// call runs them past the token's lookup. The answer is decoded and returned
// to the caller only.
func (s *Server) svcCheckRoute(ctx context.Context, p store.SvcPrincipal, prefix, scope, path string,
	h http.HandlerFunc, body any) (int, map[string]any) {
	b, _ := json.Marshal(body)
	req := httptest.NewRequestWithContext(context.WithValue(ctx, svcCallerKey{}, &svcCaller{P: p, Prefix: prefix}),
		http.MethodPost, path, bytes.NewReader(b))
	req.Header.Set("Content-Type", "application/json")
	rec := httptest.NewRecorder()
	s.svcOnly(scope, h).ServeHTTP(rec, req)
	var out map[string]any
	_ = json.Unmarshal(rec.Body.Bytes(), &out)
	return rec.Code, out
}

// svcCheckWhy is a route's refusal in a line's words.
func svcCheckWhy(route string, st int, out map[string]any) string {
	code, _ := out["error_code"].(string)
	msg, _ := out["error"].(string)
	return fmt.Sprintf("%s → %d %s", route, st, strings.TrimSpace(code+" "+msg))
}

// svcCheckOldCore: a core older than this hub ignores the service's pushed
// document, and every fcs: standing pass reads «not on record» there.
func svcCheckOldCore(detail string) string {
	if strings.Contains(detail, "is not on record") {
		detail += " — a core older than this hub does not read the service's pushed document: put the core on the hub's image first"
	}
	return detail
}

// svcCheckPass: issue, renew, resolve, revoke — one standing pass of p's.
func (s *Server) svcCheckPass(ctx context.Context, p store.SvcPrincipal, prefix string) SvcCheckLine {
	line := SvcCheckLine{Principal: p.ID, What: "standing pass"}
	st, out := s.svcCheckRoute(ctx, p, prefix, store.SvcPassIssue, SvcPassPath, s.handleSvcPassIssue,
		map[string]any{"ttl_seconds": int(sessionCredMinTTL.Seconds())})
	cred, _ := out["cred"].(string)
	id, _ := out["id"].(string)
	if st != http.StatusOK || cred == "" || id == "" {
		line.Detail = svcCheckOldCore(svcCheckWhy("issue", st, out))
		return line
	}
	defer func() {
		if _, _, err := s.CredRemote.RevokePass(id, "", SvcCheckRevokedBy, "ccquota credgate svc-check: the cutover check's pass", time.Now()); err != nil {
			line.OK, line.Detail = false, line.Detail+"; the check pass "+id+" was not revoked: "+err.Error()
		}
		s.CredRemote.ForgetPass(id)
	}()
	st, out = s.svcCheckRoute(ctx, p, prefix, store.SvcPassIssue, SvcPassRenewPath, s.handleSvcPassRenew,
		map[string]string{"cred": cred})
	renewed, _ := out["cred"].(string)
	if st != http.StatusOK || renewed == "" {
		line.Detail = svcCheckOldCore(svcCheckWhy("issued "+id+", renew", st, out))
		return line
	}
	res, err := s.CredRemote.Resolve(ctx, credproxy.ResolveRequest{Cred: renewed, Provider: credgate.Codex}, time.Now())
	switch {
	case err != nil:
		line.Detail = "issued and renewed " + id + ", the core's resolve: " + err.Error()
	case !res.Valid:
		line.Detail = svcCheckOldCore("issued and renewed " + id + ", the core's resolve refused it: " + strings.TrimSpace(res.Reason+" "+res.Error))
	case res.AccessToken == "":
		line.Detail = "issued and renewed " + id + ", the core's resolve answered no Codex access"
	default:
		line.OK, line.Detail = true, "issued with token "+prefix+", renewed, resolved to "+res.Owner+"/"+res.Account+", revoked ("+id+")"
	}
	return line
}

// svcCheckLend: /v1/svc/credentials as p — the core's real lease of each
// pool Codex row. At least one lent ok; the rows that failed are named.
func (s *Server) svcCheckLend(ctx context.Context, p store.SvcPrincipal, prefix string) SvcCheckLine {
	line := SvcCheckLine{Principal: p.ID, What: "lend codex"}
	st, out := s.svcCheckRoute(ctx, p, prefix, store.SvcCredsLease, SvcCredentialsPath, s.handleSvcCredentials, map[string]any{})
	if st != http.StatusOK {
		line.Detail = svcCheckWhy("lend", st, out)
		return line
	}
	rows, _ := out["credentials"].([]any)
	withdrawn, _ := out["withdrawn"].([]any)
	lent, failed := 0, []string{}
	for _, r := range rows {
		c, _ := r.(map[string]any)
		acc, _ := c["access"].(map[string]any)
		why, _ := c["error"].(string)
		if acc != nil && why == "" {
			lent++
			continue
		}
		name, _ := c["account"].(string)
		failed = append(failed, name+": "+why)
	}
	switch {
	case lent == 0 && len(failed) == 0 && len(withdrawn) > 0:
		// the hub's own policy (its allowlist, a pause) withholds every row:
		// the same in either wiring, not the switch's
		line.Skip, line.Detail = true, fmt.Sprintf("the hub's policy withholds every pool Codex row (%d) — the same in either wiring, not the switch's", len(withdrawn))
	case lent == 0 && len(failed) == 0:
		line.Detail = "lend → 200 with nothing to lend (no shared-pool Codex row on the core)"
	case lent == 0:
		line.Detail = "lend: every row failed — " + strings.Join(failed, "; ")
	default:
		line.OK, line.Detail = true, fmt.Sprintf("the core lent %d shared-pool Codex row(s)", lent)
		if len(failed) > 0 {
			line.Detail += fmt.Sprintf(" (%d failed: %s)", len(failed), strings.Join(failed, "; "))
		}
	}
	return line
}

// svcCheckStanding verifies every live standing pass the core holds, as of
// its row: signed by the core (SignPass signs only a row it has), verified
// fresh, and held to the hub's own word on it (svcStandingRevoked): a pass
// the hub still holds must verify, one it holds no more must not — either
// way the core and the hub disagreeing is the failure.
func (s *Server) svcCheckStanding(core *credgate.Remote, now time.Time) ([]SvcCheckLine, error) {
	rows, err := core.Passes(true, now, 10000)
	if err != nil {
		return nil, fmt.Errorf("the core's passes: %w", err)
	}
	sort.Slice(rows, func(i, j int) bool { return rows[i].ID < rows[j].ID })
	var out []SvcCheckLine
	for _, r := range rows {
		if r.Machine != svcStandingMachine || r.RevokedAt != nil {
			continue
		}
		line := SvcCheckLine{Principal: r.PrincipalID, What: "standing pass " + r.ID}
		tok, err := core.SignPass(credgate.PassClaims{V: 1, ID: r.ID, Principal: r.PrincipalID, WorkerID: r.WorkerID,
			Machine: r.Machine, Providers: r.Providers, Iat: r.IssuedAt.Unix(), Exp: r.ExpiresAt.Unix(),
			Svc: strings.TrimPrefix(r.PrincipalID, "svc:"), Tenant: r.Tenant})
		if err != nil {
			line.Detail = "the core signs it no more: " + err.Error()
			out = append(out, line)
			continue
		}
		hubWhy, err := s.svcStandingRevoked(r, now)
		if err != nil {
			return out, fmt.Errorf("the hub's word on %s: %w", r.ID, err)
		}
		v, _ := core.VerifyPass(tok, "", credgate.Codex, true, now)
		switch {
		case hubWhy == "" && v.Valid:
			line.OK, line.Detail = true, "the core holds it (until "+r.ExpiresAt.UTC().Format(time.RFC3339)+")"
		case hubWhy == "":
			line.Detail = svcCheckOldCore("the core no longer holds it, the hub does: " + v.Reason)
		case !v.Valid:
			line.OK, line.Detail = true, "ended on both (hub: "+hubWhy+")"
		default:
			line.Detail = "the core still holds it, the hub does not: " + hubWhy
		}
		out = append(out, line)
	}
	return out, nil
}
