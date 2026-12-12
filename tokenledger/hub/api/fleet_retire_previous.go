package api

import (
	"crypto/ed25519"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net/http"
	"sort"
	"strconv"
	"strings"
	"sync"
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
//	fleet-retire-previous-v1 · <hub> · <asker endpoint id> · <old key id> · <ts> · <nonce>
//
// — bound to THIS hub (an address it is configured under: CCQUOTA_FLEET_PUBLIC_URL
// or a CCQUOTA_PUBLIC_HOSTS origin, never what a request's Host says; the
// machine signs only the hub its machine.env names) and the NEW endpoint (a proof captured on the wire retires nothing for anyone
// else or on any other hub; the asker's endpoint fixes the machine name), good within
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
// The machine never asks on its own: a clone or a moved copy of a machine holds
// the same name AND the same key, so only the operator can say "THAT one is
// this machine's past" — by its id: `fleet node install
// --retire-previous=<endpoint id>` (repeatable; follow-hub's flag). The ids
// travel in the request (retire) and a proof whose key belongs to any other
// endpoint is refused. Without the flag the 409 root_twin names the twins (id ·
// enrolled · last heard) and stops, exactly as before. The hub must know its
// own address (CCQUOTA_FLEET_PUBLIC_URL — a proof names it, see below) and
// have been up for RetirePreviousQuiet (a hub that just started has heard
// nobody yet, so "silent" means nothing). The quiet check and the retire are one
// store transaction (RetireEndpointIfQuiet). Anything else is the operator's
// (/nodes). Every proof is one fleet_audit line (node_retire_previous) under
// the asker — retired, refused, or rejected before its signature was checked —
// and an asker gets RetirePreviousRate requests a RetirePreviousWindow.
const RetirePreviousNodePath = "/v1/node/retire-previous"

const retirePreviousLine = "fleet-retire-previous-v1"

// RetirePreviousQuiet: how long an endpoint must have been silent before a
// key retires it; RetirePreviousMaxProofs bounds one request. Variables so a
// test can reach them.
var (
	RetirePreviousQuiet     = 2 * time.Minute
	RetirePreviousMaxProofs = 4
	RetirePreviousRate      = 6
	RetirePreviousWindow    = 10 * time.Minute
	// RetirePreviousBootAt is when this hub process started: before
	// RetirePreviousQuiet has passed since, nobody's silence is evidence.
	RetirePreviousBootAt = time.Now()
)

// retirePreviousHubs is every address this hub is configured under — what a
// proof may name. Empty when CCQUOTA_FLEET_PUBLIC_URL is unset: then the door
// is shut (a request's Host is the asker's word, not the hub's).
func (s *Server) retirePreviousHubs() []string {
	if strings.TrimSpace(s.FleetPublicURL) == "" {
		return nil
	}
	seen := map[string]bool{}
	var out []string
	add := func(u string) {
		u = strings.TrimRight(strings.TrimSpace(u), "/")
		if u != "" && !seen[u] {
			seen[u] = true
			out = append(out, u)
		}
	}
	add(s.FleetPublicURL)
	hosts := make([]string, 0, len(s.PublicHosts))
	for h := range s.PublicHosts {
		hosts = append(hosts, h)
	}
	sort.Strings(hosts)
	for _, h := range hosts {
		add(s.PublicHosts[h])
	}
	return out
}

// RetirePreviousMessage is what one proof signs.
func RetirePreviousMessage(hub, askerID, keyID, ts, nonce string) []byte {
	return []byte(strings.Join([]string{retirePreviousLine, hub, askerID, keyID, ts, nonce}, "\n"))
}

// retirePrevious serialises the door (the look and the retire of one twin are
// never interleaved with another request's) and holds each asker's recent
// requests for the rate.
var retirePrevious struct {
	sync.Mutex
	asks map[string][]time.Time
}

// retirePreviousAllow counts one request of asker at now; false past the rate.
func retirePreviousAllow(asker string, now time.Time) bool {
	retirePrevious.Lock()
	defer retirePrevious.Unlock()
	if retirePrevious.asks == nil {
		retirePrevious.asks = map[string][]time.Time{}
	}
	// every asker's expired asks go, and an asker with none left goes too
	for a, ts := range retirePrevious.asks {
		if a != asker && (len(ts) == 0 || now.Sub(ts[len(ts)-1]) >= RetirePreviousWindow) {
			delete(retirePrevious.asks, a)
		}
	}
	keep := retirePrevious.asks[asker][:0]
	for _, t := range retirePrevious.asks[asker] {
		if now.Sub(t) < RetirePreviousWindow {
			keep = append(keep, t)
		}
	}
	if len(keep) >= RetirePreviousRate {
		retirePrevious.asks[asker] = keep
		return false
	}
	retirePrevious.asks[asker] = append(keep, now)
	return true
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
	KeyID         string     `json:"key_id"`
	EndpointID    string     `json:"endpoint_id,omitempty"`
	EnrolledAt    *time.Time `json:"enrolled_at,omitempty"`
	LastHeartbeat *time.Time `json:"last_heartbeat,omitempty"`
	Retired       bool       `json:"retired"`
	Why           string     `json:"why,omitempty"`
}

// RetirePreviousResponse answers RetirePreviousNodePath.
type RetirePreviousResponse struct {
	Machine string                 `json:"machine"`
	Hubs    []string               `json:"hubs"`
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
	hubs := s.retirePreviousHubs()
	if len(hubs) == 0 {
		httpError(w, http.StatusConflict, "this hub does not know its own address (CCQUOTA_FLEET_PUBLIC_URL unset) — a proof cannot be bound to it; the operator retires the endpoint (/nodes)")
		return
	}
	if up := now.Sub(RetirePreviousBootAt); up < RetirePreviousQuiet {
		w.Header().Set("Retry-After", strconv.Itoa(int((RetirePreviousQuiet-up)/time.Second)+1))
		httpError(w, http.StatusServiceUnavailable, fmt.Sprintf("the hub restarted %s ago — it cannot tell an endpoint's silence yet; try again after %s",
			up.Round(time.Second), RetirePreviousQuiet))
		return
	}
	if !retirePreviousAllow(ep.ID, now) {
		httpError(w, http.StatusTooManyRequests, fmt.Sprintf("at most %d requests in %s — wait", RetirePreviousRate, RetirePreviousWindow))
		return
	}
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
		EndpointID string `json:"endpoint_id"`
		// Retire is the operator's list: the endpoint ids it named
		// (--retire-previous=<id>). Nothing else is retired.
		Retire []string              `json:"retire"`
		Proofs []RetirePreviousProof `json:"proofs"`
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
	named := map[string]bool{}
	for _, id := range req.Retire {
		if id = strings.TrimSpace(id); id != "" {
			named[id] = true
		}
	}
	if len(named) == 0 || len(named) > RetirePreviousMaxProofs {
		httpError(w, http.StatusBadRequest, fmt.Sprintf("retire must name 1 to %d endpoint ids — the operator's --retire-previous=<id>", RetirePreviousMaxProofs))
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
	out := RetirePreviousResponse{Machine: firstLabel(host), Hubs: hubs}
	retired := 0
	retirePrevious.Lock()
	defer retirePrevious.Unlock()
	for _, p := range req.Proofs {
		res := s.retirePreviousOne(ep, host, hubs, named, p, isTwin, actor, now)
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
// endpoint its key is registered to. Every outcome is one audit line.
func (s *Server) retirePreviousOne(ep *store.Endpoint, host string, hubs []string, named map[string]bool, p RetirePreviousProof, isTwin map[string]bool, actor string, now time.Time) RetirePreviousResult {
	res := RetirePreviousResult{KeyID: p.KeyID}
	audit := func(target, what string) {
		if err := s.Store.FleetAudit(actor, "node_retire_previous", target, what, "", now); err != nil {
			log.Printf("retire-previous %s: audit: %v", ep.ID, err)
			res.Why += "; audit: " + err.Error()
		}
	}
	// Before the signature is checked the key id is the asker's word: audited
	// under the asker, the id cut to what a key id can be.
	reject := func(why string) RetirePreviousResult {
		res.Why = why
		audit("endpoint:"+ep.ID, fmt.Sprintf("REJECTED key %q — %s", clip(p.KeyID, 80), why))
		return res
	}
	sec, err := strconv.ParseInt(p.TS, 10, 64)
	if err != nil {
		return reject("ts must be unix seconds")
	}
	if d := now.Sub(time.Unix(sec, 0)); d > NodeSigSkew || d < -NodeSigSkew {
		return reject("ts is outside ±2 minutes of the hub's clock")
	}
	if !nodeSigNonceRE.MatchString(p.Nonce) {
		return reject("nonce must be 16-64 of [A-Za-z0-9_-]")
	}
	k, err := s.Store.NodeKeyByID(p.KeyID)
	if err != nil {
		return reject("no live endpoint holds this key here")
	}
	pub, err := base64.StdEncoding.DecodeString(k.PublicKey)
	if err != nil || len(pub) != ed25519.PublicKeySize {
		return reject("no live endpoint holds this key here")
	}
	raw, err := base64.RawURLEncoding.DecodeString(strings.TrimRight(p.Sig, "="))
	verified := false
	for _, hub := range hubs {
		if err == nil && ed25519.Verify(pub, RetirePreviousMessage(hub, ep.ID, p.KeyID, p.TS, p.Nonce), raw) {
			verified = true
			break
		}
	}
	if !verified {
		return reject("bad signature (made for another hub, endpoint, key or time?)")
	}
	fresh, err := s.Store.SpendSigNonce(p.KeyID, p.Nonce, now, NodeSigNonceKeep)
	if err != nil {
		return reject(err.Error())
	}
	if !fresh {
		return reject("nonce already used (a replayed proof)")
	}
	// The signature is good from here on.
	res.EndpointID = k.EndpointID
	refuse := func(why string) RetirePreviousResult {
		res.Why = why
		audit("endpoint:"+k.EndpointID, fmt.Sprintf("REFUSED %s (key %s) — %s", k.EndpointID, p.KeyID, why))
		return res
	}
	if k.EndpointID == ep.ID {
		return refuse("that key is the asker's own")
	}
	if !named[k.EndpointID] {
		return refuse("its endpoint is not one the operator named (--retire-previous=<id>)")
	}
	if !isTwin[k.EndpointID] {
		return refuse("its endpoint is no live root endpoint enrolled as " + firstLabel(host))
	}
	old, err := s.Store.LiveEndpoint(k.EndpointID)
	if err != nil {
		return refuse("its endpoint is not live")
	}
	enrolled := old.EnrolledAt.UTC()
	res.EnrolledAt = &enrolled
	if n := s.nodeRow(old.ID); n != nil && n.LastHeartbeat != nil {
		hb := n.LastHeartbeat.UTC()
		res.LastHeartbeat = &hb
	}
	if !old.EnrolledAt.Before(ep.EnrolledAt) {
		return refuse("its endpoint enrolled after the asker — only an EARLIER one is retired")
	}
	if c := s.nodes.get(old.ID); c != nil {
		return refuse("its endpoint is connected to this hub now — a machine in use is retired only by the operator")
	}
	// The quiet look and the retire are one transaction: a hello or a
	// heartbeat that lands after the look above is seen there.
	reason := fmt.Sprintf("its own earlier endpoint, proved by key %s, retired by %s", p.KeyID, ep.ID)
	if _, err := s.retireNodeWith(old, actor, reason, now, func() (store.RetireResult, error) {
		return s.Store.RetireEndpointIfQuiet(old.ID, actor, reason, now, now.Add(-RetirePreviousQuiet))
	}); err != nil {
		var nq *store.NotQuietError
		if errors.As(err, &nq) {
			hb := nq.LastHeartbeat.UTC()
			res.LastHeartbeat = &hb
			return refuse(fmt.Sprintf("its endpoint was heard from %s ago — retired by a key only after %s of silence",
				now.Sub(nq.LastHeartbeat).Round(time.Second), RetirePreviousQuiet))
		}
		return refuse("retire: " + err.Error())
	}
	heard := "never heard from"
	if res.LastHeartbeat != nil {
		heard = "last heard " + res.LastHeartbeat.Format(time.RFC3339)
	}
	res.Retired, res.Why = true, ""
	audit("endpoint:"+old.ID, fmt.Sprintf("RETIRED %s · %s's earlier root endpoint (enrolled %s, %s), proved by key %s it set aside, for %s",
		old.ID, firstLabel(host), enrolled.Format(time.RFC3339), heard, p.KeyID, ep.ID))
	return res
}
