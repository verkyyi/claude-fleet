package api

import (
	"log"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/model"
)

// The pool's quota with a remote core (docs/dev/CRED-GATEWAY.md §5.6 末尾,
// P2b). The core reads every source itself (CCQUOTA_CREDGATE_QUOTA=direct,
// credgate.QuotaReader) and files the reading in its own tables — what its
// selection reads (AtLimit, Peak, the Codex pick). Each read reaches the hub
// as one quota_read event, filed here:
//
//   - the reading goes into the hub's own tables exactly as the hub's own
//     reader files one (under the credential identity, endpoint hub:quota,
//     and the copy under a known account UUID) — so the subscriptions page,
//     the overview, read_status / stale and the nodes' pool view
//     (FLEET_ACCOUNT_CEILING, pool.skip_pct) read it with no change;
//   - with CCQUOTA_FLEET_HUB_QUOTA=core (HubQuota.AtCore) the outcome runs as
//     for a read of the hub's own: the failure streak, pool_relogin raised and
//     cleared, the reauth mark through the core, the admins told.
//
// Embedded nothing here runs: no core sends events. An event is filed at
// least once (the cursor moves after a batch): a limits reading filed twice
// is two equal rows, a Codex one is ignored the second time.

// fileCoreQuotaRead files one quota_read event of a remote core.
func (s *Server) fileCoreQuotaRead(q credgate.QuotaReadEvent) {
	if q.CredentialID == "" {
		return
	}
	if q.OK {
		if err := s.fileCoreReading(q); err != nil {
			log.Printf("credgate quota: file %s/%s: %v", q.Provider, q.Account, err)
		}
	}
	h := s.HubQuota
	if h == nil || !h.AtCore {
		if ok, _ := s.logQuiet.allow("credgate/quota-off", q.At); ok {
			log.Printf("credgate quota: the core reports quota readings but CCQUOTA_FLEET_HUB_QUOTA is not core here — readings filed, no pool_relogin raised")
		}
		return
	}
	r := HubQuotaRead{Provider: q.Provider, Account: q.Account, AccountUUID: q.AccountUUID, CredentialID: q.CredentialID,
		Owner: q.Owner, At: q.At, OK: q.OK, Error: q.Error}
	h.record(r)
	s.hubQuotaOutcome(r, r.At)
}

// fileCoreReading is the reading in the hub's tables: under the credential
// identity as the core filed it, and the account view's copy.
func (s *Server) fileCoreReading(q credgate.QuotaReadEvent) error {
	switch {
	case q.Limits != nil:
		snap := *q.Limits
		snap.AccountUUID, snap.EndpointID = q.CredentialID, HubQuotaEndpoint
		if snap.Source == "" {
			snap.Source = credgate.ReadingByCore
		}
		if err := s.Store.InsertLimits(&snap); err != nil {
			return err
		}
		if q.AccountUUID == "" {
			return nil
		}
		if err := s.hubQuotaEnsureAccount(q.AccountUUID, model.SourceClaude, q.Account); err != nil {
			return err
		}
		// the account view's copy, as the hub's own reader files it
		snap.AccountUUID, snap.Source = q.AccountUUID, ""
		return s.Store.InsertLimits(&snap)
	case q.Quota != nil:
		qs := *q.Quota
		qs.AccountUUID, qs.Source, qs.EndpointID, qs.ProfileID = q.CredentialID, model.SourceCodex, HubQuotaEndpoint, credgate.QuotaProfile
		if err := s.Store.InsertQuota(qs); err != nil {
			return err
		}
		if q.AccountUUID == "" {
			return nil
		}
		if err := s.hubQuotaEnsureAccount(q.AccountUUID, model.SourceCodex, q.Account); err != nil {
			return err
		}
		qs.AccountUUID = q.AccountUUID
		return s.Store.InsertQuota(qs)
	}
	return nil
}

// coreReadingCopy: with a remote core a node's pool reading went to the
// core's tables only (FileLimits / FileQuota cross the wire); the hub's pages
// read their own, so the same row is filed here too, under the credential
// identity. Embedded the core's tables are the hub's: nothing to copy.
func (s *Server) coreReadingCopy(snap *model.LimitsSnapshot, q *model.QuotaSnapshot) error {
	if s.CredRemote == nil {
		return nil
	}
	if snap != nil {
		row := *snap
		row.Source = credgate.ReadingByHub
		return s.Store.InsertLimits(&row)
	}
	if q != nil {
		return s.Store.InsertQuota(*q)
	}
	return nil
}
