package api

import (
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credvault"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

func TestNativeHandoffOwnerDeviceAndPool(t *testing.T) {
	h, d, c, fleet, _ := sessHarness(t)
	const owner = "gh:1005"
	enablePeople(t, h, owner, pBob)
	st := h.srv.Store
	now := time.Now()
	task, err := st.CreateFleetTask(store.FleetTask{Owner: owner, Title: "example", AuthorityVersion: 1, Agent: "codex", RequestedAgent: "codex", ResolvedAgent: "codex", RequestPayload: "{}"}, "native-1", now)
	if err != nil {
		t.Fatal(err)
	}
	fl, err := st.Fleet(fleet)
	if err != nil {
		t.Fatal(err)
	}
	i := nativeIntent{Action: "prepare", Task: task.Ref, ID: task.FID, Native: "22222222-1234-4234-8234-111111111111", Run: "33333333-1234-4234-8234-111111111111"}
	_, err = st.ApplyFleetIDEvents(store.FleetIDPush{Owner: owner, EndpointID: fl.EndpointID, Machine: "mac-d", Login: "frank", ID: i.ID, Events: []map[string]any{
		{"ev": "opened", "seq": float64(1), "id": i.ID, "ts": float64(now.Unix()), "agent": "codex", "task": i.Task},
		{"ev": "native", "seq": float64(2), "id": i.ID, "ts": float64(now.Unix()), "agent": "codex", "native": i.Native, "trigger": "startup"},
	}})
	if err != nil {
		t.Fatal(err)
	}
	observe := func(state string, n int) {
		t.Helper()
		rows := []map[string]any{}
		for k := 0; k < n; k++ {
			// Match fleet_control.cold_workers, including the separate project key.
			rows = append(rows, map[string]any{"worker_id": fleet + "/" + i.ID, "identity": i.ID, "state": state,
				"agent": "codex", "cold": true, "window_id": "", "worktree": "/workspace/project",
				"key": "o-r:issue-7", "issue": 7, "repo": "o/r"})
		}
		raw, _ := json.Marshal(rows)
		raw = consistentWorkers(fleet, raw, h.srv.setting(NativeHandoffKey), "off")
		if reject, err := st.RecordFleetSnapshot(fl.EndpointID, "mac-d", "frank", machineA, []store.FleetReport{{FleetID: fleet, Name: "fleet", State: "running", WorkersJSON: string(raw)}}, time.Now()); err != nil || len(reject) > 0 {
			t.Fatalf("observe: %v %v", reject, err)
		}
	}
	observe("parked", 1)
	node := func(dev, action string, want int) map[string]any {
		t.Helper()
		j := i
		j.Action = action
		code, out := sessDo(t, h, "POST", NodeNativeHandoffPath, dev, "", j)
		if code != want {
			t.Fatalf("node %s: got %d %v want %d", action, code, out, want)
		}
		return out
	}
	user := func(p, action string, want int) map[string]any {
		t.Helper()
		j := i
		j.Action = action
		code, out := jsonAsPerson(t, h, "POST", NativeHandoffPath, p, j)
		if code != want {
			t.Fatalf("person %s: got %d %v want %d", action, code, out, want)
		}
		return out
	}
	node(d, "prepare", 403)
	checkCap := func(expected any) {
		t.Helper()
		code, meta := sessDo(t, h, "GET", NodeIDsPath+"/capabilities", d, "", nil)
		if code != 200 || meta["native_handoff"] != expected || meta["named"] != true {
			t.Fatalf("capabilities: %d %+v", code, meta)
		}
	}
	checkCap(nil)
	exerciseNativeSetup(t, h, owner, i)
	// A global operator login is not an alias for the personal ID ledger.
	checkCap(nil)
	node(d, "prepare", 403)
	h.srv.FleetAdmins = []string{"_fleetadmin"}
	checkCap("fleet-native-codex/2")
	// Selecting an ID does not reinterpret an earlier sanitized snapshot.
	node(d, "probe", 404)
	observe("parked", 1)
	node(d, "prepare", 404)
	if err = h.srv.Vault.Put(store.PoolPrincipal, credvault.Codex, "poolcx", credvault.Secret{RefreshToken: "test-only", AccountID: "example"}); err != nil {
		t.Fatal(err)
	}
	rec, err := st.FleetIDOf(owner, i.ID)
	if err != nil || !coldIdentity(i, task, rec, owner) {
		t.Fatalf("fixture: %v owner=%s task=%s/%s agent=%s/%s/%s n=%d attempt=%v state=%s", err, rec.Owner, i.Task, rec.Task, rec.Agent, task.Agent, task.ResolvedAgent, len(rec.Natives), task.AttemptID != "", task.State)
	}
	node(c, "prepare", 403)
	node(d, "approve", 400)
	start := func(dev string, j nativeIntent, want int) {
		t.Helper()
		j.Action = "start"
		if j.Workspace == "" {
			j.Workspace = "/workspace/project"
		}
		code, _ := sessDo(t, h, "POST", nativeSessionPath, dev, "", j)
		if code != want {
			t.Fatalf("manager launch: got %d want %d", code, want)
		}
	}
	observe("working", 1)
	node(d, "prepare", 404)
	observe("parked", 2)
	node(d, "prepare", 404)
	observe("parked", 1)
	if node(d, "probe", 200)["state"] != "available" {
		t.Fatal("missing readiness check")
	}
	if r := node(d, "allocation", 200); r["auto"] != true || r["assigned"] != false || len(r) != 7 {
		t.Fatal("unexpected cold allocation metadata")
	}
	node(d, "status", 404)
	if node(d, "prepare", 200)["state"] != "requested" {
		t.Fatal("missing review")
	}
	node(d, "prepare", 409)
	node(d, "release", 409)
	node(d, "usage", 409)
	start(d, i, 409)
	start(c, i, 403)
	user(pBob, "review", 404)
	user(owner, "review", 200)
	user(owner, "prepare", 400)
	page := nativeReviewTestPage(t, h, i)
	page(pBob, "", 404)
	page(pBob, "approve", 404)
	body := page(owner, "", 200)
	if !strings.Contains(body, "最长 4 小时") || !strings.Contains(body, "不自动续期") {
		t.Fatal("execution lifetime must be visible before review")
	}
	if !strings.Contains(body, "确认本次接管") || !strings.Contains(body, i.Task) || strings.Contains(body, "poolcx") || strings.Contains(body, "test-only") {
		t.Fatal("review scope")
	}
	if node(d, "status", 200)["state"] != "requested" {
		t.Fatal("visiting the page must not approve")
	}
	page(owner, "approve", 303)
	page(owner, "approve", 409)
	if strings.Contains(page(owner, "", 200), "<form") {
		t.Fatal("review can no longer be submitted")
	}
	user(owner, "approve", 400)
	if node(d, "status", 200)["state"] != "approved" {
		t.Fatal("node could not see approval")
	}
	if creds, err := st.SessionCreds(false, time.Now(), 20); err != nil || len(creds) != 0 {
		t.Fatal("handoff must not issue any credential")
	}
	other := i
	other.Run = "55555555-1234-4234-8234-111111111111"
	start(d, other, 409)
	shift := i
	shift.Workspace = "/other"
	start(d, shift, 404)
	observe("active", 1)
	node(d, "status", 404)
	start(d, i, 404)
	observe("parked", 1)
	// A cold record cannot override a conflicting owner. Retain the original
	// same-owner subscription policy for both handoff and handback.
	previous := store.SessionCred{ID: "older", PrincipalID: owner, WorkerID: fleet + "/" + i.ID, EndpointID: fl.EndpointID,
		Machine: "mac-d", OSUser: "frank", Providers: []string{"codex"}, IssuedAt: now.Add(-time.Hour), ExpiresAt: now.Add(time.Hour)}
	if err := st.AddSessionCred(previous); err != nil {
		t.Fatal(err)
	}
	otherOwner := previous
	otherOwner.ID, otherOwner.PrincipalID = "other", pBob
	if err := st.AddSessionCred(otherOwner); err != nil {
		t.Fatal(err)
	}
	node(d, "probe", 409)
	start(d, i, 409)
	if _, err := st.RevokeSessionCred(otherOwner.ID, "operator", "fixture", time.Now()); err != nil {
		t.Fatal(err)
	}
	node(d, "probe", 200)
	start(d, i, 200)
	claimed := node(d, "status", 200)
	if claimed["state"] != "claimed" {
		t.Fatal("missing atomic execution claim")
	}
	start(d, i, 409)
	node(d, "release", 409)
	active, err := st.SessionCredsForWorker(fleet+"/"+i.ID, time.Now())
	if err != nil || len(active) != 2 || active[1].ID != previous.ID || active[0].PrincipalID != owner || active[0].EndpointID != fl.EndpointID ||
		len(active[0].Providers) != 1 || active[0].Providers[0] != credvault.Codex {
		t.Fatal("unexpected execution scope")
	}
	if claimed["until"] != float64(active[0].ExpiresAt.Unix()) || active[0].ExpiresAt.Sub(active[0].IssuedAt) > SessionCredTTL {
		t.Fatal("reported deadline must match the actual execution")
	}
	if r := node(d, "usage", 200); r["usage"] != "pending" || len(r) != 5 {
		t.Fatal("a launch is not evidence of account use")
	}
	window, err := st.NativeHandoffForOwner(owner, i.Run)
	if err != nil {
		t.Fatal(err)
	}
	from, _, err := st.NativeUsageWindow(window, time.Now())
	if err != nil {
		t.Fatal(err)
	}
	reported := func() string {
		w := httptest.NewRecorder()
		h.srv.nativeUsage(w, window, i.ID, from.Add(time.Minute))
		var v map[string]string
		if err := json.Unmarshal(w.Body.Bytes(), &v); err != nil || len(v) != 5 {
			t.Fatal("unexpected usage receipt")
		}
		return v["usage"]
	}
	event := store.PoolUsage{Principal: owner, WorkerID: previous.WorkerID, Provider: "codex", Account: "fixture", Out: 8, Requests: 1, At: from.Add(-time.Second)}
	if err := st.AddPoolUsage(event); err != nil || reported() != "pending" {
		t.Fatal("usage from a previous launch")
	}
	event.At = from
	event.WorkerID = "different"
	if err := st.AddPoolUsage(event); err != nil || reported() != "pending" {
		t.Fatal("usage from another worker")
	}
	event.WorkerID = previous.WorkerID
	if err := st.AddPoolUsage(event); err != nil || reported() != "observed" {
		t.Fatal("expected execution usage")
	}
	if code, _ := sessDo(t, h, "DELETE", "/v1/fleet/session-cred/"+active[0].ID+"?reason=native-exit", d, "", nil); code != 200 {
		t.Fatalf("exit receipt: got %d", code)
	}
	if err := st.SetFleetSetting(NativeHandoffKey, "off", now); err != nil {
		t.Fatal(err)
	}
	checkCap(nil)
	node(d, "probe", 404)
	start(d, i, 404)
	original := i
	i.Native = other.Run
	node(d, "release", 404)
	i = original
	observe("working", 1)
	if node(d, "release", 200)["state"] != "released" {
		t.Fatal("missing release")
	}
	if node(d, "status", 200)["state"] != "released" {
		t.Fatal("the issuing node must be able to confirm exit while admission is disabled")
	}
	if live, err := st.SessionCredsForWorker(previous.WorkerID, time.Now()); err != nil || len(live) != 1 || live[0].ID != previous.ID {
		t.Fatal("handback changed the prior assignment")
	}
	if err := st.SetFleetSetting(NativeHandoffKey, i.ID, now); err != nil {
		t.Fatal(err)
	}
	observe("parked", 1)
	start(d, i, 409)
	node(d, "prepare", 409)
	i = other
	page = nativeReviewTestPage(t, h, i)
	node(d, "prepare", 200)
	page(owner, "decline", 303)
	start(d, i, 409)
}

func nativeReviewTestPage(t *testing.T, h *harness, i nativeIntent) func(string, string, int) string {
	t.Helper()
	return func(who, action string, want int) string {
		t.Helper()
		method := "GET"
		var input io.Reader
		if action != "" {
			method = "POST"
			input = strings.NewReader(url.Values{"action": {action}, "run": {i.Run}}.Encode())
		}
		req, _ := http.NewRequest(method, h.http.URL+NativeHandoffPath+"?run="+i.Run, input)
		if action != "" {
			req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
			req.Header.Set("Origin", h.http.URL)
		}
		req.AddCookie(personCookie(who, ""))
		c := http.Client{CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
		resp, err := c.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		defer resp.Body.Close()
		body, _ := io.ReadAll(resp.Body)
		if resp.StatusCode != want || resp.Header.Get("Cache-Control") != "no-store" {
			t.Fatalf("page=%d want=%d", resp.StatusCode, want)
		}
		return string(body)
	}
}
