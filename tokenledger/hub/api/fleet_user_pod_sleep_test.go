package api

import (
	"errors"
	"sort"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/control"
)

// claude-fleet#5794: a person's pod sleeps (its Deployment at 0) once nothing
// has run there for fleet.user_pod_sleep_idle and nobody looks at it, and is
// woken by the door, a start or a schedule; asleep it is neither «gone» nor
// rolled.

// sleepRig is podRig with spares off and n live pods, each claimed by gh:<i>
// unless spare; acts is each pod's node as the sleep pass reads it, notes what
// the operator was told.
func sleepRig(t *testing.T, n int) (*harness, *fakeOps, []string, map[string]podActivity, *[]string) {
	t.Helper()
	h, ops := podRig(t)
	setHubSetting(t, h.srv, SparesKey, "off")
	var pods []string
	for i := 0; i < n; i++ {
		a, err := h.srv.Store.CreateClusterSpare(testCluster, func(string) bool { return true }, time.Now())
		if err != nil {
			t.Fatal(err)
		}
		pods = append(pods, strings.ToLower(a.Hostname))
	}
	sort.Strings(pods)
	for i, p := range pods {
		if err := h.srv.Store.SetClusterPodState(p, store.PodLive, "", time.Now()); err != nil {
			t.Fatal(err)
		}
		if err := h.srv.Store.ClaimClusterPod(p, "gh:"+string(rune('1'+i)), time.Now()); err != nil {
			t.Fatal(err)
		}
	}
	acts := map[string]podActivity{}
	var mu sync.Mutex
	h.srv.podSleepActivity = func(time.Time) map[string]podActivity {
		mu.Lock()
		defer mu.Unlock()
		out := map[string]podActivity{}
		for k, v := range acts {
			out[k] = v
		}
		return out
	}
	notes := &[]string{}
	h.srv.Notify = func(msg string) {
		mu.Lock()
		*notes = append(*notes, msg)
		mu.Unlock()
	}
	return h, ops, pods, acts, notes
}

func ip(n int) *int { return &n }

// quietAt is a node heard at at with nothing running and nobody watching.
func quietAt(at time.Time) podActivity {
	return podActivity{Online: true, At: at, Working: ip(0), Idle: ip(2), Viewers: ip(0)}
}

func sleepOf(t *testing.T, h *harness, pod string) store.ClusterPod {
	t.Helper()
	cp, err := h.srv.Store.ClusterPodOf(pod)
	if err != nil {
		t.Fatal(err)
	}
	return *cp
}

func TestUserPodSleepOffAddsNothing(t *testing.T) {
	h, ops, pods, acts, _ := sleepRig(t, 2)
	now := time.Now()
	for _, p := range pods {
		acts[p] = quietAt(now)
	}
	// default off: quiet for hours, nobody sleeps, no ticket
	for i := 0; i < 3; i++ {
		at := now.Add(time.Duration(i) * time.Hour)
		for _, p := range pods {
			acts[p] = quietAt(at)
		}
		if got := h.srv.PodSleepTick(at); got != nil {
			t.Fatalf("switch off, tick %d put %v to sleep", i, got)
		}
	}
	ops.quiet(100 * time.Millisecond)
	// nothing asleep: the door, a start and a schedule wake nothing
	if h.srv.wakeUserPod(pods[0], "connect", now) || h.srv.homeWaking("gh:1", pods[0], now) != nil ||
		h.srv.dispatchWaking("gh:1", now) != nil {
		t.Fatal("an awake pod was woken")
	}
	ops.quiet(100 * time.Millisecond)
	// a pod asleep when the switch went off is still woken
	if ok, err := h.srv.Store.SetPodAsleep(pods[1], now); err != nil || !ok {
		t.Fatal(ok, err)
	}
	if !h.srv.wakeUserPod(pods[1], "connect", now) {
		t.Fatal("a sleeping pod with the switch off was not woken")
	}
	if tk := ops.expect(control.ClusterWakeUserPod); tk.Pod != pods[1] {
		t.Fatalf("woke %s", tk.Pod)
	}
}

