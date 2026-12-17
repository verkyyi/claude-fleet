package api

import (
	"context"
	"encoding/json"
	"fmt"
	"log"
	"math"
	"net/http"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/control"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/schedule"
)

// A person's pod runs only while there is work (claude-fleet#5794).
//
// Every person's pod used to run around the clock (Deployment replicas 1), so
// the cluster had to hold everybody at once (#5793: one node, ~10 pods, 17
// waiting). Now the hub scales a pod to 0 when nothing has run there for a
// while, and back to 1 when its person — or their work — comes back. The road
// is the roll's (#4174): the hub signs a ticket, fleet-ops carries it, the
// provisioner patches the Deployment's spec.replicas and nothing else.
//
//   - Sleep: a claimed pod (never a spare), its node online with a fresh beat
//     whose park census says no session working (a session watched, a
//     background job, a schedule or MCP run in flight are all working ones),
//     none still being sampled and no person's tmux client attached
//     (ParkMetrics.Viewers — read only in a person's pod; unknown never
//     sleeps), no live work in its inventory either (podBusy), no schedule of
//     it due within podScheduleKeep, not rolling, and not opted out
//     (fleet.user_pod_sleep.<principal> = off) — all of it for
//     fleet.user_pod_sleep_idle on end. The quiet clock is in memory: a
//     restart starts it again, later, never sooner.
//   - Wake: one road, wakeUserPod — the door (`fleet` asking /v1/fleet/home
//     or a jump arrival at the door), a start the pod would take
//     (pickNode → WAKING, retried by the client), a schedule due within
//     podScheduleWake (the node stays the only clock), or POST
//     UserPodsWakePath. The sessions come back as after a roll: the
//     Deployment is Recreated and restore reopens them (parked ones parked).
//   - Waking is done when the pod's node is heard after the wake; a ticket that
//     failed is sent again every podWakeResend; past fleet.user_pod_wake_alert
//     the person is told the cluster is full and the operator is alerted once
//     (whether the pod is Pending is #5793's reading, not this one's).
//   - A pod asleep or waking is not «gone» (fleet_cluster_pod_gone.go) and not
//     «lost» (node_lost), and is rolled once it is up again.
//
// fleet.user_pod_sleep off (the default) puts nobody to sleep; a pod already
// asleep is still woken by every road above (TestUserPodSleepOffAddsNothing).

const (
	// UserPodSleepKey turns the sleep pass on.
	UserPodSleepKey = "fleet.user_pod_sleep"
	// UserPodSleepIdleKey is the minutes of quiet before a pod sleeps.
	UserPodSleepIdleKey = "fleet.user_pod_sleep_idle"
	// UserPodWakeAlertKey is the minutes a wake may take before the person is
	// told the cluster is full and the operator is alerted.
	UserPodWakeAlertKey = "fleet.user_pod_wake_alert"
	// UserPodSleepPrefix + <principal> = off keeps that person's pods awake.
	UserPodSleepPrefix = "fleet.user_pod_sleep."
	// UserPodsWakePath wakes a person's pods (POST {principal}); UserPodsSleepPath
	// is the operator's view of who sleeps and how long wakes take.
	UserPodsWakePath  = "/v1/fleet/user-pods/wake"
	UserPodsSleepPath = "/v1/fleet/user-pods/sleep"
)

// The words a person reads while their pod comes back.
const (
	podWakingWord = "正在唤醒你的机器（约 30 秒）"
	podStuckWord  = "集群已满，你的机器正在排队启动，已通知管理员"
)

