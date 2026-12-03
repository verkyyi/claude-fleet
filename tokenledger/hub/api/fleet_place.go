package api

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"log"
	"net/http"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/control"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/fleetid"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/hubwire"
)

// POST /v1/node/place — a node asks where a new session should run
// (claude-fleet#1425, EPIC #1419 C6).
//
// claude-fleet's dash-issue-session.sh calls it (through `ccquota place`)
// after it took the issue's lease and before it opens anything: the hub runs
// pickNode — the same placement worker_start(node=auto) uses — over the
// machines of the person this login belongs to. When the answer is the
// asking fleet, the node opens the session itself, as it always has; when it
// is another machine, the hub hands that machine's fleet the lease and sends
// it the start as a journalled worker_start. Caller identity stays in the
// authenticated principal and audit; no Parent relationship is transmitted.
//
// Authenticated by the node's own enrollment token, like /v1/node/lease, and
// only for a fleet that endpoint's heartbeats registered: one node cannot
// place work in another node's name. Who the caller is for placement and the
// grant: the person whose ACTIVE fleet account is this (machine, login); a
// login no person owns places among the logins of the same name — the
// operator's own accounts across machines.

// placeRequest is the node's question.
type placeRequest struct {
	ControlVersion int    `json:"control_version"`
	Repo           string `json:"repo"`
	// Kind is what opens: "" / "issue" (a worker on an issue — the lease's
	// holder asks) or "scratch" (claude-fleet#1541: a raw scratch session, which
	// has no issue and takes no lease; its scratch-<N> is minted by the machine
	// that opens it, so the asker names its FLEET, not a worker_id).
	Kind string `json:"kind"`
	// Issue and WorkerID are the asking fleet's worker (the lease's holder).
	Issue    int    `json:"issue"`
	WorkerID string `json:"worker_id"`
	// FleetID is the asking fleet, for a scratch.
	FleetID string `json:"fleet_id"`
	// Name is a scratch's name (optional): the window's label and its unsent
	// first draft, sanitized again by dash-raw-session.sh where it opens.
	Name string `json:"name"`
	// Node is "auto" (default) or one roster machine.
	Node string `json:"node"`
	// OriginWID is accepted and ignored for one version of old clients.
	OriginWID   string `json:"origin_wid"`
	Agent       string `json:"agent"`
	CodingAgent string `json:"coding_agent"`
	// Model is a DeepSeek model (task J7BN): "", deepseek or deepseek-pro.
	Model    string          `json:"model,omitempty"`
	Dispatch *dispatchChoice `json:"dispatch"`
	// Reap is when the session may be closed on its own (claude-fleet#1902).
	Reap string `json:"reap"`
	// AccountClass is the kind of subscription the session must run on
	// (claude-fleet#1540): "local" (the opening login's own), "pool" (the
	// hub's leased accounts) or "any" / absent (that fleet's ordinary pick).
	// It travels with a REMOTE start so the choice made on one machine holds
	// on the one that opens it.
	AccountClass string `json:"account_class"`
	Idem         string `json:"idempotency_key"`
	// Wait is how many seconds a REMOTE start is waited on for its outcome
	// (claude-fleet#1586): absent = placeWait, 0 = answer on acceptance.
	Wait *int `json:"wait"`
	// Tries is how many machines an auto send may be tried on
	// (claude-fleet#1610), at most placeTriesMax: the asker's patience is
	// tries × wait. Absent (an older ccquota) = 1 — the next machine is still
	// tried while that one wait has room left.
	Tries int `json:"tries"`
	// NotHere is the asking machine's own admission refusal (claude-fleet
	// T672): it cannot open the session itself — memory, load, its cap — so
	// it is out of this placement (declined, its reason the candidate's) and
	// held out of the hub's next ones for placeHoldTTL, until it asks again
	// without one. Empty = as before.
	NotHere string `json:"not_here"`
	// Body is a scratch's seed (the first turn's words), carried to the
	// machine that opens it — a seeded scratch travels like any other.
	Body string `json:"body"`
	// As is the agent file the session starts as (claude-fleet#3122); only a
	// file every machine has (shipped with the release) is sent elsewhere.
	As string `json:"as"`
	// LocalDispatch says the asker opens an accepted dispatch itself when the
	// hub picks it (claude-fleet T716): answered LOCAL as a plain start is,
	// not sent back to the same machine through its node (a second spawner
	// run, a one-second poll). Absent (an older ccquota) = the verified
	// operation, as before.
	LocalDispatch bool `json:"local_dispatch"`
}

// AfterPickHeader carries, on a placement's answer, the milliseconds the hub
// spent after it decided where (claude-fleet T672).
const AfterPickHeader = "X-Fleet-After-Pick-Ms"

// pickTimer stamps AfterPickHeader on the answer once a pick was made.
type pickTimer struct {
	http.ResponseWriter
	picked time.Time
}