func TestUserPodSleepQuietOnlyThenWake(t *testing.T) {
	h, ops, pods, acts, _ := sleepRig(t, 6)
	setHubSetting(t, h.srv, UserPodSleepKey, "on")
	setHubSetting(t, h.srv, UserPodSleepIdleKey, "30")
	// pods[0] quiet · [1] a session working · [2] a person attached · [3] an
	// older node (viewers unknown) · [4] a spare · [5] its person opted out
	if err := h.srv.Store.ClaimClusterPod(pods[4], "spare:"+testCluster+":x", time.Now()); err != nil {
		t.Fatal(err)
	}
	setHubSetting(t, h.srv, UserPodSleepPrefix+"gh:6", "off")
	set := func(at time.Time) {
		for _, p := range pods {
			acts[p] = quietAt(at)
		}
		acts[pods[1]] = podActivity{Online: true, At: at, Working: ip(1), Idle: ip(0), Viewers: ip(0)}
		acts[pods[2]] = podActivity{Online: true, At: at, Working: ip(0), Idle: ip(1), Viewers: ip(1)}
		acts[pods[3]] = podActivity{Online: true, At: at, Working: ip(0), Idle: ip(1)}
	}
	t0 := time.Now()
	set(t0)
	if got := h.srv.PodSleepTick(t0); got != nil {
		t.Fatalf("the first quiet beat slept %v", got)
	}
	set(t0.Add(20 * time.Minute))
	if got := h.srv.PodSleepTick(t0.Add(20 * time.Minute)); got != nil {
		t.Fatalf("quiet 20 of 30 minutes slept %v", got)
	}
	t1 := t0.Add(31 * time.Minute)
	set(t1)
	if got := h.srv.PodSleepTick(t1); len(got) != 1 || got[0] != pods[0] {
		t.Fatalf("after 31 quiet minutes = %v; want [%s] alone", got, pods[0])
	}
	if tk := ops.expect(control.ClusterSleepUserPod); tk.Pod != pods[0] {
		t.Fatalf("sleep ticket for %s", tk.Pod)
	}
	ops.quiet(100 * time.Millisecond)
	if cp := sleepOf(t, h, pods[0]); cp.Sleep != store.PodAsleep || cp.SleepAt == nil {
		t.Fatalf("row after sleep = %+v", cp)
	}

	// asleep is not gone: its cluster's list leaves it out for an hour, nothing retired
	present := []string{pods[1], pods[2], pods[3], pods[4], pods[5]}
	for _, d := range []time.Duration{0, 10 * time.Minute, 20 * time.Minute, 40 * time.Minute, 70 * time.Minute} {
		if r := h.srv.observeClusterPods(testCluster, present, t1.Add(d)); r != nil {
			t.Fatalf("a sleeping pod was retired as gone: %+v", r)
		}
	}
	// and not rolled
	h.srv.podRollStable = func() string { return rollStable }
	h.srv.podRollRuntimes = func(time.Time) map[string]podRuntime {
		return map[string]podRuntime{pods[0]: {SHA: rollOld, At: time.Now()}}
	}
	if got := h.srv.PodRollTick(t1, true); got != nil {
		t.Fatalf("a sleeping pod was rolled: %v", got)
	}

	// the door wakes it: one ticket, the person told to wait, a second ask sends none
	wk := h.srv.homeWaking("gh:1", pods[0], t1.Add(time.Hour))
	if wk == nil || wk.Machine != pods[0] || wk.Stuck || wk.Reason != podWakingWord {
		t.Fatalf("homeWaking = %+v", wk)
	}
	if tk := ops.expect(control.ClusterWakeUserPod); tk.Pod != pods[0] {
		t.Fatalf("wake ticket for %s", tk.Pod)
	}
	if !h.srv.wakeUserPod(pods[0], "dispatch", t1.Add(time.Hour)) {
		t.Fatal("a waking pod read as awake")
	}
	ops.quiet(100 * time.Millisecond)
	// a start meanwhile is told to come back
	var ff *FleetFault
	if err := h.srv.dispatchWaking("gh:1", t1.Add(time.Hour)); !errors.As(err, &ff) || ff.Code != "WAKING" {
		t.Fatalf("dispatchWaking = %v", err)
	}
	ops.quiet(100 * time.Millisecond)
	// its node heard after the wake: awake, the latency booked
	cp := sleepOf(t, h, pods[0])
	up := cp.WakeAt.Add(42 * time.Second)
	set(up) // every node still beating; pods[0] quiet
	h.srv.PodSleepTick(up)
	if cp := sleepOf(t, h, pods[0]); cp.Sleep != "" {
		t.Fatalf("heard after the wake, still %q", cp.Sleep)
	}
	v, err := h.srv.podSleepView(up)
	if err != nil {
		t.Fatal(err)
	}
	if v.Total != 6 || v.Awake != 6 || v.Wakes.Count != 1 || v.Wakes.Ready != 1 || v.Wakes.P50Secs == nil {
		t.Fatalf("view = %+v", v)
	}
	if w := v.Wakes; w.Count == 1 && w.P50Secs != nil && *w.P50Secs < 40 {
		t.Fatalf("wake latency %v; want ~42s", *w.P50Secs)
	}
	// and its quiet clock starts again: not back to sleep on the next beat
	if got := h.srv.PodSleepTick(up.Add(time.Minute)); got != nil {
		t.Fatalf("slept again a minute after waking: %v", got)
	}
}

