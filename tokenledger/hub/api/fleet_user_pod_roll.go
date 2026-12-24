package api

import (
	"context"
	"encoding/json"
	"fmt"
	"log"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/shared/control"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/release"
)

// A person's pod rolls to the new image (claude-fleet#4174).
//
// A person's pod runs the IMAGE's runtime (FLEET_NODE_UPDATE_OWNER=image): it
// runs no update task, so a fix that lands in a release reaches only the pods
// made after it — #4172 was a pod still carrying the egress bug #4116 fixed.
// So once stable moves, the hub rolls the pods still on an older runtime:
//
//   - Which: every pod fleet_cluster_pods holds in a cluster fleet.clusters
//     names whose ops link either replica holds (opsReachable), whose machine beat last named a
//     runtime (Versions.Runtime) other than stable's — a pod that never said
//     is never guessed at. A pod whose runtime is its updater sidecar's
//     (Versions.Image.Owner "sidecar") follows stable by itself: it is rolled
//     only when its beat says its IMAGE is behind (Versions.Image.Behind), and
//     a roll of a pod laid out for another runtime owner than the template's is
//     the provisioner's relayout.
//   - How: one roll-user-pod ticket each; the provisioner patches the pod's
//     Deployment onto its template's user_pod.image (the image is the
//     cluster's word, never the hub's), Recreate, and the sessions come back
//     through restore. A pod already on that image is answered «already on»,
//     nothing sent.
//   - Done is the pod's word, never the ticket's (BREAK-IT
//     pod-roll-before-template): stable moves at the train's release, the
//     template's image ~12 minutes later, so a roll asked in between is
//     answered «already on <old digest>» rc 0 with nothing rolled. Such an
//     answer is booked NoOp: the template lags, so that cluster is probed again
//     (one pod) after podRollProbe — every podRollProbe for podRollProbeFor of
//     «already on» for this stable, then every podRollRetry. A pod the
//     provisioner did patch is Rolled: in flight until its runtime reads stable,
//     asked again if it still does not after podRollSettle.
//   - Pace (operator 2026-12-01): every idle pod at once, at most
//     fleet.user_pod_roll_concurrency (default 4) in flight at a time; a pod
//     with live work — an agent still running that is working or asking a
//     person (podBusy) — is looked at again every tick (15 s) and rolls as
//     soon as it is idle. A session restore brings back as it is (needs=restore,
//     its agent exited, parked) holds nothing.
//     fleet.user_pod_roll_window, when set, still bounds when a roll may start.
//   - A failed roll (rc ≠ 0) is asked again after podRollRetry and holds back
//     nobody else's.
//   - Cost: a pass reads the roster only while some pod is behind; with
//     nothing to do the next pass waits podRollQuiet (or the soonest retry).
//
// fleet.user_pod_roll off, no account key, no clusters, no ops link or no
// stable ⇒ nothing is sent (TestUserPodRollOffAddsNothing). The node page
// shows each pod's runtime, how many releases behind stable it is and its
// last roll (podRollView).

const (
	UserPodRollKey = "fleet.user_pod_roll"
	// UserPodRollBatchKey is retired (operator 2026-12-01: idle pods roll at
	// once); still accepted so a hub that has it set keeps starting, never read.
	UserPodRollBatchKey = "fleet.user_pod_roll_batch"
	// UserPodRollConcurrencyKey is how many pods may be rolling at once.
	UserPodRollConcurrencyKey = "fleet.user_pod_roll_concurrency"
	// UserPodRollWindowKey (task APVZ): "HH-HH", UTC hours a roll may start in
	// (09-14 = 02:00–07:00 PDT, nobody at work), across midnight when the first is
	// later ("22-05"); "" = any time, as before.
	UserPodRollWindowKey = "fleet.user_pod_roll_window"
)

// parseRollWindow is "HH-HH" → (from, to) hours, ok false when malformed.
func parseRollWindow(v string) (int, int, bool) {
	a, b, found := strings.Cut(strings.TrimSpace(v), "-")
	if !found {
		return 0, 0, false
	}
	from, err1 := strconv.Atoi(strings.TrimSpace(a))
	to, err2 := strconv.Atoi(strings.TrimSpace(b))
	if err1 != nil || err2 != nil || from < 0 || from > 23 || to < 0 || to > 24 || from == to {
		return 0, 0, false
	}
	return from, to, true
}

