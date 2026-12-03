package api

import (
	"context"
	"encoding/json"
	"testing"
	"time"

	"github.com/coder/websocket/wsjson"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/control"
)

// Node-lost and lease-conflict alerts (claude-fleet#1630).

func openAlerts(t *testing.T, h *harness, kind string) []store.FleetAlert {
	t.Helper()
	all, err := h.srv.Store.FleetAlerts(0)
	if err != nil {
		t.Fatal(err)
	}
	var out []store.FleetAlert
	for _, a := range all {
		if a.Kind == kind && a.ClearedAt == nil {
			out = append(out, a)
		}
	}
	return out
}

// lastBeat is the one node's last heartbeat.
func lastBeat(t *testing.T, h *harness) time.Time {
	t.Helper()
	nodes, err := h.srv.Store.Nodes()
	if err != nil {
		t.Fatal(err)
	}
	if len(nodes) != 1 || nodes[0].LastHeartbeat == nil {
		t.Fatalf("want one node with a heartbeat, have %+v", nodes)
	}
	return *nodes[0].LastHeartbeat
}

// settle waits until the hub has handled everything this node sent so far.
// The hub stores a beat's heartbeat BEFORE it clears node_lost (nodeBack), so
// seeing the heartbeat in the store is not enough: a sweep run in between
// raises an alert the late nodeBack then clears. The read loop is sequential,
// so the refusal of a malformed beat sent after it is the end of that beat.
func (n *fakeNode) settle() {
	n.t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	m := control.Message{Type: control.TypeHeartbeat, OpID: "settle", Proto: control.Proto,
		Payload: json.RawMessage(`"not a heartbeat"`)}
	if err := wsjson.Write(ctx, n.conn, m); err != nil {
		n.t.Fatal(err)
	}
	for {
		var r control.Message
		if err := wsjson.Read(ctx, n.conn, &r); err != nil {
			n.t.Fatalf("settle: %v", err)
		}
		if r.Type == control.TypeError && r.OpID == "settle" {
			return
		}
	}
}

// A node silent for 120 s gets one node_lost; its next beat clears it, and the
// row keeps both moments.
func TestNodeLostRaisedAfter120sAndClearedOnReturn(t *testing.T) {
	h := newFleetHarness(t)
	n := connectFakeNode(t, h, "mac-d", false)
	n.beat("mac-d", "ivan", machineA)
	// The connect stamps a heartbeat too; wait for the BEAT's (it names the
	// login), or the sweep below races it.
	waitFor(t, 3*time.Second, "mac-d beat recorded", func() bool {
		ns, _ := h.srv.Store.Nodes()
		return len(ns) == 1 && ns[0].LastHeartbeat != nil && ns[0].OSUser == "ivan"
	})
	n.settle()
	last := lastBeat(t, h)
	since := last.Add(-time.Hour)

	h.srv.NodeAlertTick(since, last.Add(119*time.Second))
	if a := openAlerts(t, h, store.AlertNodeLost); len(a) != 0 {
		t.Fatalf("node_lost after 119 s of silence: %+v", a)
	}
	at := last.Add(121 * time.Second)
	h.srv.NodeAlertTick(since, at)
	h.srv.NodeAlertTick(since, at.Add(15*time.Second)) // a second sweep adds no row
	lost := openAlerts(t, h, store.AlertNodeLost)
	if len(lost) != 1 || !lost[0].RaisedAt.Equal(at) {
		t.Fatalf("after 121 s: open node_lost = %+v, want one raised at %s", lost, at)
	}
	var d map[string]any
	_ = json.Unmarshal([]byte(lost[0].Detail), &d)
	if d["hostname"] == "" || d["os_user"] != "ivan" {
		t.Fatalf("node_lost detail does not name the machine: %s", lost[0].Detail)
	}

	n.beat("mac-d", "ivan", machineA)
	waitFor(t, 3*time.Second, "node_lost cleared by the next beat", func() bool {
		return len(openAlerts(t, h, store.AlertNodeLost)) == 0
	})
	all, _ := h.srv.Store.FleetAlerts(0)
	if len(all) != 1 || all[0].ClearedAt == nil {
		t.Fatalf("the cleared row must stay with its timestamps: %+v", all)
	}

	// Through the read tool too.
	out := getFleet(t, h, "/v1/fleet/fleet_alerts", 200)
	if rows, _ := out["alerts"].([]any); len(rows) != 1 || out["open"] != float64(0) {
		t.Fatalf("fleet_alerts = %v", out)
	}
}

