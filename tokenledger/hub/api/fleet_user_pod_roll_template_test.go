package api

import (
	"strings"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/shared/control"
)

// BREAK-IT pod-roll-before-template: stable moves at the train's release, the
// cluster template's user_pod.image ~12 minutes later. A roll asked in between
// is answered «already on <old digest>» rc 0 — nothing was rolled — and must not
// be booked as done for this stable: the cluster is probed again a minute later
// and every idle pod rolls once the template has the new image.
func TestUserPodRollBeforeTemplate(t *testing.T) {
	h, ops, pods, rts, _ := rollRig(t, 3)
	for _, p := range pods {
		rts[p] = podRuntime{SHA: rollOld}
	}
	moved := false
	ops.mu.Lock()
	ops.say = func(tk control.ClusterTicket) string {
		if !moved {
			return "Deployment " + tk.Pod + " already on sha256:bbbbbbbbbbbb"
		}
		return "Deployment " + tk.Pod + " rolled sha256:bbbbbbbbbbbb -> sha256:aaaaaaaaaaaa"
	}
	ops.mu.Unlock()

	now := time.Now()
	// the template still lags: one pod is asked, it answers «already on», and
	// the cluster's other pods are not asked into the same answer
	if got := h.srv.PodRollTick(now, false); strings.Join(got, ",") != pods[0] {
		t.Fatalf("before the template moved asked %v; want [%s] alone", got, pods[0])
	}
	ops.expect(control.ClusterRollUserPod)
	if v := h.srv.podRollFor(pods[0], rollOld, now); v.Last == nil || !v.Last.NoOp || v.Last.Rolled {
		t.Fatalf("an «already on» answer is booked as a roll: %+v", v.Last)
	}
	if got := h.srv.PodRollTick(now.Add(30*time.Second), false); got != nil {
		t.Fatalf("asked again inside podRollProbe: %v", got)
	}
	ops.quiet(100 * time.Millisecond)

	// the template moves: the next probe rolls every idle pod at once
	ops.mu.Lock()
	moved = true
	ops.mu.Unlock()
	at := now.Add(podRollProbe)
	if got := h.srv.PodRollTick(at, false); strings.Join(got, ",") != strings.Join(pods, ",") {
		t.Fatalf("after the template moved asked %v; want %v", got, pods)
	}
	rolled(t, ops, 3)
	if v := h.srv.podRollFor(pods[1], rollOld, at); v.Last == nil || !v.Last.Rolled {
		t.Fatalf("the roll is not booked: %+v", v.Last)
	}
	// recreating: not asked again while they come back
	if got := h.srv.PodRollTick(at.Add(15*time.Second), false); got != nil {
		t.Fatalf("a recreating pod asked again: %v", got)
	}
	// back on stable: nothing more, ever, for this stable
	for _, p := range pods {
		rts[p] = podRuntime{SHA: rollStable}
	}
	if got := h.srv.PodRollTick(at.Add(3*podRollSettle), true); got != nil {
		t.Fatalf("a pod on stable asked: %v", got)
	}
	ops.quiet(100 * time.Millisecond)
}

// The probe is bounded: past podRollProbeFor of «already on» answers for one
// stable, the cluster is asked hourly (podRollRetry), not every minute.
func TestUserPodRollProbeBounded(t *testing.T) {
	h, ops, pods, rts, _ := rollRig(t, 1)
	rts[pods[0]] = podRuntime{SHA: rollOld}
	// the rig's readings are taken at the wall clock; this test walks hours ahead
	oldFresh := podRuntimeFresh
	podRuntimeFresh = 24 * time.Hour
	defer func() { podRuntimeFresh = oldFresh }()
	ops.mu.Lock()
	ops.say = func(tk control.ClusterTicket) string {
		return "Deployment " + tk.Pod + " already on sha256:bbbbbbbbbbbb"
	}
	ops.mu.Unlock()
	now := time.Now()
	if got := h.srv.PodRollTick(now, false); len(got) != 1 {
		t.Fatalf("first probe asked %v", got)
	}
	ops.expect(control.ClusterRollUserPod)
	late := now.Add(podRollProbeFor + time.Second)
	if got := h.srv.PodRollTick(late, false); len(got) != 1 {
		t.Fatalf("probe at the bound asked %v", got)
	}
	ops.expect(control.ClusterRollUserPod)
	if got := h.srv.PodRollTick(late.Add(2*podRollProbe), false); got != nil {
		t.Fatalf("past podRollProbeFor still probed every minute: %v", got)
	}
	ops.quiet(100 * time.Millisecond)
	if got := h.srv.PodRollTick(late.Add(podRollRetry), false); len(got) != 1 {
		t.Fatalf("the hourly probe asked %v", got)
	}
	ops.expect(control.ClusterRollUserPod)
}