// inRollWindow says whether now (UTC) is inside window; "" or malformed = yes.
func inRollWindow(window string, now time.Time) bool {
	from, to, ok := parseRollWindow(window)
	if !ok {
		return true
	}
	h := now.UTC().Hour()
	if from < to {
		return h >= from && h < to
	}
	return h >= from || h < to
}

func checkRollWindow(_ *Server, v string) (string, string) {
	if strings.TrimSpace(v) == "" {
		return "", ""
	}
	from, to, ok := parseRollWindow(v)
	if !ok {
		return "", UserPodRollWindowKey + " is \"HH-HH\" in UTC hours (e.g. 09-14), or \"\" for any time"
	}
	return fmt.Sprintf("%02d-%02d", from, to), ""
}

// podRollRetry is how long a failed roll waits before it is asked again (and
// the probe's pace past podRollProbeFor); podRollProbe how long a cluster whose
// template lags stable («already on») waits before one pod is asked again;
// podRollSettle how long a patched pod has to come back on stable before it is
// asked again; podRollQuiet the longest a pass with nothing to do waits;
// podRuntimeFresh how old a runtime reading may be and still be acted on.
// Variables so tests can move them.
var (
	podRollRetry    = time.Hour
	podRuntimeFresh = time.Hour
	podRollProbe    = time.Minute
	podRollProbeFor = 2 * time.Hour
	podRollSettle   = 10 * time.Minute
	podRollQuiet    = 2 * time.Minute
)

// podRuntime is the runtime a pod's machine beat last named. Sidecar: the
// pod's runtime is its updater sidecar's (Versions.Image.Owner) — it follows
// stable in place, so the hub rolls it only when its IMAGE is behind
// (ImageBehind, conf/pod-image-inputs.list), never for a runtime that lags.
type podRuntime struct {
	SHA         string
	At          time.Time
	Sidecar     bool
	ImageBehind bool
}

// rollWanted: is this pod's reading one the hub rolls for stable?
func (rt podRuntime) rollWanted(stable string) bool {
	if rt.SHA == "" {
		return false
	}
	if rt.Sidecar {
		return rt.ImageBehind
	}
	return rt.SHA != stable
}

// podRollTry is the last roll asked of a pod.
type podRollTry struct {
	Stable  string    `json:"stable"`
	At      time.Time `json:"at"`
	Done    bool      `json:"done"` // answered (rc 0) — not «on stable»: Rolled / NoOp say which
	Pending bool      `json:"pending,omitempty"`
	Result  string    `json:"result,omitempty"`
	// Rolled: the provisioner patched the Deployment (in flight until the
	// pod's runtime reads stable); NoOp: answered «already on» — its template
	// has not moved, nothing was rolled.
	Rolled bool `json:"rolled,omitempty"`
	NoOp   bool `json:"noop,omitempty"`
}

// podRollProbeAt is a cluster whose template lagged stable: the first and the
// last «already on» for Stable.
type podRollProbeAt struct {
	Stable      string
	First, Last time.Time
}

// podRollBook is the hub's memory of the rolls it asked. In memory only: after
// a restart every pod still behind stable is asked once more — one whose
// template lags, or that is mid-recreate, answers «already on» (nothing sent,
// a probe a minute later), one on stable is never asked. The runtimes are the
// roster's (every replica's beats, through the store).
type podRollBook struct {
	mu      sync.Mutex
	tried   map[string]podRollTry
	probe   map[string]podRollProbeAt // by cluster
	wake    time.Time                 // no pass before (unless stable moves)
	wakeFor string                    // the stable wake was set for
	running atomic.Bool
}

func podKey(host string) string { return strings.ToLower(firstLabel(strings.TrimSpace(host))) }