// Variables so tests can move them.
var (
	podWakeResend    = time.Minute      // a waking pod's ticket is sent again this often
	podSleepRetry    = time.Hour        // a sleep ticket that failed waits this long
	podScheduleKeep  = 10 * time.Minute // no sleep with a schedule due this soon
	podScheduleWake  = 3 * time.Minute  // a sleeping pod wakes this long before its schedule
	podActivityFresh = 3 * time.Minute  // a census older than this says nothing
	// podSilentSleep: a pod the hub has not heard for this long — it never
	// came up, or it crash-loops — with no live work booked for it sleeps
	// too (the operator's word, 2026-12-03: a pod runs only while there is
	// work; a silent one only holds the node). A waking pod is never judged
	// here (PodWaking has its own road).
	podSilentSleep = 15 * time.Minute
	podWakeKeep    = 30 * 24 * time.Hour
)

// podActivity is what the sleep pass reads of one pod's node.
type podActivity struct {
	Online  bool
	At      time.Time // its newest beat
	Working *int
	Idle    *int
	Viewers *int
	// Watched: of Working, the sessions counted only because a person's
	// client is on their window (park_metrics.idle_reasons["watched"]).
	Watched int
	// Background: of Working, the sessions counted only because a background
	// job runs beside an ended turn (idle_reasons["background"]). Work for
	// sleep (scaling to 0 kills it), not for the pod channel: a switch keeps
	// the container, tmux and every session's processes.
	Background int
	// LastInput: a person's newest input to the pod (park_metrics.last_input;
	// the zero time = known, none yet); nil = a census from before it.
	LastInput *time.Time
}

// fillSessionless gives a pod with no census (ParkMetrics absent) a census
// of nothing when its inventory holds no agent session at all — only the
// home shell or another non-session window (state "unknown"). A runtime
// before the fix counts the home window as a worker without a park cell and
// so sends no census for exactly the pods that have nothing to do; read as
// "no census" they never slept (prod 2026-12-03: 15 of 19 awake pods).
// Viewers are taken as 0: a person on a home shell is not work.
func (s *Server) fillSessionless(acts map[string]podActivity) {
	rows, err := s.Store.Fleets()
	if err != nil {
		return
	}
	seen := map[string]bool{}
	empty := map[string]bool{}
	for _, r := range rows {
		if !r.Present || !isUserPodName(r.Hostname) {
			continue
		}
		k := podKey(r.Hostname)
		var ws []podWorker
		if json.Unmarshal([]byte(r.WorkersJSON), &ws) != nil {
			seen[k], empty[k] = true, false
			continue
		}
		none := !seen[k] || empty[k]
		for _, w := range ws {
			if w.State != "" && w.State != "unknown" {
				none = false
			}
		}
		seen[k], empty[k] = true, none
	}
	for k, a := range acts {
		if !empty[k] || a.Working != nil || a.Idle != nil || !a.Online {
			continue
		}
		zero := 0
		a.Working, a.Idle, a.Viewers = &zero, &zero, &zero
		acts[k] = a
	}
}

// silent says the hub has no fresh word from the pod at all.
func (a podActivity) silent(now time.Time) bool {
	return !a.Online || a.At.IsZero() || now.Sub(a.At) > podActivityFresh
}

// why names what keeps a heard pod from reading quiet.
func (a podActivity) why() string {
	switch {
	case a.Working == nil || a.Idle == nil:
		return "no census"
	case *a.Working > 0:
		return "working"
	case a.Viewers == nil:
		return "viewers unknown"
	case *a.Viewers > 0:
		return "attached"
	}
	return "working"
}

// quiet says nobody works on the pod and nobody looks at it.
func (a podActivity) quiet(now time.Time) bool {
	return a.Online && now.Sub(a.At) <= podActivityFresh && a.Working != nil && *a.Working == 0 &&
		a.Idle != nil && a.Viewers != nil && *a.Viewers == 0
}

// podSleepBook is the sleep pass's memory (in memory: a restart only delays).
type podSleepBook struct {
	mu        sync.Mutex
	quietFrom map[string]time.Time // pod → since when it has read quiet
	failed    map[string]time.Time // pod → its last sleep ticket that failed
	wakeSent  map[string]time.Time // pod → its last wake ticket sent
	holds     map[string]string    // pod → why the last pass kept it awake ("" = counting down)
	saidAt    time.Time            // the last hold summary logged
	running   atomic.Bool
}