func (t *pickTimer) WriteHeader(code int) {
	if !t.picked.IsZero() {
		t.Header().Set(AfterPickHeader, strconv.FormatInt(time.Since(t.picked).Milliseconds(), 10))
	}
	t.ResponseWriter.WriteHeader(code)
}

func (t *pickTimer) Write(b []byte) (int, error) {
	// an implicit 200 still carries the stamp
	if t.Header().Get(AfterPickHeader) == "" && !t.picked.IsZero() {
		t.Header().Set(AfterPickHeader, strconv.FormatInt(time.Since(t.picked).Milliseconds(), 10))
	}
	return t.ResponseWriter.Write(b)
}

// placeHoldTTL is how long an asker's own «not here» keeps it out of the
// hub's placements (claude-fleet T672): its next heartbeat says the same or
// better, and a request of its own without one lifts it at once.
var placeHoldTTL = 60 * time.Second

// placeHoldBook remembers the machines that just said they cannot take a
// new session (claude-fleet T672) — fleet id → reason and until when.
type placeHoldBook struct {
	mu sync.Mutex
	m  map[string]placeHold
}

type placeHold struct {
	why   string
	until time.Time
}

func (b *placeHoldBook) set(fleetID, why string, now time.Time) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if why == "" {
		delete(b.m, fleetID)
		return
	}
	if b.m == nil {
		b.m = map[string]placeHold{}
	}
	b.m[fleetID] = placeHold{why: why, until: now.Add(placeHoldTTL)}
}

func (b *placeHoldBook) held(fleetID string, now time.Time) string {
	b.mu.Lock()
	defer b.mu.Unlock()
	h, ok := b.m[fleetID]
	if !ok {
		return ""
	}
	if !now.Before(h.until) {
		delete(b.m, fleetID)
		return ""
	}
	return h.why
}

// excludedAskerFull is a candidate the asking machine itself said cannot
// take a new session (claude-fleet T672).
const excludedAskerFull = "本机准入不过："

// placeWait is how long a REMOTE start is waited on by default (60 s, the
// EPIC #1645 ruling — claude-fleet#1606), and placeWaitMax the most a node
// may ask for; placePoll is how often the target is asked in between.
// Variables so tests can move them.
var (
	placeWait    = 60 * time.Second
	placeWaitMax = 60 * time.Second
	placePoll    = time.Second
)

// placeOutcome is what became of a REMOTE start (claude-fleet#1586):
// done (a window opened), refused (the target's fleet said no, with the
// spawn's own exit code and refusal line), failed (it never ran — including
// a start that never reached the target, or one it journalled and never
// started within the wait, claude-fleet#1606), or unknown (still running
// when the wait ran out — never read as success). Every outcome but done
// hands the lease back to the asker, whose exit releases it. Exit
// is dash-issue-session.sh's: 0 opened · 1 infrastructure · 2 at capacity ·
// 3 claimed elsewhere.
type placeOutcome struct {
	State  string `json:"state"`
	Exit   *int   `json:"exit,omitempty"`
	Stderr string `json:"stderr1,omitempty"`
	Window string `json:"window,omitempty"`
	// WorkerID is the opened session's worker_id, when the node said it
	// (claude-fleet#1777: the client switches to it).
	WorkerID string `json:"worker_id,omitempty"`
	Node     string `json:"node"`
	// Timing is the node's half of the send's clock (claude-fleet#2238): its
	// operation result's `timing`, passed on as the node wrote it (epoch ms
	// t_accepted / t_window / …). Absent from an older node.
	Timing json.RawMessage `json:"timing,omitempty"`
	// WindowID / Key / Filed: a warm start's window, its key and `pending`
	// while its issue is still being filed (claude-fleet#2234), as the node
	// wrote them — the client switches to the window at once (#2236).
	WindowID string `json:"window_id,omitempty"`
	Key      string `json:"key,omitempty"`
	Filed    string `json:"filed,omitempty"`
}