// podRuntimes is every person pod's runtime as its machine link last read it
// (the roster: whichever replica the pod's beats reach).
func (s *Server) podRuntimes(now time.Time) map[string]podRuntime {
	if s.podRollRuntimes != nil {
		return s.podRollRuntimes(now)
	}
	snap, err := s.Nodes(now)
	if err != nil {
		log.Printf("fleet: pod roll: roster: %v", err)
		return nil
	}
	out := map[string]podRuntime{}
	for _, m := range snap.Machines {
		if !isUserPodName(m.Hostname) || m.Versions == nil || !release.ValidSHA(m.Versions.Runtime) {
			continue
		}
		at := m.VersionsAt
		if at == nil {
			at = m.LastHeartbeat
		}
		if at == nil {
			continue
		}
		rt := podRuntime{SHA: m.Versions.Runtime, At: *at}
		if im := m.Versions.Image; im != nil && im.Owner == "sidecar" {
			rt.Sidecar = true
			rt.ImageBehind = im.Behind != nil && *im.Behind
		}
		out[podKey(m.Hostname)] = rt
	}
	return out
}

func (s *Server) podRollStableSHA() string {
	if s.podRollStable != nil {
		return s.podRollStable()
	}
	if s.Releases == nil {
		return ""
	}
	return s.Releases.StableSHA()
}

// podRollConcurrency is how many pods may be rolling at once.
func (s *Server) podRollConcurrency() int {
	if n, err := strconv.Atoi(strings.TrimSpace(s.setting(UserPodRollConcurrencyKey))); err == nil && n >= 1 && n <= 20 {
		return n
	}
	return 4
}

// rollAnsweredAlreadyOn is the provisioner's «Deployment <pod> already on
// <digest>» (bin/fleet-provisioner.py roll): its template's image is the one
// the pod already has, nothing was sent.
func rollAnsweredAlreadyOn(line string) bool { return strings.Contains(line, " already on ") }

// podWorker is what the roll reads of one session in a pod's inventory row.
type podWorker struct {
	State string `json:"state"`
	Needs string `json:"needs"`
	// AgentExited: the agent's own last 7501 word is exited / error
	// (bin/fleet_hub_common.py agent_status_cell) — no agent runs there.
	AgentExited bool `json:"agent_exited"`
	// Kind: "direct" marks a session the login runs at its own shell, outside
	// any fleet window (directSessionKind). One with a turn running is work
	// on the pod like any other (podBusy); it is no fleet session of the
	// person's (workingByPerson).
	Kind string `json:"kind"`
}

// podBusy: only LIVE work holds a roll (BREAK-IT pod-roll-held-by-resumable,
// operator 2026-12-01) — an agent still running that is working (working /
// waiting / blocked) or asking its person something (needs: permission,
// question, auth…): a roll there cuts the turn in flight. A session restore
// brings back exactly as it is holds nothing: one waiting to be resumed after
// an earlier restart (needs=restore), one whose agent has exited whatever its
// stamp still says, parked, done, exited. A node too old to say agent_exited is
// judged by its state alone, as before.
func podBusy(w podWorker) bool {
	if w.AgentExited {
		return false
	}
	switch {
	case w.State == "working" || w.State == "waiting" || w.State == "blocked":
		return true
	case strings.HasPrefix(w.State, "needs"):
		return w.Needs != "restore" && w.Needs != "exited"
	}
	return false
}

// busyPods names the pods with live work on them right now.
func (s *Server) busyPods() map[string]bool {
	out := map[string]bool{}
	rows, err := s.Store.Fleets()
	if err != nil {
		log.Printf("fleet: pod roll: fleets: %v", err)
		return nil // unknown: nobody is rolled
	}
	for _, r := range rows {
		if !r.Present || !isUserPodName(r.Hostname) {
			continue
		}
		var ws []podWorker
		_ = json.Unmarshal([]byte(r.WorkersJSON), &ws)
		for _, w := range ws {
			if podBusy(w) {
				out[podKey(r.Hostname)] = true
			}
		}
	}
	return out
}

// podRollCandidate is one pod to roll.
type podRollCandidate struct{ cluster, pod, from string }