func (s *Server) podSleepOn() bool {
	return s.Fleet && s.Store != nil && s.accountKey != nil && s.setting(UserPodSleepKey) == "on"
}

func (s *Server) podSleepIdle() time.Duration {
	if n, err := strconv.Atoi(strings.TrimSpace(s.setting(UserPodSleepIdleKey))); err == nil && n >= 1 && n <= 1440 {
		return time.Duration(n) * time.Minute
	}
	return 30 * time.Minute
}

func (s *Server) podWakeAlert() time.Duration {
	if n, err := strconv.Atoi(strings.TrimSpace(s.setting(UserPodWakeAlertKey))); err == nil && n >= 1 && n <= 60 {
		return time.Duration(n) * time.Minute
	}
	return 3 * time.Minute
}

// podActivities is every person pod's node as the roster reads it.
func (s *Server) podActivities(now time.Time) map[string]podActivity {
	if s.podSleepActivity != nil {
		return s.podSleepActivity(now)
	}
	snap, err := s.Nodes(now)
	if err != nil {
		log.Printf("fleet: pod sleep: roster: %v", err)
		return nil
	}
	out := map[string]podActivity{}
	for _, m := range snap.Machines {
		if !isUserPodName(m.Hostname) {
			continue
		}
		a := podActivity{Online: m.Online > 0 && m.LastHeartbeat != nil}
		if m.LastHeartbeat != nil {
			a.At = *m.LastHeartbeat
		}
		a.census(m.ParkMetrics)
		out[podKey(m.Hostname)] = a
	}
	return out
}

// census reads a pod node's park census (nil = none: the fields stay nil).
func (a *podActivity) census(p *control.ParkMetrics) {
	if p == nil {
		return
	}
	a.Working, a.Idle, a.Viewers = p.SessionsWorking, p.SessionsIdle, p.Viewers
	a.Watched = p.IdleReasons["watched"]
	a.Background = p.IdleReasons["background"]
	if p.LastInput != nil {
		var at time.Time // 0: known, no input yet
		if v := *p.LastInput; v > 0 && !math.IsInf(v, 0) && !math.IsNaN(v) {
			sec := int64(v)
			at = time.Unix(sec, int64((v-float64(sec))*1e9))
		}
		a.LastInput = &at
	}
}

// podRolling says a roll of pod is in flight (fleet_user_pod_roll.go).
func (s *Server) podRolling(pod string, now time.Time) bool {
	b := &s.podRoll
	b.mu.Lock()
	defer b.mu.Unlock()
	t, ok := b.tried[pod]
	return ok && (t.Pending || (t.Rolled && now.Sub(t.At) < podRollSettle))
}

// podSchedulesDue maps each pod to its soonest schedule run after now.
func (s *Server) podSchedulesDue(now time.Time) map[string]time.Time {
	if s.podSleepDue != nil {
		return s.podSleepDue(now)
	}
	out := map[string]time.Time{}
	rows, err := s.Store.PodSchedules()
	if err != nil {
		log.Printf("fleet: pod sleep: schedules: %v", err)
		return out
	}
	for _, r := range rows {
		if !r.Spec.Enabled || r.Spec.Deleted || !isUserPodName(r.Hostname) {
			continue
		}
		next, err := schedule.Preview(r.Spec, now)
		if err != nil || next.IsZero() {
			continue
		}
		k := podKey(r.Hostname)
		if at, ok := out[k]; !ok || next.Before(at) {
			out[k] = next
		}
	}
	return out
}

// sleepingPods names the pods asleep or waking (nil on a read error).
func (s *Server) sleepingPods() map[string]string {
	if s.Store == nil {
		return nil
	}
	pods, err := s.Store.ClusterPods("")
	if err != nil {
		return nil
	}
	out := map[string]string{}
	for _, p := range pods {
		if p.Held() && p.Sleep != "" {
			out[p.Pod] = p.Sleep
		}
	}
	return out
}