// A hub that was itself down counts silence from its own start: nodes that
// could not beat to a dead hub are not all lost the moment it is back.
func TestNodeLostCountsFromHubStart(t *testing.T) {
	h := newFleetHarness(t)
	n := connectFakeNode(t, h, "mac-c", false)
	n.beat("mac-c", "ivan", machineB)
	waitFor(t, 3*time.Second, "mac-c beat recorded", func() bool {
		ns, _ := h.srv.Store.Nodes()
		return len(ns) == 1 && ns[0].LastHeartbeat != nil && ns[0].OSUser == "ivan"
	})
	n.settle()
	start := lastBeat(t, h).Add(10 * time.Minute) // the hub restarted 10 min later
	h.srv.NodeAlertTick(start, start.Add(60*time.Second))
	if a := openAlerts(t, h, store.AlertNodeLost); len(a) != 0 {
		t.Fatalf("node_lost 60 s after a hub restart: %+v", a)
	}
	h.srv.NodeAlertTick(start, start.Add(121*time.Second))
	if a := openAlerts(t, h, store.AlertNodeLost); len(a) != 1 {
		t.Fatalf("node_lost 121 s after a hub restart with no beat: %+v", a)
	}
}

// FLEET_NODE_LOST_ALERT_SECS sets the threshold; junk keeps the default.
func TestNodeLostAfterFromEnv(t *testing.T) {
	for v, want := range map[string]time.Duration{"": 120 * time.Second, "45": 45 * time.Second,
		"0": 120 * time.Second, "x": 120 * time.Second} {
		t.Setenv("FLEET_NODE_LOST_ALERT_SECS", v)
		if got := NodeLostAfterFromEnv(); got != want {
			t.Errorf("FLEET_NODE_LOST_ALERT_SECS=%q → %s, want %s", v, got, want)
		}
	}
}

// reconnect opens a NEW control connection for an enrolled lease node — what
// the agent does after a drop — and beats once with the given issues.
func (n *leaseNode) reconnect(t *testing.T, h *harness, issues ...int) {
	t.Helper()
	// The old link is gone first, as it is for an agent that reconnects.
	n.conn.CloseNow()
	c := dialNode(t, h, n.token)
	hello(t, c, control.Proto, 60000)
	n.fakeNode = &fakeNode{t: t, conn: c}
	n.show(t, issues...)
}

// The acceptance test: while mac-c was away its issue's lease went to mac-d. mac-c
// comes back still running it → one lease_conflict naming both sides, and
// neither lease nor session changes. A conflict seen mid-connection is not a
// reconnect and raises nothing.
func TestLeaseConflictOnReconnect(t *testing.T) {
	h, macD, macC := newLeasePair(t)
	if code, out := macD.acquire(t, h, 7, false); code != 200 {
		t.Fatalf("mac-d acquire: %d %v", code, out)
	}
	macD.show(t, 7)

	macC.show(t, 7) // same connection: not a reconnect
	time.Sleep(200 * time.Millisecond)
	if a := openAlerts(t, h, store.AlertLeaseConflict); len(a) != 0 {
		t.Fatalf("lease_conflict raised on an ordinary beat: %+v", a)
	}

	macC.reconnect(t, h, 7)
	waitFor(t, 3*time.Second, "lease_conflict on mac-c's reconnect", func() bool {
		return len(openAlerts(t, h, store.AlertLeaseConflict)) == 1
	})
	a := openAlerts(t, h, store.AlertLeaseConflict)[0]
	if a.Subject != leaseRepo+"#7" {
		t.Fatalf("subject = %q", a.Subject)
	}
	var c leaseConflict
	if err := json.Unmarshal([]byte(a.Detail), &c); err != nil {
		t.Fatal(err)
	}
	if c.Holder.WorkerID != macD.wid(7) || c.Holder.Node != "ivan@mac-d" ||
		c.Reporter.WorkerID != macC.wid(7) || c.Reporter.Node != "ivan@mac-c" {
		t.Fatalf("conflict does not name both sides: %+v", c)
	}
	leases, _ := h.srv.Store.Leases(time.Now())
	if len(leases) != 1 || leases[0].WorkerID != macD.wid(7) {
		t.Fatalf("the lease moved: %+v", leases)
	}

	// A second reconnect with the same conflict adds no row.
	macC.reconnect(t, h, 7)
	time.Sleep(200 * time.Millisecond)
	if all, _ := h.srv.Store.FleetAlerts(0); len(all) != 1 {
		t.Fatalf("rows after a repeat reconnect = %d, want 1", len(all))
	}

	// mac-c's session ends: the sweep sees the two sides agree and clears it.
	macC.show(t)
	waitFor(t, 3*time.Second, "mac-c's empty beat registered", func() bool {
		return !reporterShows(mustFleets(t, h), c)
	})
	h.srv.NodeAlertTick(time.Now(), time.Now())
	if a := openAlerts(t, h, store.AlertLeaseConflict); len(a) != 0 {
		t.Fatalf("lease_conflict still open after mac-c stopped showing #7: %+v", a)
	}
}

