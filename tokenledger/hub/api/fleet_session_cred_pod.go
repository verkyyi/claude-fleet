package api

import (
	"errors"
	"fmt"
	"log"
	"net/http"
	"strings"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/fleetid"
)

// A pass for an agent started OUTSIDE any session, on a person's own pod.
//
// A session pass (fleet_session_cred.go) is for a session: the node vouches
// for it with that session's own worker assertion. A person who types plain
// `codex` in their own pod's shell — or runs `codex exec …` from a script —
// has no session behind it, so Codex fell to OpenAI's «Sign in with ChatGPT»
// screen. The pod's `codex` (bin/pod-agent/codex → bin/fleet-codex-bare.sh)
// asks here instead, with the pod's node token alone:
//
//	POST /v1/fleet/session-cred/pod   {providers?, ttl_seconds?, kind?}
//
// and gets the same pass a session would (fcp-h1 / fcp-h2, the same row in
// fleet_session_creds, renewed by the pod's proxy, revoked at the run's end,
// metered to the person at the central proxy) — only when every one of these
// holds, each refusal one sentence and one audit row:
//
//   - fleet.pod_bare_pass is on (the default): the operator's switch;
//   - the machine is a person's own pod (u-<nonce>) — never a shared machine,
//     never the shared cluster worker fleet-linux-*;
//   - the login is an ACTIVE account of a person there (principalOnNode: no
//     in-flight create / reset answer — nothing is opening here);
//   - fleet_cluster_pods holds that pod, standing, for exactly that person;
//   - the pod runs the providers asked (fleet.cred_pod_providers), and they
//     are agents a person starts by hand: Codex only — Claude is refused on
//     these pods as everywhere else.
//
// The pass's worker is the pod's own: <client fleet UUID>/<a UUID derived
// from the node token>, so the central proxy keeps ONE account binding per pod
// login for these runs, apart from every session's.
const (
	// PodBarePassKey turns the route on or off.
	PodBarePassKey = "fleet.pod_bare_pass"
	// podBareWorkerKey is the worker_key the pass's row and audit carry.
	podBareWorkerKey = "pod-bare"

	podBareOff       = "pod_bare_off"
	podBareNotPod    = "not_own_pod"
	podBareNotHeld   = "pod_not_held"
	podBareNoAgent   = "not_bare_agent"
	podBareAuditWhat = "session_cred"
)

// podBareProviders are the agents a person may start by hand on their pod.
var podBareProviders = []string{credgate.Codex}

// podBareWorkerID is the worker a pod's bare runs are filed under: a valid
// worker_id (fleetid.ParseWorkerID) only the holder of the node's token names.
func podBareWorkerID(tokHash string) string {
	return fleetid.WorkerID(fleetid.ClientFleetID(tokHash), fleetid.ClientFleetID("pod-bare:"+tokHash))
}

// issuePodBarePass is POST /v1/fleet/session-cred/pod (see above).
func (s *Server) issuePodBarePass(w http.ResponseWriter, r *http.Request, ep *store.Endpoint, tokHash string) {
	now := time.Now()
	host, user := s.nodeIdentity(ep)
	actor := "node:" + user + "@" + host
	wid := podBareWorkerID(tokHash)
	fleetID := fleetid.ClientFleetID(tokHash)
	audit := func(outcome string) {
		if err := s.Store.FleetAuditWorker(actor, wid, podBareWorkerKey, podBareAuditWhat, fleetID, outcome, "", now); err != nil {
			log.Printf("fleet audit: %v", err)
		}
	}
	refuse := func(code int, reason, msg string) {
		audit("refused:" + reason)
		sessionCredRefuse(w, code, reason, msg)
	}
	if !s.settingOn(PodBarePassKey) {
		refuse(http.StatusForbidden, podBareOff, "an agent started outside a session gets no pass here: "+PodBarePassKey+" is off on this hub")
		return
	}
	if !isUserPodName(host) {
		refuse(http.StatusForbidden, podBareNotPod, "machine "+host+" is not a person's own pod: an agent started outside a session gets a pass only there")
		return
	}
	var req sessionCredIssueRequest
	if err := readOptionalJSON(r, &req); err != nil {
		sessionCredRefuse(w, http.StatusBadRequest, "invalid_argument", "body: "+err.Error())
		return
	}
	providers := podBareProviders
	if len(req.Providers) > 0 {
		providers = nil
		for _, p := range req.Providers {
			if !hasString(podBareProviders, p) {
				refuse(http.StatusForbidden, podBareNoAgent, p+" is not an agent a person starts by hand on their pod (only "+strings.Join(podBareProviders, ", ")+")")
				return
			}
			if !hasString(providers, p) {
				providers = append(providers, p)
			}
		}
	}
	ttl := SessionCredTTL
	if req.TTLSeconds != 0 {
		ttl = time.Duration(req.TTLSeconds) * time.Second
		if ttl < sessionCredMinTTL || ttl > SessionCredTTL {
			sessionCredRefuse(w, http.StatusBadRequest, "invalid_argument",
				fmt.Sprintf("ttl_seconds must be %d…%d", int(sessionCredMinTTL.Seconds()), int(SessionCredTTL.Seconds())))
			return
		}
	}
	// the login's person: an active account only (no in-flight op's answer)
	principal, err := s.principalOnNode(ep.ID, host, user)
	if errors.Is(err, store.ErrNoPrincipal) {
		refuse(http.StatusForbidden, LeaseNoPrincipal, "no active fleet account is "+user+" on "+host)
		return
	}
	if err != nil {
		credInternal(w, err)
		return
	}
	// the pod itself: standing, and held by exactly that person
	pod, err := s.Store.ClusterPodOf(firstLabel(host))
	if errors.Is(err, store.ErrNoClusterPod) {
		refuse(http.StatusForbidden, podBareNotHeld, "the hub made no pod "+host)
		return
	}
	if err != nil {
		credInternal(w, err)
		return
	}
	if !pod.Held() || pod.PrincipalID != principal {
		refuse(http.StatusForbidden, podBareNotHeld, "pod "+host+" is not standing for "+principal)
		return
	}
	providers, ok := s.sessionCredPodProviders(w, host, providers, true, audit)
	if !ok {
		return
	}
	claims, tok, err := s.cred().MintPass(credgate.Claims{Sub: principal, WorkerID: wid, WorkerKey: podBareWorkerKey,
		FleetID: fleetID, Machine: host, OSUser: user, Endpoint: ep.ID},
		credgate.MintRequest{Providers: providers, TTL: ttl, Kind: req.Kind}, now)
	var refusal *credgate.Refusal
	if errors.As(err, &refusal) {
		audit("refused:" + refusal.Code)
	}
	if err != nil {
		credRefuse(w, err)
		return
	}
	audit("issued " + claims.ID + " to " + principal + " (" + strings.Join(providers, ",") + ", outside a session) until " +
		time.Unix(claims.Exp, 0).UTC().Format(time.RFC3339))
	writeJSON(w, http.StatusOK, sessionCredAnswer(tok, claims))
}