// wakeUserPod asks pod back up: true when it is waking (now or already),
// false when it is awake. The ticket goes in the background; a ticket that
// fails is sent again by the sleep pass.
func (s *Server) wakeUserPod(pod, why string, now time.Time) bool {
	if s.Store == nil || s.taskProfile() {
		return false
	}
	cp, err := s.Store.ClusterPodOf(pod)
	if err != nil || !cp.Held() {
		return false
	}
	if s.taskRunnerOnly(cp.PrincipalID) {
		// fleet.task_runner=all (P2): the runner holds this person; their
		// old pod stays asleep until it is retired
		return false
	}
	switch cp.Sleep {
	case "":
		return false
	case store.PodWaking:
		return true
	}
	moved, err := s.Store.SetPodWaking(cp.Pod, why, now)
	if err != nil {
		log.Printf("fleet: pod wake %s (%s): %v", cp.Pod, why, err)
		return false
	}
	if moved {
		log.Printf("fleet: pod wake %s (%s)", cp.Pod, why)
		go s.sendPodWake(cp.Cluster, cp.Pod, time.Now())
	}
	return true
}

// sendPodWake sends one wake ticket and books it.
func (s *Server) sendPodWake(cluster, pod string, now time.Time) {
	b := &s.podSleep
	b.mu.Lock()
	if b.wakeSent == nil {
		b.wakeSent = map[string]time.Time{}
	}
	b.wakeSent[pod] = now
	b.mu.Unlock()
	if s.accountKey == nil {
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), time.Minute)
	defer cancel()
	res, err := s.clusterOp(ctx, cluster, control.ClusterTicket{Op: control.ClusterWakeUserPod, Pod: pod})
	if err != nil || res.RC != 0 {
		log.Printf("fleet: pod wake %s (%s): ticket: %s — sent again in %s", pod, cluster, clusterOpWhy(res, err), podWakeResend)
		return
	}
	log.Printf("fleet: pod wake %s (%s): %s", pod, cluster, res.Line)
}

// personPods is person's standing pods.
func (s *Server) personPods(person string) []store.ClusterPod {
	if s.Store == nil || person == "" {
		return nil
	}
	pods, err := s.Store.ClusterPods("")
	if err != nil {
		return nil
	}
	var out []store.ClusterPod
	for _, p := range pods {
		if p.Held() && p.PrincipalID == person {
			out = append(out, p)
		}
	}
	return out
}

// wakePersonPods wakes every pod of person that sleeps (only target when it
// is one of them) and names the ones now waking.
func (s *Server) wakePersonPods(person, only, why string, now time.Time) []store.ClusterPod {
	var out []store.ClusterPod
	for _, p := range s.personPods(person) {
		if p.Sleep == "" || (only != "" && !sameMachine(p.Pod, only)) {
			continue
		}
		if s.wakeUserPod(p.Pod, why, now) {
			if fresh, err := s.Store.ClusterPodOf(p.Pod); err == nil {
				p = *fresh
			}
			out = append(out, p)
		}
	}
	return out
}

// podWakeStuck says a waking pod has taken past the alert line.
func (s *Server) podWakeStuck(p store.ClusterPod, now time.Time) bool {
	return p.Sleep == store.PodWaking && p.WakeAt != nil && now.Sub(*p.WakeAt) >= s.podWakeAlert()
}

// HomeWaking is the home pick's word that the person's machine is coming
// back (claude-fleet#5794): the client says Reason and asks again.
type HomeWaking struct {
	Machine string     `json:"machine"`
	Since   *time.Time `json:"since,omitempty"`
	ETASecs int        `json:"eta_secs"`
	Stuck   bool       `json:"stuck,omitempty"`
	Reason  string     `json:"reason"`
}