func (s *Server) handleNodePlace(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		w.Header().Set("Allow", "POST")
		httpError(w, http.StatusMethodNotAllowed, "POST")
		return
	}
	// Its signature, else its token (claude-fleet#3710); the token hash keys
	// a session's assertion either way.
	// How long the answer took after the placement was decided (claude-fleet
	// T672): the asker's place_ms is its whole wait less this — the time to
	// the hub's word, without a remote start's own opening.
	pt := &pickTimer{ResponseWriter: w}
	w = pt
	ep, tokHash, ok := s.nodeEndpointOr(w, r, "missing bearer token", "unrecognised enrollment token")
	if !ok {
		return
	}
	var req placeRequest
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 16<<10)).Decode(&req); err != nil {
		httpError(w, http.StatusBadRequest, "the body must be one JSON object")
		return
	}
	failureResponse := &taskPlacementResponse{ResponseWriter: w}
	w = failureResponse
	defer func() { s.placementFailure(failureResponse, s.nodeTaskOwner(ep), req.Dispatch) }()
	if req.Idem == "" && req.CodingAgent != "" {
		req.Idem = "place-" + newOperationID()
	}
	if req.Dispatch != nil && req.Idem == "" {
		req.Idem = req.Dispatch.RequestID
	}
	d, derr := s.resolveStartDispatch(req.CodingAgent, req.Agent, dispatchRaw(req.Dispatch), req.Idem)
	if derr != nil {
		httpError(w, http.StatusBadRequest, errorObject(derr)["message"])
		return
	}
	if d != nil {
		req.Dispatch = d
		req.Agent = d.ResolvedAgent
	}
	if req.Node == "" {
		req.Node = "auto"
	}
	scratch := false
	switch req.Kind {
	case "", "issue":
	case "scratch":
		scratch = true
	default:
		httpError(w, http.StatusBadRequest, "kind must be issue or scratch")
		return
	}
	// A scratch that names no repo (claude-fleet T742): a no-repo session — an
	// EPIC driver, an orchestrator, a design page — placed like any other,
	// among every machine of this person's (pickNode with no repo filter), and
	// opened there with no_repo (dash-raw-session.sh --no-repo).
	noRepo := scratch && req.Repo == ""
	if !noRepo && !leaseRepoRE.MatchString(req.Repo) {
		httpError(w, http.StatusBadRequest, "repo must be owner/name")
		return
	}
	var fleetID, key string
	if scratch {
		// A scratch has no issue and no worker_id yet (claude-fleet#1541).
		if req.Issue != 0 || req.WorkerID != "" || !fleetid.IsUUID(req.FleetID) {
			httpError(w, http.StatusBadRequest, "a scratch start names fleet_id (the asking fleet's UUID) and no issue or worker_id")
			return
		}
		if _, err := checkScratchName(req.Name); err != nil {
			httpError(w, http.StatusBadRequest, errorObject(err)["message"])
			return
		}
		fleetID = req.FleetID
	} else {
		if req.Issue <= 0 {
			httpError(w, http.StatusBadRequest, "repo must be owner/name and issue a positive number")
			return
		}
		if req.FleetID != "" || req.Name != "" {
			httpError(w, http.StatusBadRequest, "fleet_id and name belong to a scratch start (kind=scratch)")
			return
		}
		var err error
		fleetID, key, err = fleetid.ParseWorkerID(req.WorkerID)
		m := leaseKeyRE.FindStringSubmatch(key)
		if err != nil || m == nil || m[1] != strconv.Itoa(req.Issue) {
			httpError(w, http.StatusBadRequest, "worker_id must be <fleet UUID>/issue-<issue> (or <slug>:issue-<issue>)")
			return
		}
	}
	if req.Node != "auto" && !nodeNameRE.MatchString(req.Node) {
		httpError(w, http.StatusBadRequest, "node must be auto or a machine name from the roster")
		return
	}
	if !accountClassOK(req.AccountClass) {
		httpError(w, http.StatusBadRequest, "account_class must be local, pool or any")
		return
	}
	if !reapPolicyOK(req.Reap) {
		httpError(w, http.StatusBadRequest, "reap must be merged[:<dur>], done[:<dur>], loop-end, at:<time> or keep")
		return
	}
	req.NotHere = oneLine(req.NotHere)
	if len([]rune(req.NotHere)) > 300 {
		req.NotHere = string([]rune(req.NotHere)[:300])
	}
	if req.As != "" && !agentFileRE.MatchString(req.As) {
		httpError(w, http.StatusBadRequest, "as must be an agent file's name")
		return
	}
	// model (task J7BN): a DeepSeek model; its provider is deepseek.
	if m, why := checkStartModel(req.Model, req.Agent); why != "" {
		httpError(w, http.StatusBadRequest, why)
		return
	} else {
		req.Model = m
	}
	provider := providerFor(req.Agent, req.Model)
	if req.Body != "" {
		if !scratch {
			httpError(w, http.StatusBadRequest, "body belongs to a scratch start (kind=scratch)")
			return
		}
		if _, err := checkText(req.Body, "body"); err != nil {
			httpError(w, http.StatusBadRequest, errorObject(err)["message"])
			return
		}
	}
	fl, err := s.Store.Fleet(fleetID)
	if errors.Is(err, sql.ErrNoRows) || (err == nil && fl.EndpointID != ep.ID) {
		httpError(w, http.StatusForbidden, "fleet "+fleetID+" is not registered to this node (has its heartbeat reached the hub?)")
		return
	}
	if err != nil {
		httpError(w, http.StatusInternalServerError, err.Error())
		return
	}
	p, err := s.nodePrincipal(ep, fl)
	if err != nil {
		httpError(w, http.StatusInternalServerError, err.Error())
		return
	}
	p.TaskOwner = s.nodeTaskOwner(ep)
	now := time.Now()
	w.Header().Set("Cache-Control", "no-store")
	if err := s.regionStartGate(startPrincipal(p), provider); err != nil {
		s.placeAudit(p, fleetID, "refused:"+errorObject(err)["code"], now)
		writeJSON(w, faultStatus(errorObject(err)["code"]), map[string]any{"error": errorObject(err)})
		return
	}

	// A session's own call (claude-fleet#1810): the node vouches for which of
	// its sessions asked. A statement that does not verify is refused (401),
	// never read as the node's own call; one naming a session of another
	// fleet is NOT_FOUND. Retired origin metadata never selects the caller.
	if a := r.Header.Get(workerAssertHeader); a != "" {
		c, err := verifyWorkerAssertion(a, tokHash, now)
		if err != nil {
			s.placeAudit(p, fleetID, "refused:UNAUTHENTICATED", now)
			writeJSON(w, http.StatusUnauthorized, map[string]any{"error": errorObject(err)})
			return
		}
		if c.FleetUUID != fleetID {
			p.Worker = c
			s.placeAudit(p, fleetID, "refused:NOT_FOUND", now)
			writeJSON(w, http.StatusNotFound, map[string]any{"error": map[string]string{"code": "NOT_FOUND",
				"message": "no such session on this node"}})
			return
		}
		p.Worker = c
	}

	if err := s.ownerDispatchGate(p.taskOwner(), req.Dispatch != nil); err != nil {
		httpError(w, http.StatusConflict, errorObject(err)["message"])
		return
	}
	if req.ControlVersion != 0 && (req.ControlVersion != 1 || req.Dispatch == nil) {
		httpError(w, http.StatusBadRequest, "control_version 1 requires an accepted dispatch")
		return
	}
	var executionWrite writeRequest
	taskOwnsIssueLease := false
	if req.Dispatch != nil {
		input := map[string]any{"node": req.Node, "idempotency_key": req.Dispatch.RequestID,
			"agent": req.Agent, "dispatch": req.Dispatch}
		if noRepo {
			input["no_repo"] = true
		} else {
			input["repo"] = req.Repo
		}
		if scratch {
			input["kind"] = "scratch"
			if req.Name != "" {
				input["name"] = req.Name
			}
		} else {
			input["issue"] = float64(req.Issue)
		}
		if req.Reap != "" {
			input["reap"] = req.Reap
		}
		if req.Body != "" {
			input["body"] = req.Body
		}
		if req.As != "" {
			input["as"] = req.As
		}
		if accountClassBinds(req.AccountClass) {
			input["account_class"] = req.AccountClass
		}
		if req.ControlVersion == 1 {
			input["control_version"] = 1
		}
		accepted, _, e := parseWrite("worker_start", input)
		if e == nil {
			e = s.acceptDispatch(p, &accepted)
		}
		if e != nil {
			httpError(w, http.StatusConflict, errorObject(e)["message"])
			return
		}
		executionWrite = accepted
		req.Dispatch = accepted.params["dispatch"].(*dispatchChoice)
		req.Idem = req.Dispatch.RequestID
		task, e := s.Store.FleetTask(store.ParseTaskRef(req.Dispatch.Task))
		if e != nil {
			httpError(w, http.StatusInternalServerError, e.Error())
			return
		}
		taskOwnsIssueLease = task.TicketRef != ""
	}
	// The asker's own «not here» (claude-fleet T672): out of this placement
	// and, for placeHoldTTL, of everyone's; a request without one says it can
	// take sessions again.
	declined := map[string]string{}
	if req.NotHere != "" {
		declined[fleetID] = excludedAskerFull + req.NotHere
	}
	s.placeHolds.set(fleetID, req.NotHere, now)
	pl, err := s.pickNodeAfter(p, req.Repo, req.Node, provider, now, declined, "")
	pt.picked = time.Now()
	if err != nil {
		s.placeAudit(p, fleetID, errorObject(err)["code"], now)
		writeJSON(w, placeStatus(err), map[string]any{"error": errorObject(err), "placement": pl})
		return
	}
	if pl.FleetID == fleetID && (req.Dispatch == nil || req.LocalDispatch) {
		// Opened here by the asker: the person's working limit holds it as it
		// holds a start sent elsewhere (that one is held in submitWrite).
		if here, e := s.Store.Fleet(fleetID); e == nil {
			ref := req.Idem
			if ref == "" {
				ref = workLineRef(fleetID, req.Repo, strconv.Itoa(req.Issue), req.Kind, req.Name)
			}
			if e := s.workGateLogin(here.Hostname, here.OSUser, workLineRef("place", p.Actor, ref), "place",
				strings.TrimSpace(req.Repo+" "+req.Name), now); e != nil {
				s.placeAudit(p, fleetID, codeQueued, now)
				writeJSON(w, placeStatus(e), map[string]any{"error": errorObject(e), "placement": pl})
				return
			}
		}
		if req.ControlVersion == 1 {
			out, e := s.authorizeLocalTask(r.Context(), p, executionWrite, req.Idem, pl)
			if e != nil {
				taskExecutionError(w, e)
			} else {
				writeJSON(w, http.StatusOK, out)
			}
			return
		}
		s.placeAudit(p, fleetID, "LOCAL "+nodeLabel(pl.Machine), now)
		writeJSON(w, http.StatusOK, map[string]any{"local": true, "placement": pl, "dispatch": req.Dispatch})
		return
	}

	// Another machine. Its fleet takes the lease first, so the spawn that
	// arrives there finds it already its own (AcquireLease's same-fleet
	// rule) and nobody else can take the issue in between. A scratch has no
	// lease to hand over (claude-fleet#1541): nothing is reserved, nothing is
	// given back — its start is sent as it is.
	//
	// A machine whose spawn says no (claude-fleet#1610) is not the end of an
	// auto send: the lease comes back, that machine is out, and the next
	// candidate in placement's order gets the start — the asking machine
	// last, answered LOCAL as it always is. Each try is waited on as one
	// start is (wait), the whole send at most tries × wait; the earlier tries
	// ride the answer as `attempts`. A machine named is honoured or refused,
	// never swapped; a "claimed" no (3) is the issue's, not the machine's.
	// Every machine declining is ALL_DECLINED, each one's reason in it.
	what := strconv.Itoa(req.Issue)
	if scratch {
		what = "scratch"
	}
	baseIdem := req.Idem
	if baseIdem == "" {
		baseIdem = "place-" + fleetID[:8] + "-" + what + "-" + strconv.FormatInt(now.UnixNano(), 36)
	}
	wait := placeWait
	if req.Wait != nil {
		wait = min(max(time.Duration(*req.Wait)*time.Second, 0), placeWaitMax)
	}
	tries := 1
	if req.Tries > 0 {
		tries = min(req.Tries, placeTriesMax)
	}
	deadline := now.Add(wait * time.Duration(tries))
	attempts := []placeAttempt{}
	withAttempts := func(m map[string]any) map[string]any {
		if req.Dispatch != nil {
			m["dispatch"] = req.Dispatch
		}
		if len(attempts) > 0 {
			m["attempts"] = attempts
		}
		return m
	}
	// next takes a declined try out of the running and says where the send
	// goes now: done=true means the answer was written (LOCAL, or every
	// machine declined); false with pl moved means try pl.
	next := func(a placeAttempt) (done bool, ok bool) {
		// An accepted dispatch is tried on the next machine too (claude-fleet
		// T672): each try its own operation (retryIdem), the same work.
		if req.ControlVersion == 1 || req.Node != "auto" || wait <= 0 || time.Until(deadline) < placeRetryMin(wait) {
			return false, false
		}
		attempts = append(attempts, a)
		declined[pl.FleetID] = a.Why
		npl, err := s.pickNodeAfter(p, req.Repo, "auto", provider, time.Now(), declined, fleetID)
		if err != nil {
			if len(attempts) == 1 && req.NotHere == "" {
				// The only machine that could take it said no: its answer,
				// as it always was.
				attempts = attempts[:0]
				return false, false
			}
			s.placeAudit(p, fleetID, errorObject(err)["code"], time.Now())
			writeJSON(w, placeStatus(err), withAttempts(map[string]any{"error": errorObject(err), "placement": npl}))
			return true, true
		}
		pl = npl
		if pl.FleetID == fleetID {
			s.placeAudit(p, fleetID, "LOCAL "+nodeLabel(pl.Machine)+" after "+strconv.Itoa(len(attempts)), time.Now())
			writeJSON(w, http.StatusOK, withAttempts(map[string]any{"local": true, "placement": pl, "dispatch": req.Dispatch}))
			return true, true
		}
		return false, true
	}
	for try := 1; ; try++ {
		target, err := s.Store.Fleet(pl.FleetID)
		if err != nil {
			httpError(w, http.StatusInternalServerError, err.Error())
			return
		}
		giveBack := func() {}
		// Accepted launches acquire their pinned lease in claimLaunch, in
		// the same transaction as the task owner. A legacy handover here would
		// occupy the linked issue before that authoritative claim can run.
		if !scratch && !taskOwnsIssueLease {
			tclaim := store.LeaseClaim{Repo: req.Repo, Issue: req.Issue, WorkerID: pl.FleetID + "/" + targetKey(key, target, req.Repo),
				FleetID: pl.FleetID, EndpointID: target.EndpointID, Hostname: target.Hostname, OSUser: target.OSUser, Owner: p.taskOwner()}
			moved, err := s.Store.HandOverLease(req.Repo, req.Issue, req.WorkerID, tclaim, leaseStartGrace, now)
			if err == nil && !moved {
				// The asker held no live lease (its own acquire could not reach
				// the hub): take it for the target the ordinary way.
				var held store.Lease
				if moved, held, _, err = s.Store.AcquireLease(tclaim, leaseStartGrace, now); err == nil && !moved {
					s.placeAudit(p, fleetID, "HELD by "+held.WorkerID+" on "+nodeLabel(held.Hostname), now)
					writeJSON(w, http.StatusConflict, withAttempts(map[string]any{"error": map[string]string{"code": "ALREADY_CLAIMED",
						"message": "#" + strconv.Itoa(req.Issue) + " is leased to " + nodeLabel(held.Hostname)},
						"holder": leaseView(held), "placement": pl}))
					return
				}
			}
			if err != nil {
				httpError(w, http.StatusInternalServerError, err.Error())
				return
			}
			giveBack = func() {
				mine := store.LeaseClaim{Repo: req.Repo, Issue: req.Issue, WorkerID: req.WorkerID, FleetID: fleetID,
					EndpointID: ep.ID, Hostname: fl.Hostname, OSUser: fl.OSUser, Owner: p.taskOwner()}
				if _, err := s.Store.HandOverLease(req.Repo, req.Issue, tclaim.WorkerID, mine, leaseStartGrace, time.Now()); err != nil {
					s.placeAudit(p, fleetID, "lease give-back failed: "+err.Error(), time.Now())
				}
			}
		}

		idem := baseIdem
		if try > 1 {
			idem = retryIdem(baseIdem, try) // a new start, not the declined one again
		}
		args := map[string]any{"fleet_id": pl.FleetID, "node": req.Node, "idempotency_key": idem}
		if req.ControlVersion == 1 {
			args["control_version"] = 1
		}
		if noRepo {
			args["no_repo"] = true
		} else {
			args["repo"] = req.Repo
		}
		if scratch {
			args["kind"] = "scratch"
			if req.Name != "" {
				args["name"] = req.Name
			}
		} else {
			args["issue"] = float64(req.Issue)
		}
		if req.Agent != "" {
			args["agent"] = req.Agent
		}
		if req.Model != "" {
			args["model"] = req.Model
		}
		if req.Dispatch != nil {
			args["dispatch"] = req.Dispatch
		}
		if accountClassBinds(req.AccountClass) {
			args["account_class"] = req.AccountClass
		}
		if req.Reap != "" {
			args["reap"] = req.Reap
		}
		if req.Body != "" {
			args["body"] = req.Body
		}
		if req.As != "" {
			args["as"] = req.As
		}
		m := nodeLabel(pl.Machine)
		op, err := s.submitWrite(r.Context(), p, "worker_start", args, &pl)
		if err != nil {
			giveBack()
			e := errorObject(err)
			s.placeAudit(p, fleetID, "REMOTE "+m+" refused: "+e["code"], now)
			if declinedBySubmit(e["code"]) {
				one := 1
				if done, ok := next(placeAttempt{Machine: m, State: "refused", Exit: &one, Why: oneLine(e["message"])}); done {
					return
				} else if ok {
					continue
				}
			}
			writeJSON(w, placeStatus(err), withAttempts(map[string]any{"error": e, "placement": pl}))
			return
		}
		resp := map[string]any{"local": false, "placement": pl}
		if wait > 0 {
			tw := min(wait, max(time.Until(deadline), 0))
			var heard error
			op, heard = s.awaitOperation(r.Context(), op, time.Now().Add(tw))
			oc := outcomeOf(op, m)
			if oc.State == "unknown" && req.ControlVersion == 0 {
				oc = neverStarted(op, heard, oc, tw)
			}
			resp["outcome"] = oc
			if oc.State != "done" {
				// Nothing seen open there (claude-fleet#1606): the issue is the
				// asker's again, which gives it back to the pool when it exits —
				// no lease outlives a start nobody saw open, so the next send
				// needs no --force. A start still running that opens after all
				// is held off by the GitHub claim, the second guard.
				giveBack()
			}
			s.placeAudit(p, fleetID, "REMOTE "+m+" "+oc.State, now)
			if (oc.State == "refused" || oc.State == "failed") && oc.Exit != nil && *oc.Exit > 0 && *oc.Exit != 3 {
				if done, ok := next(placeAttempt{Machine: m, OperationID: asString(op["operation_id"]), State: oc.State,
					Exit: oc.Exit, Why: oneLine(oc.Stderr)}); done {
					return
				} else if ok {
					continue
				}
			}
		} else {
			if op["status"] == "failed" {
				// The node refused before running anything: the issue is the
				// asker's again, so its fallback can still open it.
				giveBack()
			}
			s.placeAudit(p, fleetID, "REMOTE "+m+" "+asString(op["status"]), now)
		}
		resp["operation"] = op
		writeJSON(w, http.StatusOK, withAttempts(resp))
		return
	}
}

