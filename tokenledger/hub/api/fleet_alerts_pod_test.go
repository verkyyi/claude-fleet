package api

import (
	"encoding/json"
	"strings"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/control"
)

// node_lost on a person's cluster pod is judged as a pod (claude-fleet#5799).

// podNode connects a node whose machine is a hub-made pod on aws-k3s, beats
// once and returns the pod's name and the beat's time.
func podNode(t *testing.T, h *harness) (string, time.Time) {
	t.Helper()
	a, err := h.srv.Store.CreateClusterSpare("aws-k3s", func(string) bool { return true }, time.Now().Add(-time.Hour))
	must(t, err)
	pod := strings.ToLower(a.Hostname)
	n := connectFakeNode(t, h, pod, false)
	n.beat(pod, "root", machineA)
	waitFor(t, 3*time.Second, pod+" beat recorded", func() bool {
		ns, _ := h.srv.Store.Nodes()
		return len(ns) == 1 && ns[0].LastHeartbeat != nil && ns[0].OSUser == "root"
	})
	n.settle()
	return pod, lastBeat(t, h)
}

// A pod restarted on purpose (a roll, a deleted pod coming back) is not lost
// within 10 min; silent longer, it is — and the detail names the pod.
func TestNodeLostPodWaitsPodLostAfter(t *testing.T) {
	h := newFleetHarness(t)
	pod, last := podNode(t, h)
	since := last.Add(-time.Hour)
	h.srv.NodeAlertTick(since, last.Add(9*time.Minute))
	if a := openAlerts(t, h, store.AlertNodeLost); len(a) != 0 {
		t.Fatalf("node_lost on a pod after 9 min (a planned restart's time): %+v", a)
	}
	h.srv.NodeAlertTick(since, last.Add(11*time.Minute))
	lost := openAlerts(t, h, store.AlertNodeLost)
	if len(lost) != 1 {
		t.Fatalf("after 11 min: open node_lost = %+v, want one", lost)
	}
	var d map[string]any
	_ = json.Unmarshal([]byte(lost[0].Detail), &d)
	if d["pod"] != pod || d["cluster"] != "aws-k3s" || d["after_secs"] != float64(600) {
		t.Fatalf("detail %s: want the pod, its cluster and the 600 s threshold", lost[0].Detail)
	}
}

// A pod its cluster cannot place is cluster_full's to say: no node_lost,
// and one already open is cleared.
func TestNodeLostPodQueuedIsClusterFulls(t *testing.T) {
	h := newFleetHarness(t)
	s := h.srv
	pod, last := podNode(t, h)
	since := last.Add(-time.Hour)
	s.NodeAlertTick(since, last.Add(11*time.Minute))
	if a := openAlerts(t, h, store.AlertNodeLost); len(a) != 1 {
		t.Fatalf("want the pod's node_lost open first: %+v", a)
	}
	s.clusterPodsQueued("aws-k3s", []control.PodQueued{queuedPod(pod, last.Add(-time.Hour), "cpu")}, last.Add(12*time.Minute))
	if !s.clusterFull("aws-k3s") {
		t.Fatal("cluster_full not open")
	}
	s.NodeAlertTick(since, last.Add(13*time.Minute))
	if a := openAlerts(t, h, store.AlertNodeLost); len(a) != 0 {
		t.Fatalf("node_lost on a pod waiting for a place: %+v", a)
	}
	s.NodeAlertTick(since, last.Add(5*time.Hour))
	if a := openAlerts(t, h, store.AlertNodeLost); len(a) != 0 {
		t.Fatalf("node_lost raised again while the pod waits: %+v", a)
	}
	// placed (the list empties) and still silent: lost again
	s.clusterPodsQueued("aws-k3s", nil, last.Add(5*time.Hour))
	s.NodeAlertTick(since, last.Add(5*time.Hour+time.Minute))
	if a := openAlerts(t, h, store.AlertNodeLost); len(a) != 1 {
		t.Fatalf("a placed pod still silent: want node_lost, have %+v", a)
	}
}

// A pod the hub took down is not lost.
func TestNodeLostPodGoneQuiet(t *testing.T) {
	h := newFleetHarness(t)
	pod, last := podNode(t, h)
	must(t, h.srv.Store.SetClusterPodState(pod, store.PodGone, "test", last))
	h.srv.NodeAlertTick(last.Add(-time.Hour), last.Add(time.Hour))
	if a := openAlerts(t, h, store.AlertNodeLost); len(a) != 0 {
		t.Fatalf("node_lost on a pod the hub took down: %+v", a)
	}
}

// FLEET_POD_LOST_ALERT_SECS sets the pod threshold; junk keeps the default.
func TestPodLostAfterFromEnv(t *testing.T) {
	for v, want := range map[string]time.Duration{"": 10 * time.Minute, "300": 5 * time.Minute,
		"0": 10 * time.Minute, "x": 10 * time.Minute} {
		t.Setenv("FLEET_POD_LOST_ALERT_SECS", v)
		if got := PodLostAfterFromEnv(); got != want {
			t.Errorf("FLEET_POD_LOST_ALERT_SECS=%q → %s, want %s", v, got, want)
		}
	}
}
