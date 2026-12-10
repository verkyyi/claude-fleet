package api

import (
	"context"
	"encoding/json"
	"errors"
	"log"
	"net/http"
	"strconv"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// The hub with a remote credential gateway core (docs/dev/CRED-GATEWAY.md §5,
// P1 ③c; CCQUOTA_FLEET_CREDGATE_URL). Server.CredRemote set: cred() is the
// core over HTTP, the settings the core judges by are pushed to it
// (cred_push.go), its events are pulled into the hub's audit here, and the
// service door's pass and lease routes answer 503 — a service becomes the
// core's own caller (§6.2, §6.1). Nil — every hub today — none of this runs:
// the gate below is not in the chain and cred() is the embedded core.

// passesOn says whether session passes are on: the core's word (embedded,
// the hub holds the key; remote, the core does).
func (s *Server) passesOn() bool {
	if s.CredRemote != nil {
		return s.CredRemote.PassOn()
	}
	return len(s.SessionCredKey) != 0
}

// CredgateRemoteOff is the refusal of a route a remote core replaces.
const CredgateRemoteOff = "credgate_remote"

// ErrRemoteHubPass: a remote core answered a task-runner or service-run mint
// with no pass — never handed out as an empty token. With a remote core these
// passes are the core's (MintPass: its row, its clock, its longest life;
// CRED-GATEWAY.md §7 ⑤a), revoked and read back through the Core.
var ErrRemoteHubPass = errors.New("credgate_remote: the remote credential gateway core minted no task-runner or service-run pass")

// hubPassEndRemote revokes a task-runner or service-run pass the remote core
// minted (RevokePass as the operator: no endpoint) and files the revocation
// the nodes' proxies read, as the embedded road does with the hub's own row.
func (s *Server) hubPassEndRemote(passID, actor, why string, now time.Time) {
	row, ok, err := s.cred().RevokePass(passID, "", actor, why, now)
	if err != nil {
		log.Printf("%s: revoke pass %s: %v", actor, passID, err)
		return
	}
	s.cred().ForgetPass(passID)
	if ok {
		s.revRecord([]store.Revocation{{JTI: "fcp:" + row.ID, Machine: revMachine(row.Machine), Principal: row.PrincipalID,
			Exp: row.ExpiresAt.Unix(), Src: "session:" + row.ID, Reason: why}}, now)
	}
}

// credRemoteGate answers the service door's standing pass and borrowed
// leases 503 when the core is remote: those rows live in the core now, and
// a service asks it with its own caller key (pass:self / lease). Embedded it
// is not in the chain.
func (s *Server) credRemoteGate(next http.Handler) http.Handler {
	if s.CredRemote == nil {
		return next
	}
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case SvcPassPath, SvcPassRenewPath, SvcCredentialsPath:
			writeJSON(w, http.StatusServiceUnavailable, map[string]string{"error": CredgateRemoteOff,
				"message": "this hub's credential gateway core runs on its own: ask it with the caller key it gave this service"})
			return
		}
		next.ServeHTTP(w, r)
	})
}

// credgateEventsCursor is the last core event the hub filed (a fleet
// setting, so a restarted hub does not file them twice).
const credgateEventsCursor = "credgate.events_after"

// CredgateEventsEvery is how often the hub pulls the core's events (§5.7).
const CredgateEventsEvery = 5 * time.Second

// RunCredgateEvents pulls the remote core's events into the hub: an
// audit_worker into fleet_audit, a pool_resolve into the silent-usage watch.
// At least once, deduplicated by id through the stored cursor.
// credgateEventsJob is the event pull's job: the alerts sweep's, so the
// two run on one replica.
const credgateEventsJob = "alerts"

func (s *Server) RunCredgateEvents(ctx context.Context) {
	if s.CredRemote == nil {
		return
	}
	t := time.NewTicker(CredgateEventsEvery)
	defer t.Stop()
	start := time.Now()
	led := true // a first lead starts with nothing counted anyway
	for {
		s.coreQuotaEveryLoad() // every replica: Fresh follows the core's interval (H1)
		lead := s.credgateEventsLead(ctx, led)
		led = lead
		s.CredgateEventsTick(ctx)
		if lead {
			s.CoreQuotaSilentCheck(start, time.Now())
		}
		s.CredgateLedgerTick(ctx)
		s.CredgateRetireTick(ctx)
		select {
		case <-ctx.Done():
			return
		case <-t.C:
		}
	}
}

// credgateEventsLead says whether this replica files the core's events now;
// led is whether it did at the last tick. Taking them (back) over forgets the
// refused-read streaks this replica counted before (#5903 review 2, L3): they
// are stale, and another replica counted meanwhile.
func (s *Server) credgateEventsLead(ctx context.Context, led bool) bool {
	lead := s.Elector.Leader(ctx, credgateEventsJob)
	if lead && !led && s.HubQuota != nil {
		s.HubQuota.resetStreaks()
	}
	return lead
}

// CredgateEventsTick is one pull: every event after the cursor, filed, the
// cursor moved past what was filed.
func (s *Server) CredgateEventsTick(ctx context.Context) {
	if s.CredRemote == nil {
		return
	}
	// One replica files the core's events (#5903 review): the replica that
	// sweeps the alerts — so a quota_read's failure streak, pool_relogin and
	// the silent-ledger watch all live in one replica's memory, and no event
	// is filed twice by two replicas reading one cursor. A single hub leads.
	if !s.Elector.Leader(ctx, credgateEventsJob) {
		return
	}
	settings, err := s.Store.FleetSettings()
	if err != nil {
		log.Printf("credgate events: %v", err)
		return
	}
	after, _ := strconv.ParseInt(settings[credgateEventsCursor], 10, 64)
	for {
		evs, err := s.CredRemote.Events(ctx, after, 500)
		if err != nil {
			log.Printf("credgate events: %v", err)
			return
		}
		if len(evs) == 0 {
			return
		}
		last := after
		for _, e := range evs {
			if e.ID <= after {
				continue
			}
			s.fileCredgateEvent(e)
			last = e.ID
		}
		if last == after {
			return
		}
		if err := s.Store.SetFleetSetting(credgateEventsCursor, strconv.FormatInt(last, 10), time.Now()); err != nil {
			log.Printf("credgate events: cursor: %v", err)
			return
		}
		after = last
		if len(evs) < 500 {
			return
		}
	}
}

func (s *Server) fileCredgateEvent(e credgate.RemoteEvent) {
	switch e.Kind {
	case credgate.EventAuditWorker:
		var a credgate.AuditWorkerEvent
		if json.Unmarshal([]byte(e.Body), &a) == nil {
			credHub{s}.AuditWorker(a.Actor, a.WorkerID, a.WorkerKey, a.Action, a.FleetID, a.Detail, a.At)
		}
	case credgate.EventPoolResolve:
		var p credgate.PoolResolveEvent
		if json.Unmarshal([]byte(e.Body), &p) == nil {
			s.notePoolResolve(p.Principal, p.At)
		}
	case credgate.EventQuotaRead:
		var q credgate.QuotaReadEvent
		if json.Unmarshal([]byte(e.Body), &q) == nil {
			s.fileCoreQuotaRead(q)
		}
	default:
		log.Printf("credgate events: %d: kind %q is not one this hub files", e.ID, e.Kind)
	}
}