// placeAttempt is one machine that declined a send before the one answered
// (claude-fleet#1610): its machine, the operation it was sent ("" when the
// hub could not even hand it over), its outcome and the reason.
type placeAttempt struct {
	Machine     string `json:"machine"`
	OperationID string `json:"operation_id,omitempty"`
	State       string `json:"state"`
	Exit        *int   `json:"exit,omitempty"`
	Why         string `json:"why"`
}

// retryIdem is the idempotency key of a send's try-th machine: its own
// start, never the declined one answered again.
func retryIdem(base string, try int) string {
	return base[:min(len(base), 120)] + ":try" + strconv.Itoa(try)
}

// placeTriesMax is the most machines one send is tried on.
const placeTriesMax = 3

// placeRetryMin is how much of a send's budget must be left to try another
// machine: half a try's wait, at most 10 s — a try with less would end
// unknown, which keeps a claim the next send has to look at.
func placeRetryMin(wait time.Duration) time.Duration {
	return min(wait/2, 10*time.Second)
}

// declinedBySubmit says whether a start the hub could not hand to the
// machine is that machine's no (another may take it) rather than the
// request's (no machine would).
func declinedBySubmit(code string) bool {
	switch code {
	case "INVALID_ARGUMENT", "IDEMPOTENCY_CONFLICT", "INTERNAL", "UNAUTHENTICATED", "ALREADY_CLAIMED", codeQueued:
		return false
	}
	return true
}

