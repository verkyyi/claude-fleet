package credgate

import (
	"errors"
	"log"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/shared/credproxy"
)

// Codex continuation affinity, moved as is from hub/api
// (fleet_credproxy_affinity.go) in P1 ③a.

// AffinityChoice is the account a continuation source names, if the
// session may still use it. route: the source is about to carry a request, so
// it must also be available (refreshing, under its limit). A RECORD of a
// response that already went out on the account passes route=false: its
// provenance is a fact, and refusing to write it down only breaks the next
// turn — the selection that sent it never asked for refresh health, so a
// cached access token behind a failed background refresh served the request
// and the record was refused (502 affinity_record_unavailable).
func (e embedded) AffinityChoice(principal, endpoint string, affinity CodexAffinity, now time.Time, route bool) (Credential, error) {
	choices, err := e.Sources(principal, endpoint, Codex)
	if err != nil {
		return Credential{}, err
	}
	for _, ch := range choices {
		if ch.PrincipalID == affinity.Owner && e.CredentialID(ch) == affinity.CredentialID {
			if route && (ch.RefreshError != "" || e.AtLimit(ch, now) != "") {
				return ch, errors.New("source_account_unavailable")
			}
			return ch, nil
		}
	}
	return Credential{}, errors.New("source_account_not_authorized")
}

func (e embedded) AffinityBind(worker, principal, endpoint string, route credproxy.CodexRoute, now time.Time) (SessionBind, CodexAffinity, error) {
	fail := func(why string) (SessionBind, CodexAffinity, error) {
		log.Printf("credproxy affinity: worker_id=%s reason=%s references=%d", worker, why, len(route.References))
		return SessionBind{}, CodexAffinity{}, errors.New(why)
	}
	if route.Unknown || (route.Independent && len(route.References) > 0) {
		return fail("unknown_request_shape")
	}
	if route.Independent {
		b, err := e.Bind(worker, principal, endpoint, Codex, now, true)
		return b, CodexAffinity{}, err
	}
	if !credproxy.ValidCodexReferences(route.References) {
		return fail("unknown_reference")
	}
	affinity, err := e.d.Store.CodexAffinityFor(worker, route.References, now)
	if err != nil {
		return fail(err.Error())
	}
	ch, err := e.AffinityChoice(principal, endpoint, affinity, now, true)
	if err != nil {
		return fail(err.Error())
	}
	log.Printf("credproxy affinity: worker_id=%s reason=source_account references=%d", worker, len(route.References))
	// This lease does not mutate sticky state, including an operator's newer
	// binding. An in-flight response's own account remains authoritative.
	return SessionBind{WorkerID: worker, Provider: Codex, Owner: ch.PrincipalID, Account: ch.Account}, affinity, nil
}