func TestUserPodSleepTicketFailsStaysAwake(t *testing.T) {
	h, ops, pods, acts, _ := sleepRig(t, 1)
	setHubSetting(t, h.srv, UserPodSleepKey, "on")
	setHubSetting(t, h.srv, UserPodSleepIdleKey, "5")
	ops.mu.Lock()
	ops.rc = 1
	ops.mu.Unlock()
	t0 := time.Now()
	acts[pods[0]] = quietAt(t0)
	h.srv.PodSleepTick(t0)
	t1 := t0.Add(6 * time.Minute)
	acts[pods[0]] = quietAt(t1)
	if got := h.srv.PodSleepTick(t1); got != nil {
		t.Fatalf("a refused ticket counted as asleep: %v", got)
	}
	ops.expect(control.ClusterSleepUserPod)
	if cp := sleepOf(t, h, pods[0]); cp.Sleep != "" {
		t.Fatalf("row after a refused sleep = %q; want awake", cp.Sleep)
	}
	// not asked again before podSleepRetry, asked again after (and it holds)
	ops.mu.Lock()
	ops.rc = 0
	ops.mu.Unlock()
	for _, d := range []time.Duration{7 * time.Minute, 13 * time.Minute} {
		acts[pods[0]] = quietAt(t0.Add(d))
		h.srv.PodSleepTick(t0.Add(d))
	}
	ops.quiet(100 * time.Millisecond)
	late := t1.Add(podSleepRetry + time.Minute)
	acts[pods[0]] = quietAt(late)
	if got := h.srv.PodSleepTick(late); len(got) != 1 {
		t.Fatalf("past podSleepRetry = %v", got)
	}
	ops.expect(control.ClusterSleepUserPod)
}

