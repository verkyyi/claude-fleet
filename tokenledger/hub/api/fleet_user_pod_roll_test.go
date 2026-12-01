package api

import (
	"sort"
	"strings"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/control"
)

// claude-fleet#4174: once stable moves, a person's pod still on an older
// runtime is rolled onto the cluster's new image — every idle pod at once up to
// fleet.user_pod_roll_concurrency in flight, never one with a session working
// or asking (looked at again each tick), done only when its runtime reads
// stable, and a failed one asked again later without holding back the rest.

var (
	rollOld    = strings.Repeat("b", 40)
	rollStable = strings.Repeat("a", 40)
)

// rollRig is podRig with spares off (no create tickets in the way), n pods in
// the cluster and the seams: stable is *stable, each pod's runtime runtimes[pod].
func rollRig(t *testing.T, n int) (*harness, *fakeOps, []string, map[string]podRuntime, *string) {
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
	stable := rollStable
	rts := map[string]podRuntime{}
	h.srv.podRollStable = func() string { return stable }
	h.srv.podRollRuntimes = func(time.Time) map[string]podRuntime {
		out := map[string]podRuntime{}
		for k, v := range rts {
			out[k] = podRuntime{SHA: v.SHA, At: time.Now(), Sidecar: v.Sidecar, ImageBehind: v.ImageBehind}
		}
		return out
	}
	return h, ops, pods, rts, &stable
}

// sessionOn records one fleet on pod whose one window is in state.
func sessionOn(t *testing.T, h *harness, pod, state string) {
	t.Helper()
	if _, err := h.srv.Store.RecordFleetSnapshot("ep-"+pod, pod, "fleetu1", "m-"+pod, []store.FleetReport{{
		FleetID: "f-" + pod, Name: "fleet", State: "ok", WorkerCount: 1,
		WorkersJSON: `[{"key":"issue-1","state":"` + state + `"}]`}}, time.Now()); err != nil {
		t.Fatal(err)
	}
}

// workersOn records one fleet on pod whose windows are workers (a JSON list).
func workersOn(t *testing.T, h *harness, pod, workers string) {
	t.Helper()
	if _, err := h.srv.Store.RecordFleetSnapshot("ep-"+pod, pod, "fleetu1", "m-"+pod, []store.FleetReport{{
		FleetID: "f-" + pod, Name: "fleet", State: "ok", WorkerCount: 1, WorkersJSON: workers}}, time.Now()); err != nil {
		t.Fatal(err)
	}
}

func rolled(t *testing.T, ops *fakeOps, n int) []string {
	t.Helper()
	var got []string
	for i := 0; i < n; i++ {
		got = append(got, ops.expect(control.ClusterRollUserPod).Pod)
	}
	sort.Strings(got)
	return got
}

