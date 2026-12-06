package api

import (
	"strings"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/control"
)

// claude-fleet T1692: a login out of placement for longer than notReadyAfter
// is an alert the operator hears; ready again clears it.
func TestNodeNotReadyRaisedAfterThirtyMinutesAndCleared(t *testing.T) {
	h := newFleetHarness(t)
	n := connectFakeNode(t, h, "mac-d", false)
	no := false
	beat(t, n.conn, control.Proto, control.Heartbeat{Hostname: "mac-d", OSUser: "ivan", MachineID: machineA,
		Ready: &no, NotReady: "checkout:brkls99358/app", ObservedAt: time.Now()})
	waitFor(t, 3*time.Second, "mac-d not ready recorded", func() bool {
		hb, _, _ := h.srv.nodeStatusOf("ep_mac-d", time.Now())
		return hb.Ready != nil && !*hb.Ready
	})
	n.settle()
	t0 := time.Now()
	watched := map[string]bool{"ep_mac-d": true}
	h.srv.NodeNotReadyTick(watched, t0)
	h.srv.NodeNotReadyTick(watched, t0.Add(29*time.Minute))
	if a := openAlerts(t, h, store.AlertNodeNotReady); len(a) != 0 {
		t.Fatalf("node_not_ready after 29 min: %+v", a)
	}
	// the sweep runs at its own pace; the beats keep the node live
	h.srv.notReady.mu.Lock()
	h.srv.notReady.since["ep_mac-d"] = time.Now().Add(-31 * time.Minute)
	h.srv.notReady.mu.Unlock()
	h.srv.NodeNotReadyTick(watched, time.Now())
	h.srv.NodeNotReadyTick(watched, time.Now())
	a := openAlerts(t, h, store.AlertNodeNotReady)
	if len(a) != 1 || a[0].Subject != "ep_mac-d" || !strings.Contains(a[0].Detail, "brkls99358") {
		t.Fatalf("after 31 min: open node_not_ready = %+v, want one naming the reason", a)
	}
	if line := capacityAlertLine(a[0]); !strings.Contains(line, "ivan@") || !strings.Contains(line, "placement") {
		t.Fatalf("the pushed line = %q", line)
	}
	yes := true
	beat(t, n.conn, control.Proto, control.Heartbeat{Hostname: "mac-d", OSUser: "ivan", MachineID: machineA,
		Ready: &yes, ObservedAt: time.Now()})
	waitFor(t, 3*time.Second, "mac-d ready recorded", func() bool {
		hb, _, _ := h.srv.nodeStatusOf("ep_mac-d", time.Now())
		return hb.Ready != nil && *hb.Ready
	})
	n.settle()
	h.srv.NodeNotReadyTick(watched, time.Now())
	if a := openAlerts(t, h, store.AlertNodeNotReady); len(a) != 0 {
		t.Fatalf("ready again, node_not_ready still open: %+v", a)
	}
}

// claude-fleet T1692: an auto placement with nowhere to go raises
// no_eligible_node; the next one that lands clears it.
func TestNoEligibleNodeAlertRaisedAndCleared(t *testing.T) {
	h, _, macC, f5, f4 := twoNodes(t)
	no := false
	beat(t, macC.conn, control.Proto, control.Heartbeat{Hostname: "mac-c", OSUser: "frank", MachineID: machineB,
		Load1: 1, NCPU: 10, MemFreeBytes: 8 << 30, MemTotalBytes: 16 << 30, Sessions: 1,
		Fleets: []control.Fleet{f4}, Ready: &no, NotReady: "checkout:fleet-mac-c/acme/app", ObservedAt: time.Now()})
	waitFor(t, 3*time.Second, "mac-c reported not ready", func() bool {
		hb, _, _ := h.srv.nodeStatusOf("ep_mac-c", time.Now())
		return hb.Ready != nil && !*hb.Ready
	})
	wid5 := issueWID(f5.FleetID, 18)
	if st, out := placeCall(t, h, h.tokens["mac-d"], map[string]any{"repo": writeRepo, "issue": 18, "worker_id": wid5}); st != 503 {
		t.Fatalf("auto with mac-c not ready = %d %v; want NO_ELIGIBLE_NODE", st, out)
	}
	a := openAlerts(t, h, store.AlertNoEligibleNode)
	if len(a) != 1 || !strings.Contains(a[0].Detail, "mac-c") {
		t.Fatalf("open no_eligible_node = %+v; want one naming mac-c's reason", a)
	}
	yes := true
	beat(t, macC.conn, control.Proto, control.Heartbeat{Hostname: "mac-c", OSUser: "frank", MachineID: machineB,
		Load1: 1, NCPU: 10, MemFreeBytes: 8 << 30, MemTotalBytes: 16 << 30, Sessions: 1,
		Fleets: []control.Fleet{f4}, Ready: &yes, ObservedAt: time.Now()})
	waitFor(t, 3*time.Second, "mac-c ready", func() bool {
		hb, _, _ := h.srv.nodeStatusOf("ep_mac-c", time.Now())
		return hb.Ready != nil && *hb.Ready
	})
	if st, out := placeCall(t, h, h.tokens["mac-d"], map[string]any{"repo": writeRepo, "issue": 18, "worker_id": wid5}); st != 200 {
		t.Fatalf("auto with mac-c ready = %d %v", st, out)
	}
	if a := openAlerts(t, h, store.AlertNoEligibleNode); len(a) != 0 {
		t.Fatalf("a placement landed, no_eligible_node still open: %+v", a)
	}
}