// probeWait is when cluster's lagging template is next probed for stable.
func (b *podRollBook) probeWait(cluster, stable string) (time.Time, bool) {
	p, ok := b.probe[cluster]
	if !ok || p.Stable != stable {
		return time.Time{}, false
	}
	if p.Last.Sub(p.First) < podRollProbeFor {
		return p.Last.Add(podRollProbe), true
	}
	return p.Last.Add(podRollRetry), true
}

// PodRollTick is one pass at now: every idle pod behind stable is rolled, up
// to the concurrency cap, one ticket after another through its cluster's ops
// link. force skips the quiet wait (tests). It returns the pods it asked.
func (s *Server) PodRollTick(now time.Time, force bool) []string {
	if !s.Fleet || s.Store == nil || s.accountKey == nil || s.taskProfile() || s.setting(UserPodRollKey) == "off" {
		return nil
	}
	if !inRollWindow(s.setting(UserPodRollWindowKey), now) {
		return nil
	}
	stable := s.podRollStableSHA()
	if !release.ValidSHA(stable) {
		return nil
	}
	b := &s.podRoll
	if !b.running.CompareAndSwap(false, true) {
		return nil
	}
	defer b.running.Store(false)
	b.mu.Lock()
	if !force && b.wakeFor == stable && now.Before(b.wake) {
		b.mu.Unlock()
		return nil
	}
	b.mu.Unlock()

	// wake: the soonest anything this pass skipped may change; at most podRollQuiet
	wake := now.Add(podRollQuiet)
	soon := func(t time.Time) {
		if t.Before(wake) {
			wake = t
		}
	}
	defer func() {
		b.mu.Lock()
		b.wake, b.wakeFor = wake, stable
		b.mu.Unlock()
	}()

	var picked []podRollCandidate
	var busy, runtimes = map[string]bool(nil), map[string]podRuntime(nil)
	inflight := 0
	for _, cluster := range s.clusters() {
		if !s.opsReachable(cluster) {
			continue
		}
		// A full cluster rolls nobody (claude-fleet#5793): a Recreate roll gives
		// its slot up, and a pod waiting for a place may take it.
		if s.clusterFull(cluster) {
			s.podRollHeldFull(cluster)
			soon(now.Add(time.Minute))
			continue
		}
		pods, err := s.Store.ClusterPods(cluster)
		if err != nil {
			log.Printf("fleet: pod roll: %s: %v", cluster, err)
			continue
		}
		for _, p := range pods {
			if !p.Held() || p.Sleep != "" {
				// asleep (claude-fleet#5794): rolled once it is up again
				continue
			}
			if runtimes == nil {
				if runtimes = s.podRuntimes(now); runtimes == nil {
					return nil
				}
			}
			b.mu.Lock()
			rt, tried := runtimes[p.Pod], b.tried[p.Pod]
			probeAt, lagging := b.probeWait(cluster, stable)
			b.mu.Unlock()
			if !rt.rollWanted(stable) || now.Sub(rt.At) > podRuntimeFresh {
				continue
			}
			if tried.Stable == stable {
				switch {
				case tried.Pending:
					inflight++
					continue
				case tried.Rolled && now.Sub(tried.At) < podRollSettle:
					// patched, coming back: in flight until its runtime reads stable
					inflight++
					soon(tried.At.Add(podRollSettle))
					continue
				case !tried.Done && now.Sub(tried.At) < podRollRetry:
					soon(tried.At.Add(podRollRetry))
					continue
				}
			}
			if lagging && now.Before(probeAt) {
				soon(probeAt)
				continue
			}
			if busy == nil {
				if busy = s.busyPods(); busy == nil {
					return nil
				}
			}
			if busy[p.Pod] {
				soon(now) // looked at again next tick
				continue
			}
			picked = append(picked, podRollCandidate{cluster: cluster, pod: p.Pod, from: rt.SHA})
		}
	}
	if len(picked) == 0 {
		return nil
	}
	sort.SliceStable(picked, func(i, j int) bool {
		if picked[i].cluster != picked[j].cluster {
			return picked[i].cluster < picked[j].cluster
		}
		return picked[i].pod < picked[j].pod
	})
	free := s.podRollConcurrency() - inflight
	if free < 0 {
		free = 0
	}
	if len(picked) > free {
		soon(now) // capped: the rest as soon as a slot frees
		picked = picked[:free]
	}

	var asked []string
	for _, c := range picked {
		b.mu.Lock()
		if at, lagging := b.probeWait(c.cluster, stable); lagging && now.Before(at) {
			// this pass already found the cluster's template behind: one probe is enough
			b.mu.Unlock()
			soon(at)
			continue
		}
		if b.tried == nil {
			b.tried = map[string]podRollTry{}
		}
		b.tried[c.pod] = podRollTry{Stable: stable, At: now, Pending: true}
		b.mu.Unlock()

		res, err := s.clusterOp(context.Background(), c.cluster, control.ClusterTicket{Op: control.ClusterRollUserPod, Pod: c.pod})
		try := podRollTry{Stable: stable, At: now, Done: err == nil && res.RC == 0, Result: res.Line}
		b.mu.Lock()
		switch {
		case !try.Done:
			try.Result = clusterOpWhy(res, err)
			soon(now.Add(podRollRetry))
		case rollAnsweredAlreadyOn(res.Line):
			// the template has not moved to stable's image yet (or the pod is
			// mid-recreate): nothing rolled, probe the cluster again
			try.NoOp = true
			if b.probe == nil {
				b.probe = map[string]podRollProbeAt{}
			}
			p := b.probe[c.cluster]
			if p.Stable != stable {
				p = podRollProbeAt{Stable: stable, First: now}
			}
			p.Last = now
			b.probe[c.cluster] = p
			at, _ := b.probeWait(c.cluster, stable)
			soon(at)
		default:
			try.Rolled = true
			delete(b.probe, c.cluster) // the template moved
			soon(now.Add(podRollSettle))
		}
		b.tried[c.pod] = try
		b.mu.Unlock()
		log.Printf("fleet: pod roll %s (%s, runtime %s → stable %s): %s", c.pod, c.cluster, short(c.from), short(stable), try.Result)
		asked = append(asked, c.pod)
	}
	return asked
}