func TestUserPodRollIdleAtOnceSkipsBusy(t *testing.T) {
	h, ops, pods, rts, stable := rollRig(t, 7)
	// pods[0..4] old and idle, pods[5] old with a session working, pods[6] on stable
	for _, p := range pods[:6] {
		rts[p] = podRuntime{SHA: rollOld}
	}
	rts[pods[6]] = podRuntime{SHA: rollStable}
	sessionOn(t, h, pods[5], "working")

	now := time.Now()
	// every idle one at once, up to the cap (default 4), in name order
	if got := h.srv.PodRollTick(now, false); strings.Join(got, ",") != strings.Join(pods[:4], ",") {
		t.Fatalf("first pass = %v; want %v (concurrency 4)", got, pods[:4])
	}
	if got := rolled(t, ops, 4); strings.Join(got, ",") != strings.Join(pods[:4], ",") {
		t.Fatalf("tickets = %v", got)
	}
	// four in flight: the fifth waits for a slot, not for a batch clock
	if got := h.srv.PodRollTick(now.Add(15*time.Second), false); got != nil {
		t.Fatalf("past the cap: %v", got)
	}
	// two come back on stable: the fifth goes on the next tick
	rts[pods[0]], rts[pods[1]] = podRuntime{SHA: rollStable}, podRuntime{SHA: rollStable}
	if got := h.srv.PodRollTick(now.Add(30*time.Second), false); len(got) != 1 || got[0] != pods[4] {
		t.Fatalf("a freed slot = %v; want [%s]", got, pods[4])
	}
	ops.expect(control.ClusterRollUserPod)
	// the busy pod is looked at each tick; asking its person is still busy
	sessionOn(t, h, pods[5], "needs_ask")
	if got := h.srv.PodRollTick(now.Add(45*time.Second), false); got != nil {
		t.Fatalf("a pod asking its person was rolled: %v", got)
	}
	ops.quiet(100 * time.Millisecond)
	// idle now, and a slot free (pods[2] back): rolled on the very next tick
	rts[pods[2]] = podRuntime{SHA: rollStable}
	sessionOn(t, h, pods[5], "done")
	if got := h.srv.PodRollTick(now.Add(60*time.Second), false); len(got) != 1 || got[0] != pods[5] {
		t.Fatalf("the pod turned idle = %v; want [%s]", got, pods[5])
	}
	ops.expect(control.ClusterRollUserPod)
	// a patched pod that never comes back on stable is asked again past podRollSettle
	if got := h.srv.PodRollTick(now.Add(podRollSettle+time.Second), true); strings.Join(got, ",") != pods[3] {
		t.Fatalf("past podRollSettle = %v; want [%s]", got, pods[3])
	}
	ops.expect(control.ClusterRollUserPod)
	// the cap is a setting
	setHubSetting(t, h.srv, UserPodRollConcurrencyKey, "1")
	*stable = strings.Repeat("c", 40)
	for _, p := range pods {
		rts[p] = podRuntime{SHA: rollOld}
	}
	if got := h.srv.PodRollTick(now.Add(time.Hour), false); len(got) != 1 || got[0] != pods[0] {
		t.Fatalf("concurrency 1 after a new stable = %v", got)
	}
	ops.expect(control.ClusterRollUserPod)
	// the node page says it
	v := h.srv.podRollFor(pods[0], rollOld, now)
	if v == nil || v.Stable != *stable || v.Last == nil || !v.Last.Done || !v.Last.Rolled || v.Last.Stable != *stable {
		t.Fatalf("podRollFor = %+v", v)
	}
	if h.srv.podRollFor("mac-a", rollOld, now) != nil {
		t.Fatal("a machine that is not a pod has a roll view")
	}
}

// BREAK-IT pod-roll-held-by-resumable (2026-12-01): only LIVE work holds a
// roll. A session that restore brings back exactly as it is — waiting on a
// person to resume it after an earlier restart (needs=restore), or whose agent
// has exited (the relay's 7501 `exited`, agent_exited) whatever its stamp still
// says — holds nothing; a live agent working or asking its person does.
func TestUserPodRollResumableDoesNotHold(t *testing.T) {
	h, ops, pods, rts, _ := rollRig(t, 7)
	for _, p := range pods {
		rts[p] = podRuntime{SHA: rollOld}
	}
	// pods[0]: three windows waiting to be resumed after a restart, one done
	workersOn(t, h, pods[0], `[{"key":"issue-1","state":"needs","needs":"restore"},`+
		`{"key":"issue-2","state":"needs","needs":"restore","agent_exited":true},`+
		`{"key":"issue-3","state":"needs","needs":"restore"},{"key":"issue-4","state":"done"}]`)
	// pods[1]: needs=blocked, its agent gone (rc 0)
	workersOn(t, h, pods[1], `[{"key":"issue-1","state":"needs","needs":"blocked","agent_exited":true}]`)
	// pods[2]: a parked one and one that exited mid-question
	workersOn(t, h, pods[2], `[{"key":"issue-1","state":"parked","needs":"ask"},`+
		`{"key":"issue-2","state":"needs","needs":"ask","status_kind":"question","agent_exited":true}]`)
	// pods[3..6]: live work — working, a permission ask, blocked, waiting
	workersOn(t, h, pods[3], `[{"key":"issue-1","state":"working"},{"key":"issue-2","state":"needs","needs":"restore"}]`)
	workersOn(t, h, pods[4], `[{"key":"issue-1","state":"needs","needs":"perm","status_kind":"permission"}]`)
	workersOn(t, h, pods[5], `[{"key":"issue-1","state":"blocked","status_kind":"permission"}]`)
	workersOn(t, h, pods[6], `[{"key":"issue-1","state":"waiting"}]`)

	now := time.Now()
	want := strings.Join(pods[:3], ",")
	if got := h.srv.PodRollTick(now, false); strings.Join(got, ",") != want {
		t.Fatalf("rolled %v; want %s (resumable sessions hold nothing, live ones do)", got, want)
	}
	if got := rolled(t, ops, 3); strings.Join(got, ",") != want {
		t.Fatalf("tickets %v", got)
	}
	// the working agent exits: nothing live is left on pods[3], it rolls
	workersOn(t, h, pods[3], `[{"key":"issue-1","state":"working","agent_exited":true},{"key":"issue-2","state":"needs","needs":"restore"}]`)
	if got := h.srv.PodRollTick(now.Add(15*time.Second), false); len(got) != 1 || got[0] != pods[3] {
		t.Fatalf("after its agent exited = %v; want [%s]", got, pods[3])
	}
	ops.expect(control.ClusterRollUserPod)
	ops.quiet(100 * time.Millisecond)
}

