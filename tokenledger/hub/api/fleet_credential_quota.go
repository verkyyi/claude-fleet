package api

import (
	"context"
	"errors"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/model"
)

// credentialLimits is the shared reader for UI, overview and selection. The
// snapshot tables' historical account_uuid column holds an internal subject;
// no account row is invented and the wire's account_uuid stays the real UUID.
func (s *Server) credentialLimits(c store.Credential) (*LimitsView, error) {
	v := &LimitsView{Source: c.Provider, Reason: "No quota reading yet", ReadStatus: "unknown"}
	if !s.cred().On() {
		return v, nil
	}
	if c.Provider == credgate.DeepSeek {
		// an API key (task J7BN): no subscription windows to read
		v.Reason = "An API key has no quota windows"
		return v, nil
	}
	id := s.cred().CredentialID(c)
	if id == "" {
		return v, nil
	}
	var err error
	if c.Provider == credgate.Codex {
		v, err = s.codexLimitsFor(id)
	} else {
		v, err = s.LimitsFor(id)
	}
	if err != nil {
		return nil, err
	}
	v.AccountUUID = s.cred().AccountUUID(c)
	v.Source, v.ReadStatus = c.Provider, "unknown"
	if v.Available {
		v.ReadStatus = "ok"
	}
	r, err := s.credStore().CredentialQuotaRead(id)
	if err != nil {
		return nil, err
	}
	if r != nil {
		v.ReadAttemptAt = &r.At
		if r.Error != "" {
			v.ReadStatus, v.ReadNote = "failed", r.Error
		}
	}
	if v.ObservedAt != nil {
		fresh := DefaultHubQuotaInterval * 2
		if s.HubQuota != nil {
			fresh = s.HubQuota.Fresh()
		}
		if time.Since(*v.ObservedAt) > fresh && v.ReadStatus == "ok" {
			v.ReadStatus = "stale"
		}
	}
	return v, nil
}

func (s *Server) credentialSnapshot(c store.Credential) *model.LimitsSnapshot {
	v, err := s.credentialLimits(c)
	if err != nil || !v.Available {
		return nil
	}
	snap := &model.LimitsSnapshot{}
	if v.ObservedAt != nil {
		snap.ObservedAt = *v.ObservedAt
	}
	if v.FiveHour != nil {
		snap.FiveHour = model.Window{Utilization: v.FiveHour.Utilization, ResetsAt: v.FiveHour.ResetsAt}
	}
	if v.SevenDay != nil {
		snap.SevenDay = model.Window{Utilization: v.SevenDay.Utilization, ResetsAt: v.SevenDay.ResetsAt}
	}
	for _, w := range v.Windows {
		if w.Minutes == 300 {
			snap.FiveHour = model.Window{Utilization: w.Utilization, ResetsAt: w.ResetsAt}
		}
		if w.Minutes == 10080 {
			snap.SevenDay = model.Window{Utilization: w.Utilization, ResetsAt: w.ResetsAt}
		}
	}
	if v.Blocked {
		snap.FiveHour.Utilization = 100
	}
	return snap
}

// dedupCredentials runs after authorization/pausing: an allowed alias must not
// disappear just because another name for the same token was denied.
func (s *Server) dedupCredentials(rows []store.Credential) []store.Credential {
	if !s.cred().On() {
		return rows
	}
	seen := map[string]bool{}
	out := make([]store.Credential, 0, len(rows))
	for _, c := range rows {
		id := s.cred().CredentialID(c)
		if id != "" && seen[id] {
			continue
		}
		seen[id] = true
		out = append(out, c)
	}
	return out
}

// A lease can race an operator replacing a label. Do not attach the new
// identity to the old token; ask the proxy to resolve again instead.
func (s *Server) leaseIdentified(ctx context.Context, owner, provider, account string) (credgate.Access, string, error) {
	before, err := s.credStore().Credential(owner, provider, account)
	if err != nil {
		return credgate.Access{}, "", err
	}
	if before == nil {
		return credgate.Access{}, "", store.ErrNoCredential
	}
	id := s.cred().CredentialID(*before)
	acc, err := s.cred().Lease(ctx, owner, provider, account)
	if err != nil {
		return acc, "", err
	}
	after, err := s.credStore().Credential(owner, provider, account)
	if err != nil {
		return credgate.Access{}, "", err
	}
	if after == nil || id != s.cred().CredentialID(*after) {
		return credgate.Access{}, "", errors.New("credential changed while leasing; retry")
	}
	return acc, id, nil
}
