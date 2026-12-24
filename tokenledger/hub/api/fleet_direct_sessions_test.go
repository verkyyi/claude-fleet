package api

import (
	"encoding/json"
	"net/http"
	"reflect"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store/storetest"
)

// A direct session is one a login runs at its own shell, outside any fleet
// window (bin/fleet_direct_sessions.py): a Claude Code background session, a
// `claude` or `codex` typed in a terminal. The node reports it next to the
// fleet's windows, marked kind "direct", with no worker_id and no identity.
// The hub relays the row as it came and does nothing else with it: it is no
// session of the machine's count, no row of the console's list, no lease and
// no «legacy execution»; only one really working holds a pod's roll.

const directRow = `{"kind":"direct","name":"nightly","state":"working","agent":"claude","park_na":true,` +
	`"born":1700000000,"direct":{"type":"background","id":"ab12cd34","session_id":"00000000-0000-4000-8000-000000000001","cwd":"/w/app","pid":4242,"state":"working"}}`

func TestDirectSessionRowIsRelayedAndCountedNowhere(t *testing.T) {
	h, _, macC, _, f4 := twoNodes(t)
	var ws []json.RawMessage
	if err := json.Unmarshal(f4.Workers, &ws); err != nil || len(ws) != 1 {
		t.Fatalf("fixture: %s %v", f4.Workers, err)
	}
	// as the node agent sends it: the row in the list, Count the windows alone
	f4.Workers, _ = json.Marshal(append(ws, json.RawMessage(directRow)))
	macC.beatLoad("mac-c", "frank", machineB, 1, 1, f4)
	var want map[string]any
	json.Unmarshal([]byte(directRow), &want)

	var got map[string]any
	waitFor(t, 3*time.Second, "the direct row in fleet_sessions", func() bool {
		got = getFleet(t, h, "/v1/fleet/fleet_sessions", 200)
		for _, x := range got["sessions"].([]any) {
			if w, _ := x.(map[string]any)["worker"].(map[string]any); w["kind"] == "direct" {
				return true
			}
		}
		return false
	})
	seen := 0
	for _, x := range got["sessions"].([]any) {
		s := x.(map[string]any)
		w, _ := s["worker"].(map[string]any)
		if w["kind"] != "direct" {
			continue
		}
		seen++
		if s["worker_id"] != nil || s["machine_name"] != "mac-c" || s["os_user"] != "frank" {
			t.Fatalf("direct session = %v; want it unaddressed, on its machine and login", s)
		}
		if !reflect.DeepEqual(w, want) {
			t.Fatalf("the row was changed on the way:\n got %v\nwant %v", w, want)
		}
	}
	if seen != 1 {
		t.Fatalf("direct rows in fleet_sessions = %d, want 1: %v", seen, got["sessions"])
	}
	for _, x := range got["nodes"].([]any) {
		if n := x.(map[string]any); n["machine_name"] == "mac-c" && n["sessions"] != float64(1) {
			t.Fatalf("mac-c sessions = %v; a direct session is none of the machine's count (want 1)", n["sessions"])
		}
	}
	if b, _ := got["board"].(map[string]any); b != nil {
		for _, x := range b["rows"].([]any) {
			if r := x.(map[string]any); r["title"] == "nightly" || r["name"] == "nightly" {
				t.Fatalf("the console's list shows a direct session: %v", r)
			}
		}
	}
}

func TestDirectSessionRowIsNoBoardRowLeaseOrLegacyExecution(t *testing.T) {
	var w map[string]any
	json.Unmarshal([]byte(directRow), &w)
	s := &Server{Store: storetest.OpenFleet(t)}
	b, err := s.buildBoard("gh:1", []FleetSession{{Worker: w, MachineName: "mac-c", OSUser: "frank", Availability: "online"}}, time.Now())
	if err != nil || len(b.Rows) != 0 {
		t.Fatalf("board rows = %+v (%v); a row with no id is not listed", b.Rows, err)
	}

	ss, ok := parseWorkerSessions("f-1", "o/r", `[{"worker_id":"f-1/issue-7","issue":7},`+directRow+`]`)
	if !ok || len(ss) != 1 || ss[0].WorkerID != "f-1/issue-7" {
		t.Fatalf("lease sessions = %+v ok=%v; want the window alone", ss, ok)
	}

	raw := consistentWorkers("f-1", json.RawMessage("["+directRow+"]"), "off", "off")
	var out, want []map[string]any
	json.Unmarshal(raw, &out)
	json.Unmarshal([]byte("["+directRow+"]"), &want)
	if !reflect.DeepEqual(out, want) {
		t.Fatalf("ingestion changed the row: %s", raw)
	}
}