// AttemptsTail is the optional last field of a place line (claude-fleet#1610),
// in shared/hubwire: `ccquota place` writes the same tail (claude-fleet#4812).
func AttemptsTail(machines, ops []string, exits []int) string {
	return hubwire.AttemptsTail(machines, ops, exits)
}

func attemptsTail(as []placeAttempt) string {
	ms, ops, xs := make([]string, len(as)), make([]string, len(as)), make([]int, len(as))
	for i, a := range as {
		ms[i], ops[i], xs[i] = a.Machine, a.OperationID, 1
		if a.Exit != nil {
			xs[i] = *a.Exit
		}
	}
	return AttemptsTail(ms, ops, xs)
}

// awaitOperation asks the target for a REMOTE start's state until it is
// final or the deadline passes, and returns the latest view with the last
// error asking the target gave (nil once it answered). A target that cannot
// be asked is asked again; the view stays what was last known. An unknown
// the hub wrote itself — the write was not acknowledged — is not the
// target's word: it is asked too (claude-fleet#1606), so a start that never
// arrived is told from one that did.
func (s *Server) awaitOperation(ctx context.Context, op map[string]any, deadline time.Time) (map[string]any, error) {
	id := asString(op["operation_id"])
	heard := false
	var last error
	for !(operationFinal(asString(op["status"])) && (heard || asString(op["status"]) != "unknown")) && time.Now().Before(deadline) {
		select {
		case <-ctx.Done():
			return op, last
		case <-time.After(min(placePoll, time.Until(deadline))):
		}
		o, err := s.Store.FleetOperation(id)
		if err != nil {
			return op, last
		}
		if !heard || !operationFinal(o.Status) {
			if last = s.reconcileOperation(ctx, &o); last != nil {
				continue
			}
			heard = true
		}
		op = operationView(o)
	}
	return op, last
}