// homeWaking wakes pid's home pod when it sleeps; nil when it is up.
func (s *Server) homeWaking(pid, home string, now time.Time) *HomeWaking {
	if !isUserPodName(home) {
		return nil
	}
	for _, p := range s.wakePersonPods(pid, home, "connect", now) {
		w := &HomeWaking{Machine: p.Pod, Since: p.WakeAt, ETASecs: 30, Reason: podWakingWord}
		if s.podWakeStuck(p, now) {
			w.Stuck, w.Reason = true, podStuckWord
		}
		return w
	}
	return nil
}

// dispatchWaking is the fault a start gets while the person's pod comes
// back: nil when none of their pods sleeps.
func (s *Server) dispatchWaking(person string, now time.Time) error {
	waking := s.wakePersonPods(person, "", "dispatch", now)
	if len(waking) == 0 {
		return nil
	}
	word := podWakingWord + "，稍后会自动重试"
	for _, p := range waking {
		if s.podWakeStuck(p, now) {
			word = podStuckWord
		}
	}
	return fault("WAKING", word)
}

// PodSleepTick is one pass at now: waking pods are closed or asked again,
// sleeping pods with a schedule due are woken, and — with the switch on —
// quiet pods go to sleep. It returns the pods it put to sleep.
func (s *Server) PodSleepTick(now time.Time) []string {
	if !s.Fleet || s.Store == nil || s.accountKey == nil || s.taskProfile() {
		return nil
	}
	b := &s.podSleep
	if !b.running.CompareAndSwap(false, true) {
		return nil
	}
	defer b.running.Store(false)
	var pods []store.ClusterPod
	for _, cluster := range s.clusters() {
		ps, err := s.Store.ClusterPods(cluster)
		if err != nil {
			log.Printf("fleet: pod sleep: %s: %v", cluster, err)
			continue
		}
		for _, p := range ps {
			if p.State == store.PodLive {
				pods = append(pods, p)
			}
		}
	}
	if len(pods) == 0 {
		return nil
	}
	acts := s.podActivities(now)
	if acts == nil {
		return nil
	}
	s.fillSessionless(acts)
	due := s.podSchedulesDue(now)
	on := s.podSleepOn()
	var busy map[string]bool
	var slept []string
	idle := s.podSleepIdle()
	for _, p := range pods {
		a := acts[p.Pod]
		switch p.Sleep {
		case store.PodWaking, store.PodAsleep:
			b.mu.Lock()
			delete(b.holds, p.Pod) // the summary counts awake pods only
			b.mu.Unlock()
		}
		switch p.Sleep {
		case store.PodWaking:
			s.podWakeStep(p, a, now)
			continue
		case store.PodAsleep:
			if at, ok := due[p.Pod]; ok && at.Sub(now) <= podScheduleWake {
				s.wakeUserPod(p.Pod, "schedule", now)
			}
			continue
		}
		b.mu.Lock()
		if b.quietFrom == nil {
			b.quietFrom, b.failed = map[string]time.Time{}, map[string]time.Time{}
		}
		from, had := b.quietFrom[p.Pod]
		failed := b.failed[p.Pod]
		b.mu.Unlock()
		hold, silent := "", false
		switch {
		case !on:
			hold = "off"
		case p.PrincipalID == "" || strings.HasPrefix(p.PrincipalID, "spare:"):
			hold = "spare"
		case s.setting(UserPodSleepPrefix+p.PrincipalID) == "off":
			hold = "opted out"
		case a.silent(now):
			silent = true
		case !a.quiet(now):
			hold = a.why()
		case s.podRolling(p.Pod, now):
			hold = "rolling"
		}
		if hold == "" && silent && s.podRolling(p.Pod, now) {
			hold = "rolling" // a pod being Recreated is silent for a while
		}
		if hold == "" {
			if at, ok := due[p.Pod]; ok && at.Sub(now) <= podScheduleKeep {
				hold = "schedule"
			}
		}
		if hold == "" {
			if busy == nil {
				if busy = s.busyPods(); busy == nil {
					return slept
				}
			}
			if busy[p.Pod] {
				hold = "working"
			}
		}
		b.mu.Lock()
		switch {
		case hold != "":
			delete(b.quietFrom, p.Pod)
		case !had:
			b.quietFrom[p.Pod] = now
		}
		if b.holds == nil {
			b.holds = map[string]string{}
		}
		b.holds[p.Pod] = hold
		if hold == "" && silent {
			b.holds[p.Pod] = "silent"
		}
		b.mu.Unlock()
		need := idle
		if silent {
			// the silence is measured from the pod's last beat (kept in the
			// store, so a hub restart — a release every 20 minutes — does not
			// start it again); never heard: from its row's last change
			if need < podSilentSleep {
				need = podSilentSleep
			}
			had, from = true, a.At
			if from.IsZero() {
				from = p.UpdatedAt
			}
		}
		if hold != "" || !had || now.Sub(from) < need || (!failed.IsZero() && now.Sub(failed) < podSleepRetry) {
			continue
		}
		if s.putPodToSleep(p, now) {
			slept = append(slept, p.Pod)
		}
	}
	s.sayPodHolds(now)
	if err := s.Store.PrunePodWakes(now.Add(-podWakeKeep)); err != nil {
		log.Printf("fleet: pod sleep: prune wakes: %v", err)
	}
	return slept
}