func TestUserPodWakeResentAndAlertedOnce(t *testing.T) {
	h, ops, pods, acts, notes := sleepRig(t, 1)
	setHubSetting(t, h.srv, UserPodWakeAlertKey, "3")
	t0 := time.Now()
	if ok, _ := h.srv.Store.SetPodAsleep(pods[0], t0); !ok {
		t.Fatal("not asleep")
	}
	ops.mu.Lock()
	ops.rc = 1 // the cluster cannot take it
	ops.mu.Unlock()
	if !h.srv.wakeUserPod(pods[0], "connect", t0) {
		t.Fatal("not waking")
	}
	ops.expect(control.ClusterWakeUserPod)
	waitFor(t, 3*time.Second, "the first wake booked", func() bool {
		h.srv.podSleep.mu.Lock()
		defer h.srv.podSleep.mu.Unlock()
		return !h.srv.podSleep.wakeSent[pods[0]].IsZero()
	})
	acts[pods[0]] = podActivity{} // no node
	cp := sleepOf(t, h, pods[0])
	at := cp.WakeAt.Add(30 * time.Second)
	h.srv.PodSleepTick(at)
	ops.quiet(100 * time.Millisecond) // within podWakeResend
	at = cp.WakeAt.Add(podWakeResend + 10*time.Second)
	h.srv.PodSleepTick(at)
	ops.expect(control.ClusterWakeUserPod) // sent again
	if len(*notes) != 0 {
		t.Fatalf("alerted before the line: %v", *notes)
	}
	// past the alert line: the person reads it, the operator is told once
	stuck := cp.WakeAt.Add(4 * time.Minute)
	if wk := h.srv.homeWaking("gh:1", pods[0], stuck); wk == nil || !wk.Stuck || wk.Reason != podStuckWord {
		t.Fatalf("homeWaking past the line = %+v", wk)
	}
	h.srv.PodSleepTick(stuck)
	h.srv.PodSleepTick(stuck.Add(2 * time.Minute))
	if len(*notes) != 1 || !strings.Contains((*notes)[0], pods[0]) {
		t.Fatalf("operator told %d times: %v", len(*notes), *notes)
	}
}

func TestUserPodSleepScheduleWakesAndHolds(t *testing.T) {
	h, ops, pods, acts, _ := sleepRig(t, 1)
	setHubSetting(t, h.srv, UserPodSleepKey, "on")
	setHubSetting(t, h.srv, UserPodSleepIdleKey, "5")
	// a schedule due every minute on the pod: it never sleeps
	h.srv.podSleepDue = func(time.Time) map[string]time.Time {
		return map[string]time.Time{pods[0]: time.Now().Add(time.Minute)}
	}
	t0 := time.Now()
	for _, d := range []time.Duration{0, 6 * time.Minute, 12 * time.Minute} {
		acts[pods[0]] = quietAt(t0.Add(d))
		if got := h.srv.PodSleepTick(t0.Add(d)); got != nil {
			t.Fatalf("slept with a schedule due: %v", got)
		}
	}
	ops.quiet(100 * time.Millisecond)
	// asleep with one due within podScheduleWake: woken
	if ok, _ := h.srv.Store.SetPodAsleep(pods[0], t0); !ok {
		t.Fatal("not asleep")
	}
	h.srv.PodSleepTick(time.Now())
	if tk := ops.expect(control.ClusterWakeUserPod); tk.Pod != pods[0] {
		t.Fatalf("woke %s", tk.Pod)
	}
	if cp := sleepOf(t, h, pods[0]); cp.WakeWhy != "schedule" {
		t.Fatalf("wake why = %q", cp.WakeWhy)
	}
}