// neverStarted turns an unknown REMOTE start into a failed one when the
// target says it never ran it (claude-fleet#1606): it has no record of the
// operation (the start never reached it), or it journalled it and never
// started it within the wait — its executor refuses one that old, so it
// never will. Anything else (still running) stays unknown.
func neverStarted(op map[string]any, heard error, oc placeOutcome, wait time.Duration) placeOutcome {
	id := asString(op["operation_id"])
	var f *FleetFault
	why := ""
	switch {
	case asString(op["status"]) == "accepted":
		why = oc.Node + " accepted operation " + id + " but never started it within " + strconv.FormatFloat(wait.Seconds(), 'f', -1, 64) + " s"
	case heard != nil && errors.As(heard, &f) && f.Code == "NOT_FOUND":
		why = "operation " + id + " never reached " + oc.Node + " (it has no record of it)"
	default:
		return oc
	}
	one := 1
	return placeOutcome{State: "failed", Exit: &one, Stderr: why + " — nothing opened; re-send it", Node: oc.Node}
}

func operationFinal(status string) bool {
	return store.FleetOperationTerminal(status) || status == "unknown"
}

// outcomeOf reads a REMOTE start's operation as a placeOutcome.
func outcomeOf(op map[string]any, node string) placeOutcome {
	var res struct {
		Window   string          `json:"window"`
		WindowID string          `json:"window_id"`
		Key      string          `json:"key"`
		Filed    string          `json:"filed"`
		Timing   json.RawMessage `json:"timing"`
		Workers  []struct {
			WindowID string `json:"window_id"`
			WorkerID string `json:"worker_id"`
		} `json:"workers"`
		Error struct {
			Code    string `json:"code"`
			Message string `json:"message"`
			Exit    *int   `json:"exit"`
			Stderr  string `json:"stderr1"`
		} `json:"error"`
	}
	if raw, ok := op["result"].(json.RawMessage); ok {
		_ = json.Unmarshal(raw, &res)
	}
	exit := func(n int) *int { return &n }
	switch asString(op["status"]) {
	case "succeeded":
		win, wid := res.Window, ""
		if len(res.Workers) > 0 {
			wid = res.Workers[0].WorkerID
			if win == "" {
				win = res.Workers[0].WindowID
			}
		}
		oc := placeOutcome{State: "done", Exit: exit(0), Window: win, WorkerID: wid, Node: node,
			WindowID: res.WindowID, Key: res.Key, Filed: res.Filed}
		if len(res.Timing) > 0 && res.Timing[0] == '{' {
			oc.Timing = res.Timing
		}
		return oc
	case "failed":
		why := res.Error.Stderr
		if why == "" {
			why = res.Error.Message
		}
		// The spawn's own code when the node sent it (fleet-control-read.sh
		// start: 2 at capacity, 3 claimed, 4 a disk/quota gate), else the
		// node's reason for it; a gate is "cannot take it now", as a cap is.
		code := -1
		if res.Error.Exit != nil {
			code = *res.Error.Exit
		}
		switch {
		case code == 2 || code == 4 || res.Error.Code == "AT_CAPACITY" || res.Error.Code == "RESOURCE_GATE":
			return placeOutcome{State: "refused", Exit: exit(2), Stderr: why, Node: node}
		case code == 3 || res.Error.Code == "ALREADY_CLAIMED":
			return placeOutcome{State: "refused", Exit: exit(3), Stderr: why, Node: node}
		case code > 0:
			return placeOutcome{State: "refused", Exit: exit(1), Stderr: why, Node: node}
		}
		return placeOutcome{State: "failed", Exit: exit(1), Stderr: why, Node: node}
	}
	why := res.Error.Message
	if why == "" {
		why = "no final state from " + node + " (operation " + asString(op["status"]) + "); its node may predate outcome reports — check that machine before re-dispatching"
	}
	return placeOutcome{State: "unknown", Stderr: why, Node: node}
}

