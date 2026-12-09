package api

import (
	"context"
	"log"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
)

// ensuringCore is the remote core as the hub calls it (cred, remote only):
// before the four calls that issue or lease — MintPass, RenewPass,
// Preflight, LeaseForMachine — the documents that call is judged by are made
// current on the core (credDocsEnsure: the machine's m:, the person's p: and
// budgets, an organization's, a service's). So a machine that just joined, a
// trial identity just made, a person who just paid is judged right at their
// first call, not at the next reconcile. A push that cannot reach the core
// answers this call as the core being unavailable (503 credgate_unavailable,
// BREAK-IT credgate-down) and undoes nothing. Every other call goes straight
// through. The central proxy's resolve goes to the core directly, not
// through the hub: it is covered by the pusher (RunCredPush), within the
// proxy's own cache's order of time.
type ensuringCore struct {
	*credgate.Remote
	s *Server
}

func (c ensuringCore) ensure(ctx context.Context, cl credgate.Claims, why string) error {
	machines := []string{cl.Machine}
	if cl.Endpoint != "" {
		machines = append(machines, c.s.policyMachine(cl.Endpoint))
	}
	if err := c.s.credDocsEnsure(ctx, cl.Sub, machines...); err != nil {
		log.Printf("credgate push before %s: %v", why, err)
		return &credgate.Unavailable{Why: why + ": the documents it is judged by could not be pushed"}
	}
	return nil
}

func (c ensuringCore) MintPass(cl credgate.Claims, req credgate.MintRequest, now time.Time) (credgate.PassClaims, string, error) {
	if err := c.ensure(context.Background(), cl, "MintPass"); err != nil {
		return credgate.PassClaims{}, "", err
	}
	return c.Remote.MintPass(cl, req, now)
}

func (c ensuringCore) RenewPass(cl credgate.Claims, tok string, now time.Time) (credgate.Renewal, error) {
	if err := c.ensure(context.Background(), cl, "RenewPass"); err != nil {
		return credgate.Renewal{}, err
	}
	return c.Remote.RenewPass(cl, tok, now)
}

// Preflight answers no verdict when the documents could not be pushed: its
// handler says 503 credgate_unavailable for that (B8).
func (c ensuringCore) Preflight(cl credgate.Claims, provider string) (verdict, reason string, accounts int) {
	if err := c.ensure(context.Background(), cl, "Preflight"); err != nil {
		return "", "", 0
	}
	return c.Remote.Preflight(cl, provider)
}

func (c ensuringCore) LeaseForMachine(ctx context.Context, cl credgate.Claims, rejected []credgate.UpstreamRejected) (credgate.MachineLease, error) {
	if err := c.ensure(ctx, cl, "LeaseForMachine"); err != nil {
		return credgate.MachineLease{}, err
	}
	return c.Remote.LeaseForMachine(ctx, cl, rejected)
}