// A node reconnecting with the lease it holds itself is no conflict.
func TestLeaseNoConflictForOwnLease(t *testing.T) {
	h, _, macC := newLeasePair(t)
	if code, out := macC.acquire(t, h, 9, false); code != 200 {
		t.Fatalf("mac-c acquire: %d %v", code, out)
	}
	macC.reconnect(t, h, 9)
	time.Sleep(200 * time.Millisecond)
	if a := openAlerts(t, h, store.AlertLeaseConflict); len(a) != 0 {
		t.Fatalf("lease_conflict for the holder's own session: %+v", a)
	}
}

func mustFleets(t *testing.T, h *harness) []store.FleetRow {
	t.Helper()
	fs, err := h.srv.Store.Fleets()
	if err != nil {
		t.Fatal(err)
	}
	return fs
}

// A node_lost on an endpoint the sweep no longer watches is closed
// (claude-fleet#5810): one past the 7-day horizon, one retired, one whose
// roster row is gone. Only a heartbeat closed it before, and such an endpoint
// never beats again — 109 sat open on aws-k3s, many from October.
func TestNodeLostClearedWhenNotWatched(t *testing.T) {
	h := newFleetHarness(t)
	n := connectFakeNode(t, h, "mac-e", false)
	n.beat("mac-e", "ivan", machineA)
	waitFor(t, 3*time.Second, "mac-e beat recorded", func() bool {
		ns, _ := h.srv.Store.Nodes()
		return len(ns) == 1 && ns[0].LastHeartbeat != nil && ns[0].OSUser == "ivan"
	})
	n.settle()
	last := lastBeat(t, h)
	since := last.Add(-time.Hour)
	ns, _ := h.srv.Store.Nodes()
	ep := ns[0].EndpointID

	// an endpoint nobody has any more (its row gone long ago)
	if _, err := h.srv.Store.RaiseFleetAlert(store.AlertNodeLost, "ep-gone-in-october", `{}`, since); err != nil {
		t.Fatal(err)
	}
	at := last.Add(121 * time.Second)
	h.srv.NodeAlertTick(since, at)
	lost := openAlerts(t, h, store.AlertNodeLost)
	if len(lost) != 1 || lost[0].Subject != ep {
		t.Fatalf("after one sweep: open node_lost = %+v, want only the live silent %s", lost, ep)
	}

	// past the horizon: no longer judged, so no longer open
	h.srv.NodeAlertTick(since, last.Add(nodeLostHorizon+time.Minute))
	if a := openAlerts(t, h, store.AlertNodeLost); len(a) != 0 {
		t.Fatalf("node_lost past the %s horizon stays open: %+v", nodeLostHorizon, a)
	}

	// retired while lost: closed on the next sweep
	h.srv.NodeAlertTick(since, at) // raised again (a fresh row)
	if a := openAlerts(t, h, store.AlertNodeLost); len(a) != 1 {
		t.Fatalf("want node_lost raised again, have %+v", a)
	}
	if _, err := h.srv.Store.RetireEndpoint(ep); err != nil {
		t.Fatal(err)
	}
	h.srv.NodeAlertTick(since, at.Add(15*time.Second))
	if a := openAlerts(t, h, store.AlertNodeLost); len(a) != 0 {
		t.Fatalf("node_lost on a retired endpoint stays open: %+v", a)
	}
}