// nodePrincipal is who a node's placement acts for: the person who owns this
// login, else the logins of the same name on every machine.
func (s *Server) nodePrincipal(ep *store.Endpoint, fl store.FleetRow) (fleetPrincipal, error) {
	host, user := fl.Hostname, fl.OSUser
	if host == "" {
		host = ep.Hostname
	}
	if user == "" {
		user = ep.OSUser
	}
	// The fleet row is the node's own word: held to its enrollment (task MPCX).
	self := s.nodeSelfFrom(ep, host, user)
	host, user = self.Host, self.User
	actor := "node:" + user + "@" + host
	person, err := s.nodeLoginPrincipal(ep.ID, host, user)
	switch {
	case err == nil && person != "":
		scope, err := s.scopeFor(person)
		if err != nil {
			return fleetPrincipal{}, err
		}
		return fleetPrincipal{Actor: actor, Person: person, scope: scope, From: host}, nil
	case err != nil && !errors.Is(err, store.ErrNoPrincipal):
		return fleetPrincipal{}, err
	}
	// Nobody's login acts with the operator's grant only from the operator's
	// own node (task MPCX).
	if !s.ownerlessOperator(ep.ID) {
		return fleetPrincipal{}, fault("FORBIDDEN", errOwnerless.Error())
	}
	return fleetPrincipal{Actor: actor, scope: func(_, u string) bool { return u == user }, From: host}, nil
}

