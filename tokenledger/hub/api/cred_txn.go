package api

import (
	"context"
	"log"
	"strconv"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// The cross-boundary transactions with a remote core (docs/dev/CRED-GATEWAY.md
// §7 ③c «跨边界的事务»). Embedded, each is still one transaction of the
// hub's own store and nothing here runs; remote:
//
//   - ActivateCredPolicy and every policy write: credPushGate (cred_push.go);
//   - RetireEndpointAs: the hub retires the endpoint in its own store, then
//     has the core revoke the endpoint's passes (idempotent); a revoke the
//     core did not take is retried by CredgateRetireTick until it does, off
//     a cursor of retire times — so a retire from `ccquota endpoint retire`
//     against the hub's database is swept too;
//   - tm_pay.go: the core's ledger is copied into the hub's pool_usage by id
//     (CredgateLedgerTick); the plan cursor and the draw stay in the hub's
//     own transaction, at least once, idempotent by id;
//   - RekeyPrincipal: the core's re-key runs first, inside the hub's
//     transaction once both ids are checked (store.RekeyPrincipalWith).
//
// The usage row's stamping (stampPoolUsage) stays the core's own: a remote
// core stamps from its own tables; the claims that would carry the hub's
// org / task are a ④ item.

// credgateRetireCursor is the retire time (unix ns) the core has confirmed
// every revoke up to.
const credgateRetireCursor = "credgate.retire_after"

// credRetired has a remote core revoke a just-retired endpoint's passes. A
// failure is logged; the sweep retries it. It returns the passes revoked.
func (s *Server) credRetired(endpointID, actor, reason string) int {
	if s.CredRemote == nil {
		return 0
	}
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	n, err := s.CredRemote.RevokeEndpoint(ctx, endpointID, actor, retireWhy(reason))
	if err != nil {
		log.Printf("credgate: revoke the passes of retired endpoint %s: %v (retried)", endpointID, err)
		return 0
	}
	return n
}

func retireWhy(reason string) string {
	why := "the node's enrollment was revoked"
	if reason != "" {
		why += ": " + reason
	}
	return why
}

// CredgateRetireTick revokes on the core the passes of every endpoint
// retired since the cursor, oldest first, and moves the cursor past each one
// the core confirmed. The first failure stops the sweep: the next tick
// starts there again.
func (s *Server) CredgateRetireTick(ctx context.Context) {
	if s.CredRemote == nil {
		return
	}
	settings, err := s.Store.FleetSettings()
	if err != nil {
		log.Printf("credgate retire sweep: %v", err)
		return
	}
	ns, _ := strconv.ParseInt(settings[credgateRetireCursor], 10, 64)
	eps, err := s.Store.RetiredEndpointsSince(time.Unix(0, ns))
	if err != nil {
		log.Printf("credgate retire sweep: %v", err)
		return
	}
	done := ns
	for _, e := range eps {
		if _, err := s.CredRemote.RevokeEndpoint(ctx, e.ID, "hub", retireWhy("")); err != nil {
			log.Printf("credgate retire sweep: endpoint %s: %v", e.ID, err)
			break
		}
		done = e.At.UnixNano() + 1
	}
	if done != ns {
		if err := s.Store.SetFleetSetting(credgateRetireCursor, strconv.FormatInt(done, 10), time.Now()); err != nil {
			log.Printf("credgate retire sweep: cursor: %v", err)
		}
	}
}

// CredgateLedgerTick copies the core's ledger rows the hub does not have yet
// into its own pool_usage.
func (s *Server) CredgateLedgerTick(ctx context.Context) {
	if s.CredRemote == nil {
		return
	}
	after, err := s.Store.PoolUsageMaxID()
	if err != nil {
		log.Printf("credgate ledger: %v", err)
		return
	}
	for {
		rows, err := s.CredRemote.Ledger(ctx, after, 2000)
		if err != nil {
			log.Printf("credgate ledger: %v", err)
			return
		}
		if len(rows) == 0 {
			return
		}
		ls := make([]store.LedgerRow, len(rows))
		for i, r := range rows {
			ls[i] = store.LedgerRow{ID: r.ID, PoolUsage: r.PoolUsage}
		}
		if _, err := s.Store.MirrorPoolUsage(ls); err != nil {
			log.Printf("credgate ledger: %v", err)
			return
		}
		after = rows[len(rows)-1].ID
		if len(rows) < 2000 {
			return
		}
	}
}

// rekeyPrincipal is store.RekeyPrincipal with a remote core's half first.
func (s *Server) rekeyPrincipal(from, to, displayName, actor string, now time.Time) (*store.RekeyResult, error) {
	if s.CredRemote == nil {
		return s.Store.RekeyPrincipal(from, to, displayName, actor, now)
	}
	return s.Store.RekeyPrincipalWith(from, to, displayName, actor, now, func(from, to string) error {
		ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		_, err := s.CredRemote.Rekey(ctx, from, to)
		return err
	})
}
