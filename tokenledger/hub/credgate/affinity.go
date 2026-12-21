package credgate

import (
	"encoding/json"
	"errors"
	"log"
	"strings"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate/corestore"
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

// AffinityBind finds the account a Codex request must go out on. It refuses
// only on a conflict — references that name two accounts, an ambiguous or
// expired one, a source no longer authorized or available — never because the
// proxy cannot read the whole request. A request part the classifier does not
// know, or a reference nobody recorded, came from this conversation: its
// recorded references pin the conversation to one account, so that account
// takes it. Six sessions were bricked by the old "unknown = refuse" before
// each new Codex shape was listed (#5358 #5359 #5450 #5621 #5993 #6036).
// Each such fallback is a codex_shape_gap audit row (and fleet alert), so
// the classifier still catches up — the session just no longer waits for it.
func (e embedded) AffinityBind(worker, principal, endpoint string, route credproxy.CodexRoute, now time.Time) (SessionBind, CodexAffinity, error) {
	fail := func(why string) (SessionBind, CodexAffinity, error) {
		log.Printf("credproxy affinity: worker_id=%s reason=%s references=%d gaps=%s", worker, why, len(route.References), strings.Join(route.Gaps, ","))
		return SessionBind{}, CodexAffinity{}, errors.New(why)
	}
	unrecorded := 0
	gap := func(decision string) {
		if !route.Unknown && unrecorded == 0 {
			return
		}
		gaps := route.Gaps
		if route.Unknown && len(gaps) == 0 {
			gaps = []string{"unknown"} // an older proxy: it does not say where
		}
		b, _ := json.Marshal(CodexShapeGap{Decision: decision, Gaps: gaps, References: len(route.References), Unrecorded: unrecorded})
		log.Printf("credproxy shape_gap: worker_id=%s %s", worker, b)
		e.d.Hub.AuditWorker("credproxy", worker, "", AuditCodexShapeGap, "", string(b), now)
	}
	if len(route.References) == 0 {
		if !route.Unknown {
			b, err := e.Bind(worker, principal, endpoint, Codex, now, true)
			return b, CodexAffinity{}, err
		}
		// Nothing pins it and nothing may move it: the one account the
		// worker's records name; with no records yet, the session's binding as
		// it stands (no request boundary, so no reselection). A worker whose
		// records name two accounts is a conflict: what the unreadable part
		// carries could be from either.
		origin, err := e.d.Store.CodexWorkerOrigin(worker, now)
		if err == nil {
			return e.affinityBound(worker, principal, endpoint, origin, now, func() { gap("worker_origin") }, fail)
		}
		if !errors.Is(err, corestore.ErrUnknownReference) {
			return fail("unknown_request_shape")
		}
		b, err := e.Bind(worker, principal, endpoint, Codex, now)
		if err == nil {
			gap("session_binding")
		}
		return b, CodexAffinity{}, err
	}
	if !credproxy.ValidCodexReferences(route.References) {
		return fail("unknown_reference")
	}
	affinity, recorded, err := e.d.Store.CodexAffinityRecorded(worker, route.References, now)
	if err != nil {
		return fail(err.Error()) // expired, ambiguous, mixed: a real conflict
	}
	unrecorded = len(uniqueRefs(route.References)) - recorded
	decision := "source_account"
	if recorded == 0 {
		// None recorded: only a worker whose every record names one account
		// can stand for them; otherwise there is no telling where they are from.
		origin, err := e.d.Store.CodexWorkerOrigin(worker, now)
		if err != nil {
			return fail(corestore.ErrUnknownReference.Error())
		}
		affinity, decision = origin, "worker_origin"
	}
	return e.affinityBound(worker, principal, endpoint, affinity, now, func() { gap(decision) }, fail)
}

// affinityBound leases the account affinity names (it must be authorized and
// available), noting the gap once it is settled.
func (e embedded) affinityBound(worker, principal, endpoint string, affinity CodexAffinity, now time.Time, noted func(),
	fail func(string) (SessionBind, CodexAffinity, error)) (SessionBind, CodexAffinity, error) {
	ch, err := e.AffinityChoice(principal, endpoint, affinity, now, true)
	if err != nil {
		return fail(err.Error())
	}
	noted()
	log.Printf("credproxy affinity: worker_id=%s reason=source_account", worker)
	// This lease does not mutate sticky state, including an operator's newer
	// binding. An in-flight response's own account remains authoritative.
	return SessionBind{WorkerID: worker, Provider: Codex, Owner: ch.PrincipalID, Account: ch.Account}, affinity, nil
}

// AuditCodexShapeGap is the fleet audit action of a Codex request the
// classifier could not read whole (or that carried unrecorded references)
// and that went out on its conversation's account anyway.
const AuditCodexShapeGap = "codex_shape_gap"

// CodexShapeGap is a codex_shape_gap audit row's detail: field paths, counts
// and the decision — never a value from the request.
type CodexShapeGap struct {
	Decision   string   `json:"decision"`
	Gaps       []string `json:"gaps,omitempty"`
	References int      `json:"references"`
	Unrecorded int      `json:"unrecorded,omitempty"`
}

func uniqueRefs(refs []string) map[string]bool {
	m := make(map[string]bool, len(refs))
	for _, r := range refs {
		m[r] = true
	}
	return m
}