// podRollView is what the node page shows of a person's pod's image.
type podRollView struct {
	Stable string `json:"stable,omitempty"`
	// Behind is how many releases stable is past the pod's runtime: 0 = on
	// stable, -1 = its runtime is no release the ledger knows.
	Behind *int        `json:"behind,omitempty"`
	Last   *podRollTry `json:"last,omitempty"`
}

// podRollFor is host's podRollView, or nil for a machine that is not a pod.
func (s *Server) podRollFor(host, runtime string, now time.Time) *podRollView {
	if !isUserPodName(host) {
		return nil
	}
	v := &podRollView{Stable: s.podRollStableSHA()}
	b := &s.podRoll
	b.mu.Lock()
	if t, ok := b.tried[podKey(host)]; ok {
		v.Last = &t
	}
	b.mu.Unlock()
	if n, ok := s.releasesBehind(runtime, v.Stable, now); ok {
		v.Behind = &n
	}
	return v
}

// releasesBehind counts the trains published after runtime's, up to and
// including stable's; -1 when runtime is no train the ledger has. ok false
// when there is nothing to say (no runtime, no stable, no ledger).
func (s *Server) releasesBehind(runtime, stable string, now time.Time) (int, bool) {
	if !release.ValidSHA(runtime) || !release.ValidSHA(stable) || s.Store == nil {
		return 0, false
	}
	if runtime == stable {
		return 0, true
	}
	trains, err := s.Store.ReleaseTrainsSince(now.Add(-trainStatsMaxDays * 24 * time.Hour))
	if err != nil || len(trains) == 0 {
		return 0, false
	}
	from, to := -1, -1
	for i, t := range trains {
		if t.SHA == runtime {
			from = i
		}
		if t.SHA == stable {
			to = i
		}
	}
	if from < 0 || to < 0 {
		return -1, true
	}
	if to <= from {
		return 0, true
	}
	return to - from, true
}
