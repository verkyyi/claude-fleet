package api

import (
	"encoding/json"
	"errors"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

func TestWorkingLimitsParse(t *testing.T) {
	for in, want := range map[string]string{
		"":                        "off",
		"off":                     "off",
		"on":                      "trial=2,paid=4,member=0",
		"paid=6":                  "trial=2,paid=6,member=0",
		"free=1,member=3":         "trial=1,paid=4,member=3",
		"trial=0,paid=0,member=0": "trial=0,paid=0,member=0",
	} {
		l, err := ParseWorkingLimits(in)
		if err != nil || l.String() != want {
			t.Errorf("%q = %q %v; want %q", in, l.String(), err, want)
		}
	}
	for _, bad := range []string{"paid=x", "paid=101", "gold=3", "paid"} {
		if _, err := ParseWorkingLimits(bad); err == nil {
			t.Errorf("%q accepted", bad)
		}
	}
}

// claude-fleet#5795: a person's sessions working at once, counted across
// their machines, held by a line.
func TestWorkingLimitGate(t *testing.T) {
	h := newFleetHarness(t)
	st := h.srv.Store
	now := time.Now()
	p, err := st.AdoptPrincipal("p:5795aaaa-1111-4222-8333-444444444444", "wl", "wl", now)
	if err != nil {
		t.Fatal(err)
	}
	pid := p.ID
	for _, l := range [][3]string{{"pod-a", "wl", "ep_wl_a"}, {"mac-b", "wl", "ep_wl_b"}} {
		if _, err := st.RecordLoginAccount(p, l[0], l[1], l[2], "test", now); err != nil {
			t.Fatal(err)
		}
	}
	snap := func(ep, host, fid string, states ...string) {
		t.Helper()
		var ws []map[string]any
		for i, s := range states {
			ws = append(ws, map[string]any{"key": "scratch-" + string(rune('1'+i)), "state": s, "worker_id": fid + "/w" + string(rune('1'+i))})
		}
		b, _ := json.Marshal(ws)
		if _, err := st.RecordFleetSnapshot(ep, host, "wl", "mach-"+host, []store.FleetReport{{FleetID: fid,
			Name: "fleet", Repo: "o/r", Checkout: "/c", WorkerCount: len(states), WorkersJSON: string(b)}}, now); err != nil {
			t.Fatal(err)
		}
	}
	const fa, fb = "57950000-0000-4000-8000-00000000000a", "57950000-0000-4000-8000-00000000000b"
	// One working on each machine, plus ones that cost nothing.
	snap("ep_wl_a", "pod-a", fa, "working", "idle", "needs", "done")
	snap("ep_wl_b", "mac-b", fb, "working", "parked")
	if c, ok := h.srv.workingByPerson(now); !ok || c[pid] != 2 {
		t.Fatalf("working = %v %v; want 2 across both machines", c, ok)
	}
	queued := func(err error) bool { var f *FleetFault; return errors.As(err, &f) && f.Code == codeQueued }

	// Off (the default): nothing held.
	if err := h.srv.workGate(pid, "r1", "worker_start", "", now); err != nil {
		t.Fatalf("off held: %v", err)
	}
	// On; a member is not held by default, a trial is held at 2.
	setHubSetting(t, h.srv, WorkingLimitsKey, "on")
	if err := h.srv.workGate(pid, "r1", "worker_start", "", now); err != nil {
		t.Fatalf("member held: %v", err)
	}
	setHubSetting(t, h.srv, MemberLimitsPrefix+pid, MemberLimits{Until: now.Add(24 * time.Hour), Since: now}.String())
	err1 := h.srv.workGate(pid, "r2", "worker_start", "", now)
	if !queued(err1) || !strings.Contains(err1.Error(), "第 1 个") {
		t.Fatalf("trial at 2 working: %v", err1)
	}
	if err := h.srv.workGate(pid, "r3", "schedule", "", now); !queued(err) || !strings.Contains(err.Error(), "第 2 个") {
		t.Fatalf("second waiter: %v", err)
	}
	// One finishes: the head of the line goes in, the next still waits.
	snap("ep_wl_b", "mac-b", fb, "done", "parked")
	if err := h.srv.workGate(pid, "r3", "schedule", "", now); !queued(err) {
		t.Fatalf("r3 jumped the line: %v", err)
	}
	if err := h.srv.workGate(pid, "r2", "worker_start", "", now); err != nil {
		t.Fatalf("head with a free slot: %v", err)
	}
	// The admission is reserved until the beat shows it.
	if err := h.srv.workGate(pid, "r3", "schedule", "", now); !queued(err) {
		t.Fatalf("r3 passed on the reservation: %v", err)
	}
	// The person's own override: 0 = no limit.
	setHubSetting(t, h.srv, WorkingLimitPrefix+pid, "0")
	if err := h.srv.workGate(pid, "r4", "worker_start", "", now); err != nil {
		t.Fatalf("override 0 held: %v", err)
	}
	// The roster's view.
	setHubSetting(t, h.srv, WorkingLimitPrefix+pid, "3")
	v := h.srv.workingViews([]string{pid}, now)[pid]
	if v.Limit != 3 || v.Class != "override" || v.Queued != 1 {
		t.Fatalf("view = %+v", v)
	}
	// Admins are never held.
	if lim, class := h.srv.workingLimitOf("nobody-admin", map[string]string{WorkingLimitsKey: "on"}, now); lim != 0 || class != "member" {
		t.Fatalf("unknown person = %d %s", lim, class)
	}
}

// The gate on the start road (claude-fleet#5795): a start named at a fleet is
// answered QUEUED (429) at the limit, nothing reaches the node, and the same
// key asked again once a slot is free goes through.
func TestWorkingLimitOnStart(t *testing.T) {
	h, macD, macC, _, f4 := twoNodes(t)
	macD.beatLoad("mac-d", "frank", machineA, 1, 3, fakeFleet(t, machineA, "fleet-mac-d", writeRepo, "/u/frank/claude-fleet", 1))
	macC.beatLoad("mac-c", "frank", machineB, 0, 1, f4)
	time.Sleep(100 * time.Millisecond)
	frank, err := h.srv.Store.AdoptPrincipal("p:5795bbbb-1111-4222-8333-444444444444", "frank", "frank", time.Now())
	if err != nil {
		t.Fatal(err)
	}
	rows, err := h.srv.Store.Fleets()
	if err != nil {
		t.Fatal(err)
	}
	for _, r := range rows {
		if r.OSUser == "frank" {
			if _, err := h.srv.Store.RecordLoginAccount(frank, r.Hostname, r.OSUser, r.EndpointID, "test", time.Now()); err != nil {
				t.Fatal(err)
			}
		}
	}
	pid := frank.ID
	counts, _ := h.srv.workingByPerson(time.Now())
	n := counts[pid]
	if n < 1 {
		t.Fatalf("working = %v; want frank's sessions across both machines", counts)
	}
	setHubSetting(t, h.srv, WorkingLimitsKey, "on")
	setHubSetting(t, h.srv, WorkingLimitPrefix+pid, strconv.Itoa(n))
	before := macC.count()
	e := postFleet(t, h, "worker_start", map[string]any{"issue": 21, "fleet_id": f4.FleetID, "idempotency_key": "wl-1"}, 429)
	if errObj := e["error"].(map[string]any); errObj["code"] != codeQueued || !strings.Contains(errObj["message"].(string), "排队中（第 1 个）") {
		t.Fatalf("at the limit: %v", e)
	}
	if macC.count() != before {
		t.Fatal("a queued start reached the node")
	}
	setHubSetting(t, h.srv, WorkingLimitPrefix+pid, strconv.Itoa(n+1))
	postFleet(t, h, "worker_start", map[string]any{"issue": 21, "fleet_id": f4.FleetID, "idempotency_key": "wl-1"}, 200)
}