// The rule row by row: live work holds, a resumable session never does.
func TestPodBusyLiveOnly(t *testing.T) {
	for _, c := range []struct {
		w    podWorker
		want bool
	}{
		{podWorker{State: "working"}, true},
		{podWorker{State: "waiting"}, true},
		{podWorker{State: "blocked"}, true},
		{podWorker{State: "needs", Needs: "perm"}, true},
		{podWorker{State: "needs", Needs: "ask"}, true},
		{podWorker{State: "needs", Needs: "auth"}, true},
		{podWorker{State: "needs", Needs: "blocked"}, true}, // an older node: no agent_exited, judged by state
		{podWorker{State: "needs_ask"}, true},
		{podWorker{State: "needs", Needs: "restore"}, false},
		{podWorker{State: "needs", Needs: "exited"}, false},
		{podWorker{State: "needs", Needs: "blocked", AgentExited: true}, false},
		{podWorker{State: "needs", Needs: "perm", AgentExited: true}, false},
		{podWorker{State: "working", AgentExited: true}, false},
		{podWorker{State: "blocked", AgentExited: true}, false},
		{podWorker{State: "parked", Needs: "ask"}, false},
		{podWorker{State: "done"}, false},
		{podWorker{State: "exited"}, false},
		{podWorker{}, false},
	} {
		if got := podBusy(c.w); got != c.want {
			t.Errorf("podBusy(%+v) = %v; want %v", c.w, got, c.want)
		}
	}
}

func TestUserPodRollFailureRetriesAlone(t *testing.T) {
	h, ops, pods, rts, _ := rollRig(t, 2)
	for _, p := range pods {
		rts[p] = podRuntime{SHA: rollOld}
	}
	ops.mu.Lock()
	ops.rc = 1
	ops.mu.Unlock()
	now := time.Now()
	// both asked although the first fails: one failure holds back nobody
	if got := h.srv.PodRollTick(now, true); len(got) != 2 {
		t.Fatalf("asked %v; want both", got)
	}
	rolled(t, ops, 2)
	if v := h.srv.podRollFor(pods[0], rollOld, now); v.Last == nil || v.Last.Done || v.Last.Result == "" {
		t.Fatalf("the failure is not recorded: %+v", v.Last)
	}
	if got := h.srv.PodRollTick(now, true); got != nil {
		t.Fatalf("a failed roll asked again inside podRollRetry: %v", got)
	}
	old := podRollRetry
	podRollRetry = 0
	defer func() { podRollRetry = old }()
	ops.mu.Lock()
	ops.rc = 0
	ops.mu.Unlock()
	if got := h.srv.PodRollTick(now, true); len(got) != 2 {
		t.Fatalf("retry asked %v", got)
	}
	rolled(t, ops, 2)
}