// placeAudit is one placement's audit row, naming the session it was made
// for when a worker assertion said so (claude-fleet#1810).
func (s *Server) placeAudit(p fleetPrincipal, fleetID, outcome string, at time.Time) {
	if err := s.Store.FleetAuditWorker(p.Actor, p.Worker.id(), p.Worker.label(), "place", fleetID, outcome, "", at); err != nil {
		log.Printf("fleet audit: %v", err)
	}
}

// placeStatus is the HTTP status of a placement fault, as /v1/fleet/ maps it.
func placeStatus(err error) int {
	code := errorObject(err)["code"]
	if st := map[string]int{"INVALID_ARGUMENT": 400, "NOT_FOUND": 404, "FORBIDDEN": 403, "UNAUTHENTICATED": 401,
		"UNAVAILABLE": 503, "TIMEOUT": 504, control.CodeProtoMismatch: 409,
		"IDEMPOTENCY_CONFLICT": 409, "ALL_DECLINED": 409, "AT_CAPACITY": 429, codeQueued: 429, "NO_ELIGIBLE_NODE": 503,
		"WAKING": 503}[code]; st != 0 {
		return st
	}
	if code == "INTERNAL" {
		return http.StatusInternalServerError
	}
	return http.StatusBadGateway
}

func asString(v any) string {
	s, _ := v.(string)
	return s
}

// accountClassOK is the account_class rule (claude-fleet#1540): one of three
// words or absent — it becomes an argv word and a window option on the node.
func accountClassOK(c string) bool {
	return c == "" || c == "any" || c == "local" || c == "pool"
}

// accountClassBinds says whether an account_class constrains the start: "any"
// and absent add nothing to what the node is sent.
func accountClassBinds(c string) bool {
	return c == "local" || c == "pool"
}