// putPodToSleep claims the pod's row and sends its sleep ticket; a ticket
// that fails puts the row back and waits podSleepRetry.
func (s *Server) putPodToSleep(p store.ClusterPod, now time.Time) bool {
	moved, err := s.Store.SetPodAsleep(p.Pod, now)
	if err != nil || !moved {
		return false
	}
	ctx, cancel := context.WithTimeout(context.Background(), time.Minute)
	defer cancel()
	res, err := s.clusterOp(ctx, p.Cluster, control.ClusterTicket{Op: control.ClusterSleepUserPod, Pod: p.Pod})
	b := &s.podSleep
	b.mu.Lock()
	delete(b.quietFrom, p.Pod)
	b.mu.Unlock()
	if err != nil || res.RC != 0 {
		why := clusterOpWhy(res, err)
		if uerr := s.Store.UndoPodAsleep(p.Pod, now); uerr != nil {
			log.Printf("fleet: pod sleep %s: put back awake: %v", p.Pod, uerr)
		}
		b.mu.Lock()
		b.failed[p.Pod] = now
		b.mu.Unlock()
		log.Printf("fleet: pod sleep %s (%s): %s — asked again in %s", p.Pod, p.Cluster, why, podSleepRetry)
		return false
	}
	log.Printf("fleet: pod sleep %s (%s, quiet for %s): %s", p.Pod, p.Cluster, s.podSleepIdle(), res.Line)
	return true
}

// podWakeStep moves one waking pod on: up (heard after the wake) closes it;
// otherwise the ticket is sent again and, once past the alert line, the
// operator is told once.
func (s *Server) podWakeStep(p store.ClusterPod, a podActivity, now time.Time) {
	if p.WakeAt == nil {
		return
	}
	if a.Online && a.At.After(*p.WakeAt) {
		w, err := s.Store.SetPodAwake(p.Pod, now)
		if err != nil {
			log.Printf("fleet: pod wake %s: close: %v", p.Pod, err)
		} else if w != nil && w.ReadyAt != nil {
			log.Printf("fleet: pod wake %s (%s): up in %s", p.Pod, w.Why, w.ReadyAt.Sub(w.AskedAt).Round(time.Second))
		}
		return
	}
	b := &s.podSleep
	b.mu.Lock()
	sent := b.wakeSent[p.Pod]
	b.mu.Unlock()
	if now.Sub(sent) >= podWakeResend {
		s.sendPodWake(p.Cluster, p.Pod, now)
	}
	if now.Sub(*p.WakeAt) >= s.podWakeAlert() {
		if first, err := s.Store.MarkPodWakeAlerted(p.Pod, *p.WakeAt); err == nil && first {
			who := p.PrincipalID
			s.notify(fmt.Sprintf("集群 %s：%s 的 pod %s 唤醒 %s 了还没起来（%s 发起）——多半是集群满了、pod 在排队（见 #5793）。人这边看到的是「%s」。",
				p.Cluster, who, p.Pod, now.Sub(*p.WakeAt).Round(time.Second), p.WakeWhy, podStuckWord))
		}
	}
}

