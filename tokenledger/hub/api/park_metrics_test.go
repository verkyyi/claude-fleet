package api

import (
	"encoding/json"
	"strings"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/shared/control"
)

func TestMachineParkCensusAllLogins(t *testing.T) {
	h := newFleetHarness(t)
	nodes := []*fleetNode{connectNode(t, h, "a", "node-a", "alpha", false), connectNode(t, h, "b", "node-a", "beta", false)}
	send := func(i int, p *control.ParkMetrics) {
		beat(t, nodes[i].c, control.Proto, control.Heartbeat{Hostname: "node-a", OSUser: []string{"alpha", "beta"}[i], ParkMetrics: p, ObservedAt: time.Now()})
	}
	for i := range nodes {
		p := control.EmptyParkMetrics()
		*p.SessionsWorking = 1
		p.SessionsParked = i + 1
		*p.ParkedSavedMB = float64((i + 1) * 1024)
		*p.SessionsIdle = 2
		*p.IdleEligible, *p.IdleEligibleRSSMB = 1, 128
		p.IdleReasons = map[string]int{"old-shell": 1}
		*p.IdleRSSMB = 512
		send(i, p)
	}
	waitFor(t, 3*time.Second, "all login park readings", func() bool {
		d, err := h.srv.nodeDetail(time.Now(), "node-a", nil)
		return err == nil && d != nil && d.Machine.ParkMetrics != nil && d.Machine.SessionsParked == 3
	})
	_, d := getDetail(t, h, "/v1/nodes/node-a", "")
	m := d.Machine
	if m.ParkMetrics == nil || m.SessionsWorking == nil || *m.SessionsWorking != 2 || m.SessionsIdle == nil || *m.SessionsIdle != 4 || m.SessionsParked != 3 || m.ParkedSavedMB == nil || *m.ParkedSavedMB != 3072 || *m.IdleRSSMB != 1024 || m.IdleReasons["old-shell"] != 2 || *m.IdleEligible != 2 || *m.IdleEligibleRSSMB != 256 {
		t.Fatalf("aggregate: %+v", m.ParkMetrics)
	}
	// A held session from an older wrapper has a count, but no pre-park RSS.
	unknown := control.EmptyParkMetrics()
	unknown.SessionsParked, unknown.ParkedSavedMB = 2, nil
	send(1, unknown)
	waitFor(t, 3*time.Second, "unknown savings are not zero", func() bool {
		d, err := h.srv.nodeDetail(time.Now(), "node-a", nil)
		return err == nil && d != nil && d.Machine.ParkMetrics != nil && d.Machine.ParkedSavedMB == nil
	})
	// Eligibility can be unknown while resident idle is known; never alias them.
	unknown.IdleEligible, unknown.IdleEligibleRSSMB = nil, nil
	*unknown.SessionsIdle, *unknown.IdleRSSMB = 3, 700
	send(1, unknown)
	waitFor(t, 3*time.Second, "eligibility stays independent across logins", func() bool {
		d, err := h.srv.nodeDetail(time.Now(), "node-a", nil)
		return err == nil && d != nil && d.Machine.ParkMetrics != nil && d.Machine.IdleEligible == nil && d.Machine.IdleEligibleRSSMB == nil && d.Machine.SessionsIdle != nil && *d.Machine.SessionsIdle == 5 && *d.Machine.IdleRSSMB == 1212
	})
	// An ended turn needs a complete CPU sample before the machine can claim idle.
	unknown.SessionsIdle, unknown.SessionsWorking, unknown.IdleRSSMB = nil, nil, nil
	send(1, unknown)
	waitFor(t, 3*time.Second, "sampling stays unknown across logins", func() bool {
		d, err := h.srv.nodeDetail(time.Now(), "node-a", nil)
		return err == nil && d != nil && d.Machine.ParkMetrics != nil && d.Machine.SessionsIdle == nil && d.Machine.SessionsWorking == nil && d.Machine.IdleRSSMB == nil
	})
	// One old login makes the whole census unknown, rather than a partial sum.
	send(1, nil)
	waitFor(t, 3*time.Second, "old login omits census", func() bool {
		d, err := h.srv.nodeDetail(time.Now(), "node-a", nil)
		return err == nil && d != nil && d.Machine.ParkMetrics == nil
	})
	_, d = getDetail(t, h, "/v1/nodes/node-a", "")
	b, _ := json.Marshal(d.Machine)
	if strings.Contains(string(b), "sessions_parked") {
		t.Fatalf("old node invented metrics: %s", b)
	}
}

// A 只协调 login (compute off) runs no session and sends no census; it must
// not blank the census of the machine's working login (2026-12-17: a pod with
// one read as no census — unknown, so working — and was held off every
// release). A login that runs sessions and sends none still blanks it (above).
func TestMachineParkCensusIgnoresComputeOffLogin(t *testing.T) {
	h := newFleetHarness(t)
	work := connectNode(t, h, "a", "node-a", "alpha", false)
	coord := connectNode(t, h, "b", "node-a", "alpha", false)
	p := control.EmptyParkMetrics()
	*p.SessionsWorking, *p.SessionsIdle = 0, 1
	beat(t, coord.c, control.Proto, control.Heartbeat{Hostname: "node-a", OSUser: "alpha", Compute: computeOff(), ObservedAt: time.Now()})
	beat(t, work.c, control.Proto, control.Heartbeat{Hostname: "node-a", OSUser: "alpha", ParkMetrics: p, ObservedAt: time.Now()})
	waitFor(t, 3*time.Second, "the working login's census, beside a coordinating one", func() bool {
		d, err := h.srv.nodeDetail(time.Now(), "node-a", nil)
		return err == nil && d != nil && d.Machine.ParkMetrics != nil && d.Machine.SessionsIdle != nil && *d.Machine.SessionsIdle == 1 && d.Machine.Online == 2
	})
}