func TestUserPodRollOffAddsNothing(t *testing.T) {
	for _, c := range []struct {
		name string
		set  func(h *harness, stable *string, rts map[string]podRuntime)
	}{
		{"setting off", func(h *harness, _ *string, _ map[string]podRuntime) { setHubSetting(t, h.srv, UserPodRollKey, "off") }},
		{"no clusters", func(h *harness, _ *string, _ map[string]podRuntime) { setHubSetting(t, h.srv, ClustersKey, "") }},
		{"no account key", func(h *harness, _ *string, _ map[string]podRuntime) { h.srv.SetAccountKey(nil) }},
		{"no stable", func(_ *harness, s *string, _ map[string]podRuntime) { *s = "" }},
		{"runtime unknown", func(_ *harness, _ *string, rts map[string]podRuntime) {
			for k := range rts {
				delete(rts, k)
			}
		}},
	} {
		t.Run(c.name, func(t *testing.T) {
			h, ops, pods, rts, stable := rollRig(t, 1)
			rts[pods[0]] = podRuntime{SHA: rollOld}
			c.set(h, stable, rts)
			if got := h.srv.PodRollTick(time.Now(), true); got != nil {
				t.Fatalf("asked %v", got)
			}
			ops.quiet(200 * time.Millisecond)
		})
	}
}

func TestReleasesBehind(t *testing.T) {
	h := newFleetHarness(t)
	t0 := time.Now().Add(-time.Hour)
	shas := []string{strings.Repeat("1", 40), strings.Repeat("2", 40), strings.Repeat("3", 40), strings.Repeat("4", 40)}
	for i, sha := range shas {
		if _, err := h.srv.Store.RecordReleaseTrain(store.ReleaseTrain{SHA: sha, RunID: "r", PublishedAt: t0.Add(time.Duration(i) * time.Minute), Train: "{}", Machines: "[]"}); err != nil {
			t.Fatal(err)
		}
	}
	now := time.Now()
	for _, c := range []struct {
		runtime, stable string
		want            int
		ok              bool
	}{
		{shas[0], shas[3], 3, true},
		{shas[2], shas[3], 1, true},
		{shas[3], shas[3], 0, true},
		{strings.Repeat("9", 40), shas[3], -1, true},
		{"", shas[3], 0, false},
	} {
		if n, ok := h.srv.releasesBehind(c.runtime, c.stable, now); n != c.want || ok != c.ok {
			t.Errorf("releasesBehind(%.4s, %.4s) = %d %v; want %d %v", c.runtime, c.stable, n, ok, c.want, c.ok)
		}
	}
}

// A pod whose runtime is its updater sidecar's follows stable in place: a
// runtime that lags stable is never rolled for (the sidecar is on it), its
// IMAGE behind (conf/pod-image-inputs.list) is; an image-owned pod beside it
// rolls as before.
func TestUserPodRollSidecarOnlyWhenImageBehind(t *testing.T) {
	h, ops, pods, rts, _ := rollRig(t, 4)
	rts[pods[0]] = podRuntime{SHA: rollOld, Sidecar: true}                       // lagging: the sidecar's
	rts[pods[1]] = podRuntime{SHA: rollStable, Sidecar: true, ImageBehind: true} // a base-image change
	rts[pods[2]] = podRuntime{SHA: rollOld}                                      // image-owned, behind
	rts[pods[3]] = podRuntime{SHA: rollStable, Sidecar: true}                    // nothing to do
	now := time.Now()
	got := h.srv.PodRollTick(now, false)
	if strings.Join(got, ",") != pods[1]+","+pods[2] {
		t.Fatalf("rolled %v; want [%s %s]", got, pods[1], pods[2])
	}
	if r := rolled(t, ops, 2); strings.Join(r, ",") != pods[1]+","+pods[2] {
		t.Fatalf("tickets %v", r)
	}
	// on the new image the sidecar pod is done; past the settle nothing is asked again
	rts[pods[1]] = podRuntime{SHA: rollStable, Sidecar: true}
	rts[pods[2]] = podRuntime{SHA: rollStable}
	if got := h.srv.PodRollTick(now.Add(podRollSettle+time.Minute), true); got != nil {
		t.Fatalf("after the roll: %v", got)
	}
	ops.quiet(100 * time.Millisecond)
	for _, c := range []struct {
		rt   podRuntime
		want bool
	}{
		{podRuntime{SHA: rollOld}, true},
		{podRuntime{SHA: rollStable}, false},
		{podRuntime{SHA: rollOld, Sidecar: true}, false},
		{podRuntime{SHA: rollOld, Sidecar: true, ImageBehind: true}, true},
		{podRuntime{Sidecar: true, ImageBehind: true}, false},
	} {
		if c.rt.rollWanted(rollStable) != c.want {
			t.Fatalf("rollWanted(%+v) = %v", c.rt, !c.want)
		}
	}
}