// sayPodHolds logs, at most every 10 minutes, why awake pods stay awake —
// the one line that says whether sleep is doing anything.
func (s *Server) sayPodHolds(now time.Time) {
	b := &s.podSleep
	b.mu.Lock()
	defer b.mu.Unlock()
	if len(b.holds) == 0 || now.Sub(b.saidAt) < 10*time.Minute {
		return
	}
	b.saidAt = now
	n := map[string]int{}
	for _, h := range b.holds {
		if h == "" {
			h = "counting down"
		}
		n[h]++
	}
	keys := make([]string, 0, len(n))
	for k := range n {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	parts := make([]string, 0, len(keys))
	for _, k := range keys {
		parts = append(parts, fmt.Sprintf("%s %d", k, n[k]))
	}
	log.Printf("fleet: pod sleep: %d awake pods: %s", len(b.holds), strings.Join(parts, ", "))
}

// podHold is why the last pass kept a pod awake ("" unknown or counting down).
func (s *Server) podHold(pod string) string {
	b := &s.podSleep
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.holds[pod]
}

// podQuietFor is how long each pod has been quiet (the node page / view).
func (s *Server) podQuietFor(pod string, now time.Time) time.Duration {
	b := &s.podSleep
	b.mu.Lock()
	defer b.mu.Unlock()
	if at, ok := b.quietFrom[pod]; ok {
		return now.Sub(at)
	}
	return 0
}

// PodSleepView is UserPodsSleepPath's answer.
type PodSleepView struct {
	On      bool           `json:"on"`
	IdleMin int            `json:"idle_minutes"`
	Total   int            `json:"total"`
	Awake   int            `json:"awake"`
	Asleep  int            `json:"asleep"`
	Waking  int            `json:"waking"`
	Pods    []PodSleepPod  `json:"pods"`
	Wakes   PodWakeLatency `json:"wakes"`
}

// PodSleepPod is one pod's line.
type PodSleepPod struct {
	Pod       string     `json:"pod"`
	Cluster   string     `json:"cluster"`
	Principal string     `json:"principal,omitempty"`
	Sleep     string     `json:"sleep"` // awake · asleep · waking
	Since     *time.Time `json:"since,omitempty"`
	QuietSecs int        `json:"quiet_secs,omitempty"`
	Hold      string     `json:"hold,omitempty"` // why it stays awake (the alerts replica's last pass)
	WakeWhy   string     `json:"wake_why,omitempty"`
}

// PodWakeLatency is the last podWakeKeep's wakes: how many, how long they
// took (seconds, of the ones that came up), and how many crossed the alert line.
type PodWakeLatency struct {
	Count   int      `json:"count"`
	Ready   int      `json:"ready"`
	P50Secs *float64 `json:"p50_secs"`
	P95Secs *float64 `json:"p95_secs"`
	Alerted int      `json:"alerted"`
	Days    int      `json:"days"`
}

// podSleepView is the operator's view at now.
func (s *Server) podSleepView(now time.Time) (PodSleepView, error) {
	v := PodSleepView{On: s.podSleepOn(), IdleMin: int(s.podSleepIdle() / time.Minute), Pods: []PodSleepPod{}}
	for _, cluster := range s.clusters() {
		pods, err := s.Store.ClusterPods(cluster)
		if err != nil {
			return v, err
		}
		for _, p := range pods {
			if p.State != store.PodLive {
				continue
			}
			line := PodSleepPod{Pod: p.Pod, Cluster: p.Cluster, Principal: p.PrincipalID, Sleep: "awake", WakeWhy: p.WakeWhy,
				Hold: s.podHold(p.Pod)}
			v.Total++
			switch p.Sleep {
			case store.PodAsleep:
				v.Asleep++
				line.Sleep, line.Since = "asleep", p.SleepAt
			case store.PodWaking:
				v.Waking++
				line.Sleep, line.Since = "waking", p.WakeAt
			default:
				v.Awake++
				line.QuietSecs = int(s.podQuietFor(p.Pod, now) / time.Second)
			}
			v.Pods = append(v.Pods, line)
		}
	}
	days := 7
	wakes, err := s.Store.PodWakes(now.Add(-time.Duration(days) * 24 * time.Hour))
	if err != nil {
		return v, err
	}
	var took []float64
	for _, w := range wakes {
		v.Wakes.Count++
		if w.Alerted {
			v.Wakes.Alerted++
		}
		if w.ReadyAt != nil {
			took = append(took, w.ReadyAt.Sub(w.AskedAt).Seconds())
		}
	}
	v.Wakes.Ready, v.Wakes.Days = len(took), days
	v.Wakes.P50Secs, v.Wakes.P95Secs = percentile(took, 0.5), percentile(took, 0.95)
	return v, nil
}

// handleUserPodsSleep serves UserPodsSleepPath (the operator's).
func (s *Server) handleUserPodsSleep(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		httpError(w, http.StatusMethodNotAllowed, "GET")
		return
	}
	v, err := s.podSleepView(time.Now())
	if err != nil {
		httpError(w, http.StatusInternalServerError, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, v)
}

// handleUserPodsWake serves UserPodsWakePath: a person wakes their own pods,
// the operator anybody's (POST {"principal": …}).
func (s *Server) handleUserPodsWake(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		httpError(w, http.StatusMethodNotAllowed, "POST")
		return
	}
	var in struct {
		Principal string `json:"principal"`
	}
	_ = json.NewDecoder(http.MaxBytesReader(w, r.Body, 4096)).Decode(&in)
	who := principalOf(r.Context())
	switch {
	case who != "" && roleOf(r.Context()) == roleAdmin && in.Principal != "":
		// an admin wakes anybody's
	case who != "" && in.Principal != "" && in.Principal != who:
		httpError(w, http.StatusForbidden, "you wake only your own machine")
		return
	case who != "":
		in.Principal = who
	case in.Principal == "":
		httpError(w, http.StatusBadRequest, "principal is required")
		return
	}
	now := time.Now()
	out := []map[string]any{}
	for _, p := range s.wakePersonPods(in.Principal, "", "asked", now) {
		out = append(out, map[string]any{"pod": p.Pod, "since": p.WakeAt, "stuck": s.podWakeStuck(p, now)})
	}
	writeJSON(w, http.StatusOK, map[string]any{"waking": out})
}

// doorJumpWakes wakes the home pod of every person a door says arrived by its
// jump (the phone's direct `ssh -J`): that connection found the pod asleep,
// the next one finds it up.
func (s *Server) doorJumpWakes(host string, lines []store.EntryAudit, now time.Time) {
	if !s.isDoor(host) {
		return
	}
	seen := map[string]bool{}
	for _, l := range lines {
		if l.Kind != "jump" || l.Person == "" || seen[l.Person] {
			continue
		}
		seen[l.Person] = true
		if h, ok, err := s.Store.EntryHomeOf(l.Person); err == nil && ok && isUserPodName(h.Machine) {
			s.wakePersonPods(l.Person, h.Machine, "door", now)
		}
	}
}
