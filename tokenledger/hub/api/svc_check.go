package api

import (
	"context"
	"errors"
	"fmt"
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
// live token used within SvcCheckInUse — is asked of the core the way it will
// be asked after the switch —
//
//   - a service that mints standing passes (pass:issue, a live token): the
//     core mints a short check pass held to its newest live token, the core's
//     resolve (the call the central proxy makes) answers it with a Codex
//     access, and the check pass is revoked again;
//   - every standing pass already on the core (a row the migration copied or
//     one minted since): the core judges it as the hub does — one the hub
//     still holds verifies on the core (signed from its row, verified fresh,
//     nothing written), one the hub holds no more (its token revoked or run
//     out, its service disabled) the core refuses too;
//   - a service that borrows the Codex pool (creds:lease, a live token): the
//     core lists the pool's Codex rows.
//
// Nothing a service holds is used: no token, no pass of its own. Nothing is
// printed of an access token. The check pass's worker is the service's
// standing worker with "/check" after it, so it moves no binding of the
// service's own sessions.

// SvcCheckLine is one line of the check: a service, what was asked, and
// whether the core answered it.
type SvcCheckLine struct {
	Principal string
	What      string
	OK        bool
	Detail    string
}

func (l SvcCheckLine) String() string {
	word := "ok  "
	if !l.OK {
		word = "FAIL"
	}
	return fmt.Sprintf("%s %s %s: %s", word, l.Principal, l.What, l.Detail)
}

// SvcCheckWorkerSuffix follows a check pass's standing worker id.
const SvcCheckWorkerSuffix = "/check"

// SvcCheckInUse is how recently a service's token was used for the service
// to be in use (a service nobody runs is not asked; its standing passes on
// the core still are).
const SvcCheckInUse = 30 * 24 * time.Hour

// CredgateSvcCheck runs the check (remote only: embedded the hub itself is
// the core, and nothing is asked).
func (s *Server) CredgateSvcCheck(ctx context.Context, now time.Time) ([]SvcCheckLine, error) {
	if s.CredRemote == nil {
		return nil, errors.New("this hub's credential gateway core is embedded: nothing to check")
	}
	core := s.CredRemote
	ps, err := s.Store.SvcPrincipals()
	if err != nil {
		return nil, err
	}
	var out []SvcCheckLine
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
			out = append(out, s.svcCheckPass(ctx, core, p, tok.Prefix, now))
		}
		if p.Has(store.SvcCredsLease) {
			rows, err := core.ListSources(store.PoolPrincipal)
			line := SvcCheckLine{Principal: p.ID, What: "lend codex"}
			n := 0
			for _, c := range rows {
				if c.Provider == credgate.Codex {
					n++
				}
			}
			switch {
			case err != nil:
				line.Detail = "the core's pool rows: " + err.Error()
			case n == 0:
				line.Detail = "the core holds no shared-pool Codex row to lend"
			default:
				line.OK, line.Detail = true, fmt.Sprintf("the core holds %d shared-pool Codex row(s)", n)
			}
			out = append(out, line)
		}
	}
	held, err := s.svcCheckStanding(core, now)
	return append(out, held...), err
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

// svcCheckPass mints, resolves and revokes one check pass for p.
func (s *Server) svcCheckPass(ctx context.Context, core *credgate.Remote, p store.SvcPrincipal, prefix string, now time.Time) SvcCheckLine {
	line := SvcCheckLine{Principal: p.ID, What: "standing pass"}
	worker := svcStandingWorkerPrefix + p.Name + SvcCheckWorkerSuffix
	pc, tok, err := core.MintPass(credgate.Claims{Sub: p.ID, WorkerID: worker, WorkerKey: svcStandingTokenWord + prefix,
		Machine: svcStandingMachine, Svc: p.ID},
		credgate.MintRequest{Providers: svcStandingProviders, TTL: credgate.PassMinTTL, Kind: credgate.PassKindH2}, now)
	if err == nil && (tok == "" || pc.ID == "") {
		err = ErrRemoteHubPass
	}
	if err != nil {
		line.Detail = "the core mints no pass: " + err.Error()
		return line
	}
	defer func() {
		if _, _, err := core.RevokePass(pc.ID, "", "svc-check", "the cutover check's pass", time.Now()); err != nil {
			line.OK, line.Detail = false, line.Detail+"; the check pass "+pc.ID+" was not revoked: "+err.Error()
		}
		core.ForgetPass(pc.ID)
	}()
	res, err := core.Resolve(ctx, credproxy.ResolveRequest{Cred: tok, Provider: credgate.Codex}, time.Now())
	switch {
	case err != nil:
		line.Detail = "the core's resolve: " + err.Error()
	case !res.Valid:
		line.Detail = "the core's resolve refused it: " + strings.TrimSpace(res.Reason+" "+res.Error)
	case res.AccessToken == "":
		line.Detail = "the core's resolve answered no Codex access"
	default:
		line.OK, line.Detail = true, "minted with token "+prefix+", resolved to "+res.Owner+"/"+res.Account+", revoked"
	}
	return line
}

// svcCheckStanding verifies every live standing pass the core holds, as of
// its row: signed by the core (SignPass signs only a row it has), verified
// fresh, and held to the hub's own word on it (svcStandingRevoked): a pass
// the hub still holds must verify, one it holds no more must not — either
// way the core and the hub disagreeing is the failure. A check pass of a run
// before is left out.
func (s *Server) svcCheckStanding(core *credgate.Remote, now time.Time) ([]SvcCheckLine, error) {
	rows, err := core.Passes(true, now, 10000)
	if err != nil {
		return nil, fmt.Errorf("the core's passes: %w", err)
	}
	sort.Slice(rows, func(i, j int) bool { return rows[i].ID < rows[j].ID })
	var out []SvcCheckLine
	for _, r := range rows {
		if r.Machine != svcStandingMachine || strings.HasSuffix(r.WorkerID, SvcCheckWorkerSuffix) {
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
			line.Detail = "the core no longer holds it, the hub does: " + v.Reason
		case !v.Valid:
			line.OK, line.Detail = true, "ended on both (hub: "+hubWhy+")"
		default:
			line.Detail = "the core still holds it, the hub does not: " + hubWhy
		}
		out = append(out, line)
	}
	return out, nil
}