// 2026-12-03: a pod runs only while there is work. One the hub has not heard
// for podSilentSleep (never came up, crash-looping) sleeps too; one heard
// working, or silent only briefly, does not; the idle may be one minute.
func TestUserPodSleepSilentPodSleeps(t *testing.T) {
	h, ops, pods, acts, _ := sleepRig(t, 3)
	setHubSetting(t, h.srv, UserPodSleepKey, "on")
	setHubSetting(t, h.srv, UserPodSleepIdleKey, "1")
	if got := h.srv.podSleepIdle(); got != time.Minute {
		t.Fatalf("idle 1 read as %s", got)
	}
	t0 := time.Now()
	// pods[0] never heard · [1] heard working · [2] quiet
	set := func(at time.Time) {
		delete(acts, pods[0])
		acts[pods[1]] = podActivity{Online: true, At: at, Working: ip(1), Idle: ip(0), Viewers: ip(0)}
		acts[pods[2]] = quietAt(at)
	}
	set(t0)
	h.srv.PodSleepTick(t0)
	t1 := t0.Add(2 * time.Minute)
	set(t1)
	if got := h.srv.PodSleepTick(t1); len(got) != 1 || got[0] != pods[2] {
		t.Fatalf("after 2 minutes = %v; want the quiet one [%s] alone (silent waits %s)", got, pods[2], podSilentSleep)
	}
	ops.expect(control.ClusterSleepUserPod)
	ops.quiet(100 * time.Millisecond)
	t2 := t0.Add(podSilentSleep + time.Minute)
	set(t2)
	if got := h.srv.PodSleepTick(t2); len(got) != 1 || got[0] != pods[0] {
		t.Fatalf("after %s silent = %v; want [%s] alone (the working one stays)", podSilentSleep, got, pods[0])
	}
	if tk := ops.expect(control.ClusterSleepUserPod); tk.Pod != pods[0] {
		t.Fatalf("sleep ticket for %s", tk.Pod)
	}
}

// A hub restart (a release every ~20 minutes, 2026-12-03) forgets the quiet
// clocks; a silent pod's clock is its last beat, so one pass after a restart
// still puts a pod silent for 15 minutes to sleep, and says why the rest stay.
func TestUserPodSleepSilentSurvivesRestart(t *testing.T) {
	h, ops, pods, acts, _ := sleepRig(t, 2)
	setHubSetting(t, h.srv, UserPodSleepKey, "on")
	setHubSetting(t, h.srv, UserPodSleepIdleKey, "1")
	now := time.Now().Add(time.Hour)
	acts[pods[0]] = podActivity{Online: false, At: now.Add(-podSilentSleep - time.Minute)}
	acts[pods[1]] = podActivity{Online: true, At: now, Working: ip(0), Idle: ip(1)} // viewers unknown
	if got := h.srv.PodSleepTick(now); len(got) != 1 || got[0] != pods[0] {
		t.Fatalf("first pass after a restart = %v; want [%s]", got, pods[0])
	}
	ops.expect(control.ClusterSleepUserPod)
	if hold := h.srv.podHold(pods[1]); hold != "viewers unknown" {
		t.Fatalf("hold of a pod with no viewers count = %q", hold)
	}
}

// 2026-12-03: a runtime that counts the home shell as a worker sends no
// census for a pod with no session at all; such a pod reads as a census of
// nothing and sleeps, while one with a real session (or no inventory) stays.
func TestUserPodSleepSessionlessNoCensusSleeps(t *testing.T) {
	h, ops, pods, acts, _ := sleepRig(t, 3)
	setHubSetting(t, h.srv, UserPodSleepKey, "on")
	setHubSetting(t, h.srv, UserPodSleepIdleKey, "1")
	workersOn(t, h, pods[0], `[{"key":null,"state":"unknown"}]`)                                  // home shell only
	workersOn(t, h, pods[1], `[{"key":null,"state":"unknown"},{"key":"issue-1","state":"idle"}]`) // a session
	// pods[2]: no inventory at all
	t0 := time.Now()
	set := func(at time.Time) {
		for _, p := range pods {
			acts[p] = podActivity{Online: true, At: at} // no census
		}
	}
	set(t0)
	h.srv.PodSleepTick(t0)
	t1 := t0.Add(2 * time.Minute)
	set(t1)
	if got := h.srv.PodSleepTick(t1); len(got) != 1 || got[0] != pods[0] {
		t.Fatalf("no census, 2 quiet minutes = %v; want the sessionless [%s] alone", got, pods[0])
	}
	ops.expect(control.ClusterSleepUserPod)
	if hold := h.srv.podHold(pods[1]); hold != "no census" {
		t.Fatalf("a pod with a session and no census: hold %q", hold)
	}
}
