package api

import (
	"crypto/ed25519"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"net/http"
	"strconv"
	"strings"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// RetirePreviousNodePath is where a machine that has just joined a hub again
// retires ITS OWN earlier root endpoint there (REPORT-3 F1; BREAK-IT
// hub-return-own-twin). A machine that comes back to a hub it was on before —
// a hub switch rolled back, A → B → A — joins as a new root endpoint while its
// earlier one is still live under the same name, so every door that vouches
// for the machine (machineVouch: LoginTokenNodePath, AdminTokenNodePath)
// answers 409 root_twin and every login stays behind until an operator
// retires the old one by hand.
//
// What proves the old endpoint is this machine's own: the machine still holds
// the private key that endpoint registered. A key id is unique across the hub,
// so rejoining makes the machine set its key aside (409 key_taken →
// <state>/machine.key.old-<unix>, kept the newest 2) and register a new one;
// the set-aside key is the proof. Each proof is the old key's signature over
//
//	fleet-retire-previous-v1 · <asker endpoint id> · <old key id> · <ts> · <nonce>
//
// — bound to the NEW endpoint (a proof captured on the wire retires nothing
// for anyone else; the asker's endpoint fixes the machine name), good within
// ±NodeSigSkew and ONCE
// (its nonce is spent under the old key, as a FleetSig's is).
//
// A stolen old key is the attack this door must not serve: whoever holds it
// (and a code of their own) could otherwise retire the real machine. So the
// asker is held to what the vouch door asks of a machine — FleetSig-signed by
// its own registered key, the machine's own program, joined with a trusted
// code (or trusted by the operator), on a machine the hub trusts, never a pod —
// and the endpoint it retires must be one nobody is using:
//   - a live root endpoint under the SAME machine name (any road but a
//     device's), enrolled BEFORE the asker;
//   - not connected now, and not heard from for RetirePreviousQuiet — a
//     machine that is up and talking to this hub is never retired by a key;
//   - whose registered key is the one the proof is signed with.
//
// Anything else is the operator's (/nodes), exactly as before. Every retire is
// one fleet_audit line (node_retire_previous) under the asker, and every
// proof that verified but was refused is one too — a stolen key tried shows up.
const RetirePreviousNodePath = "/v1/node/retire-previous"

const retirePreviousLine = "fleet-retire-previous-v1"

// RetirePreviousQuiet: how long an endpoint must have been silent before a
// key retires it; RetirePreviousMaxProofs bounds one request. Variables so a
// test can reach them.
var (
	RetirePreviousQuiet     = 2 * time.Minute
	RetirePreviousMaxProofs = 4
)

// RetirePreviousMessage is what one proof signs.
func RetirePreviousMessage(askerID, keyID, ts, nonce string) []byte {
	return []byte(strings.Join([]string{retirePreviousLine, askerID, keyID, ts, nonce}, "\n"))
}

// RetirePreviousProof is one set-aside key's signature.
type RetirePreviousProof struct {
	KeyID string `json:"key_id"`
	TS    string `json:"ts"`
	Nonce string `json:"nonce"`
	Sig   string `json:"sig"`
}

// RetirePreviousResult is one proof's outcome.
type RetirePreviousResult struct {
	KeyID      string `json:"key_id"`
	EndpointID string `json:"endpoint_id,omitempty"`
	Retired    bool   `json:"retired"`
	Why        string `json:"why,omitempty"`
}

// RetirePreviousResponse answers RetirePreviousNodePath.
type RetirePreviousResponse struct {
	Machine string                 `json:"machine"`
	Results []RetirePreviousResult `json:"results"`
	// Twins left: live root endpoints under this name still standing after
	// this request — 0 = the vouch doors answer again.
	Twins int `json:"twins"`
}

func (s *Server) handleNodeRetirePrevious(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		w.Header().Set("Allow", "POST")
		httpError(w, http.StatusMethodNotAllowed, "POST")
		return
	}
	w.Header().Set("Cache-Control", "no-store")
	if _, signed := parseNodeSig(r.Header.Get("Authorization")); !signed {
		httpError(w, http.StatusUnauthorized, "sign this request with the machine's key (FleetSig, <state>/machine.key) — its bare token is not enough here")
		return
	}
	ep, _, ok := s.nodeEndpointOr(w, r, "the machine's node key is required", "unrecognised node key")
	if !ok {
		return
	}
	self := s.nodeSelf(ep)
	if !self.Machine {
		httpError(w, http.StatusForbidden, "only the machine's own node program retires its earlier endpoint")
		return
	}
	if s.podEndpoint(ep.ID) {
		httpError(w, http.StatusForbidden, "a person's pod retires nothing")
		return
	}
	host := self.EnrolledHost
	if host == "" {
		httpError(w, http.StatusConflict, "this machine has not said its name yet — wait for its first heartbeat")
		return
	}
	et, err := s.Store.EndpointTrustOf(ep.ID)
	if err != nil {
		httpError(w, http.StatusInternalServerError, err.Error())
		return
	}
	if et.Trust != TrustTrusted || (et.Source != store.TrustSourceJoinCode && et.Source != store.TrustSourceOperator) {
		httpError(w, http.StatusForbidden, "this endpoint did not join with a trusted code (nor did the operator trust it) — it retires nothing")
		return
	}
	now := s.joinNow()
	settings, err := s.trustSettings(now)
	if err != nil {
		httpError(w, http.StatusInternalServerError, err.Error())
		return
	}
	if !s.machineTrusted(host, settings) {
		httpError(w, http.StatusForbidden, firstLabel(host)+" is not a trusted machine on this hub — the operator retires its endpoints (/nodes)")
		return
	}
	var req struct {
		EndpointID string                `json:"endpoint_id"`
		Proofs     []RetirePreviousProof `json:"proofs"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 8<<10)).Decode(&req); err != nil {
		httpError(w, http.StatusBadRequest, "the body must be one JSON object")
		return
	}
	if req.EndpointID != ep.ID {
		httpError(w, http.StatusBadRequest, "endpoint_id must be the asking endpoint's own (GET /v1/node/self)")
		return
	}
	if len(req.Proofs) == 0 || len(req.Proofs) > RetirePreviousMaxProofs {
		httpError(w, http.StatusBadRequest, fmt.Sprintf("1 to %d proofs", RetirePreviousMaxProofs))
		return
	}
	twins, err := s.Store.MachineProgramsEnrolledAs(ep.ID, host)
	if err != nil {
		httpError(w, http.StatusInternalServerError, err.Error())
		return
	}
	isTwin := map[string]bool{}
	for _, id := range twins {
		isTwin[id] = true
	}
	actor := "node:root@" + firstLabel(host)
	out := RetirePreviousResponse{Machine: firstLabel(host)}
	retired := 0
	for _, p := range req.Proofs {
		res := s.retirePreviousOne(ep, host, p, isTwin, actor, now)
		if res.Retired {
			retired++
			delete(isTwin, res.EndpointID)
		}
		out.Results = append(out.Results, res)
	}
	out.Twins = len(isTwin)
	code := http.StatusOK
	if retired == 0 {
		code = http.StatusConflict
	}
	writeJSON(w, code, out)
}

// retirePreviousOne checks one proof and, when every rule holds, retires the
// endpoint its key is registered to.
func (s *Server) retirePreviousOne(ep *store.Endpoint, host string, p RetirePreviousProof, isTwin map[string]bool, actor string, now time.Time) RetirePreviousResult {
	res := RetirePreviousResult{KeyID: p.KeyID}
	sec, err := strconv.ParseInt(p.TS, 10, 64)
	if err != nil {
		res.Why = "ts must be unix seconds"
		return res
	}
	if d := now.Sub(time.Unix(sec, 0)); d > NodeSigSkew || d < -NodeSigSkew {
		res.Why = "ts is outside ±2 minutes of the hub's clock"
		return res
	}
	if !nodeSigNonceRE.MatchString(p.Nonce) {
		res.Why = "nonce must be 16-64 of [A-Za-z0-9_-]"
		return res
	}
	k, err := s.Store.NodeKeyByID(p.KeyID)
	if err != nil {
		res.Why = "no live endpoint holds this key here"
		return res
	}
	pub, err := base64.StdEncoding.DecodeString(k.PublicKey)
	if err != nil || len(pub) != ed25519.PublicKeySize {
		res.Why = "no live endpoint holds this key here"
		return res
	}
	raw, err := base64.RawURLEncoding.DecodeString(strings.TrimRight(p.Sig, "="))
	if err != nil || !ed25519.Verify(pub, RetirePreviousMessage(ep.ID, p.KeyID, p.TS, p.Nonce), raw) {
		res.Why = "bad signature"
		return res
	}
	fresh, err := s.Store.SpendSigNonce(p.KeyID, p.Nonce, now, NodeSigNonceKeep)
	if err != nil {
		res.Why = err.Error()
		return res
	}
	if !fresh {
		res.Why = "nonce already used (a replayed proof)"
		return res
	}
	// The signature is good from here on: whatever refuses it is audited.
	res.EndpointID = k.EndpointID
	refuse := func(why string) RetirePreviousResult {
		res.Why = why
		what := fmt.Sprintf("REFUSED %s (key %s) — %s", k.EndpointID, p.KeyID, why)
		if err := s.Store.FleetAudit(actor, "node_retire_previous", "endpoint:"+k.EndpointID, what, "", now); err != nil {
			res.Why += "; audit: " + err.Error()
		}
		return res
	}
	if k.EndpointID == ep.ID {
		return refuse("that key is the asker's own")
	}
	if !isTwin[k.EndpointID] {
		return refuse("its endpoint is no live root endpoint enrolled as " + firstLabel(host))
	}
	old, err := s.Store.LiveEndpoint(k.EndpointID)
	if err != nil {
		return refuse("its endpoint is not live")
	}
	if !old.EnrolledAt.Before(ep.EnrolledAt) {
		return refuse("its endpoint enrolled after the asker — only an EARLIER one is retired")
	}
	if c := s.nodes.get(old.ID); c != nil {
		return refuse("its endpoint is connected to this hub now — a machine in use is retired only by the operator")
	}
	if n := s.nodeRow(old.ID); n != nil && n.LastHeartbeat != nil && now.Sub(*n.LastHeartbeat) < RetirePreviousQuiet {
		return refuse(fmt.Sprintf("its endpoint was heard from %s ago — retired by a key only after %s of silence",
			now.Sub(*n.LastHeartbeat).Round(time.Second), RetirePreviousQuiet))
	}
	reason := fmt.Sprintf("its own earlier endpoint, proved by key %s, retired by %s", p.KeyID, ep.ID)
	if _, err := s.retireNode(old, actor, reason, now); err != nil {
		return refuse("retire: " + err.Error())
	}
	what := fmt.Sprintf("RETIRED %s · %s's earlier root endpoint, proved by key %s it set aside, for %s",
		old.ID, firstLabel(host), p.KeyID, ep.ID)
	_ = s.Store.FleetAudit(actor, "node_retire_previous", "endpoint:"+old.ID, what, "", now)
	res.Retired, res.Why = true, ""
	return res
}
