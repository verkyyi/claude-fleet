package api

import (
	"strings"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/control"
)

// A full cluster is said, never waited on in silence (claude-fleet#5793).

func queuedPod(pod string, since time.Time, why string) control.PodQueued {
	return control.PodQueued{Pod: pod, Since: since.Unix(), Why: why}
}

// A pod waiting past the grace raises cluster_full (its detail names the pod,
// the operator is pushed one line), holds the cluster, and tells the pod's
// person; the list emptying clears it.
func TestClusterFullRaisesAndClears(t *testing.T) {
	h := newFleetHarness(t)
	s := h.srv
	var got notified
	s.Notify = got.take
	now := time.Now()
	ok := func(string) bool { return true }
	a, err := s.Store.CreateClusterSpare("aws-k3s", ok, now.Add(-time.Hour))
	must(t, err)
	pod := strings.ToLower(a.Hostname)

	// two minutes in: a pod finding its place, nothing said
	s.clusterPodsQueued("aws-k3s", []control.PodQueued{queuedPod(pod, now.Add(-2*time.Minute), "cpu")}, now)
	if s.clusterFull("aws-k3s") || s.podQueuedWhy(pod, now) != "" {
		t.Fatal("a pod waiting 2 min already reads as a full cluster")
	}

	// past the grace: raised, with the pod in its detail
	s.clusterPodsQueued("aws-k3s", []control.PodQueued{
		queuedPod(pod, now.Add(-5*time.Hour), "cpu"),
		queuedPod("u-other1", now.Add(-time.Hour), "cpu,memory"),
		{Pod: "u-bad001", Since: now.Unix(), Why: "rm -rf"}, // malformed: dropped
	}, now)
	if !s.clusterFull("aws-k3s") || s.clusterFull("other") {
		t.Fatal("want cluster_full open on aws-k3s only")
	}
	raw, _, open, err := s.Store.OpenFleetAlert(store.AlertClusterFull, "aws-k3s")
	must(t, err)
	if !open || !strings.Contains(raw, pod) || !strings.Contains(raw, "u-other1") || strings.Contains(raw, "u-bad001") ||
		!strings.Contains(raw, `"why":"cpu,memory"`) {
		t.Fatalf("detail %s; want both pods, what ran out, not the malformed one", raw)
	}
	for _, why := range []string{s.podQueuedWhy(pod, now), s.homeDownWhy(pod), s.noHomeWhy(a.PrincipalID)} {
		if !strings.Contains(why, "排队") || !strings.Contains(why, pod) || !strings.Contains(why, "5 小时") {
			t.Fatalf("the person is told %q; want their pod queued for 5 h", why)
		}
	}
	s.AlertNotifyTick(now.Add(-time.Minute), now)
	if got.with(store.AlertClusterFull) != 1 || !strings.Contains(got.msgs[0], pod) || !strings.Contains(got.msgs[0], "README") {
		t.Fatalf("pushed %v; want one cluster_full naming the pod and the runbook", got.msgs)
	}

	// the same list again rewrites nothing; a changed one updates the open row
	s.clusterPodsQueued("aws-k3s", []control.PodQueued{queuedPod(pod, now.Add(-5*time.Hour), "cpu")}, now.Add(time.Minute))
	raw, _, _, _ = s.Store.OpenFleetAlert(store.AlertClusterFull, "aws-k3s")
	if strings.Contains(raw, "u-other1") {
		t.Fatalf("detail %s; want the list as it stands now", raw)
	}

	// none waits: cleared, and the person reads as before
	s.clusterPodsQueued("aws-k3s", nil, now.Add(2*time.Minute))
	if s.clusterFull("aws-k3s") || s.homeDownWhy(pod) != "这台机器现在连不上" || strings.Contains(s.noHomeWhy(a.PrincipalID), "排队") {
		t.Fatal("cleared list: want cluster_full closed and the old words")
	}
}

// An older fleet-ops sends no list of waiting pods: nothing is raised.
func TestClusterFullOffAddsNothing(t *testing.T) {
	h := newFleetHarness(t)
	s := h.srv
	now := time.Now()
	s.clusterPodsQueued("aws-k3s", nil, now)
	if s.clusterFull("aws-k3s") {
		t.Fatal("no waiting pods: want no cluster_full")
	}
	rows, err := s.Store.FleetAlerts(10)
	must(t, err)
	for _, r := range rows {
		if r.Kind == store.AlertClusterFull {
			t.Fatalf("row %+v; want none", r)
		}
	}
}