// The admin overview counts fleet sessions: a direct one is in neither the
// totals nor a person's.
func TestAdminOverviewLeavesDirectSessionsOut(t *testing.T) {
	h, admin, _ := adminViewsHarness(t)
	fid := "11111111-1111-4111-8111-111111111111"
	ws := `[{"key":"issue-1","state":"working","worker_id":"` + fid + `/w-issue-1"},` + directRow + `]`
	if _, err := h.srv.Store.RecordFleetSnapshot("ep_mini", "mini", "ivan", "mach-mini", []store.FleetReport{{FleetID: fid,
		Name: "fleet", Repo: "o/r", Checkout: "/c", WorkerCount: 1, WorkersJSON: ws}}, time.Now()); err != nil {
		t.Fatal(err)
	}
	var ov AdminOverview
	if code := getJSON(t, h, admin, AdminOverviewPath+"?since=2026-08-31T00:00:00Z", &ov); code != http.StatusOK {
		t.Fatalf("admin %s = %d", AdminOverviewPath, code)
	}
	if ov.Totals.Sessions != 2 || ov.Totals.Running != 2 {
		t.Fatalf("totals = %+v; want the two fleet sessions, the working direct one left out", ov.Totals)
	}
}

// What a direct row's state says to the pod roll and sleep: one with a turn
// running is live work on the pod, an idle, ended or unreadable one is not.
func TestDirectSessionStateHoldsARollOnlyWhileWorking(t *testing.T) {
	for state, want := range map[string]bool{"working": true, "idle": false, "done": false, "exited": false, "unknown": false} {
		var w podWorker
		json.Unmarshal([]byte(`{"kind":"direct","state":"`+state+`","direct":{"type":"background","id":"a1"}}`), &w)
		if podBusy(w) != want {
			t.Errorf("state %s: busy=%v, want %v", state, podBusy(w), want)
		}
	}
}

// A direct session is not one of a person's fleet sessions: one with a turn
// running is not counted against their working limit (a start of theirs is not
// queued behind it), and is not a session whose usage the hub expects to hear
// (run on the person's own subscription it would read as «usage silent»).
func TestDirectSessionIsNoFleetSessionOfThePersons(t *testing.T) {
	h := newFleetHarness(t)
	st := h.srv.Store
	now := time.Now()
	p, err := st.AdoptPrincipal("p:60730000-1111-4222-8333-444444444444", "ds", "ds", now)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := st.RecordLoginAccount(p, "mac-d", "ds", "ep_ds_d", "test", now); err != nil {
		t.Fatal(err)
	}
	const fid = "60730000-0000-4000-8000-00000000000d"
	workers := `[{"key":"scratch-1","state":"working","agent":"claude","worker_id":"` + fid + `/w1"},` + directRow + `]`
	if _, err := st.RecordFleetSnapshot("ep_ds_d", "mac-d", "ds", "mach-mac-d", []store.FleetReport{{FleetID: fid,
		Name: "fleet", Repo: "o/r", Checkout: "/c", WorkerCount: 1, WorkersJSON: workers}}, now); err != nil {
		t.Fatal(err)
	}
	if c, ok := h.srv.workingByPerson(now); !ok || c[p.ID] != 1 {
		t.Fatalf("working = %v %v; want 1: the window, not the direct session beside it", c, ok)
	}
	if got := workingAgents(store.FleetRow{Agent: "claude", WorkersJSON: workers}); got["claude"] != 1 || len(got) != 1 {
		t.Fatalf("working agents = %v; want the window's claude alone", got)
	}
}
