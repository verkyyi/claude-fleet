package api

import (
	"encoding/json"
	"strings"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

func TestNativeClaudeCheck(t *testing.T) {
	h, node, other, fleet, _ := sessHarness(t)
	const owner = "gh:1005"
	enablePeople(t, h, owner, pBob)
	h.srv.FleetAdmins = []string{"_fleetadmin"}
	st := h.srv.Store
	now := time.Now()
	task, err := st.CreateFleetTask(store.FleetTask{Owner: owner, Title: "example", AuthorityVersion: 1, Agent: "claude", RequestedAgent: "claude", ResolvedAgent: "claude", RequestPayload: "{}"}, "claude-check", now)
	if err != nil {
		t.Fatal(err)
	}
	fl, err := st.Fleet(fleet)
	if err != nil {
		t.Fatal(err)
	}
	i := nativeIntent{Action: "prepare", Task: task.Ref, ID: task.FID, Native: "22222222-1234-4234-8234-111111111111", Run: "33333333-1234-4234-8234-111111111111"}
	_, err = st.ApplyFleetIDEvents(store.FleetIDPush{Owner: owner, EndpointID: fl.EndpointID, Machine: "mac-d", Login: "frank", ID: i.ID, Events: []map[string]any{
		{"ev": "opened", "seq": float64(1), "id": i.ID, "ts": float64(now.Unix()), "agent": "claude", "task": i.Task},
		{"ev": "native", "seq": float64(2), "id": i.ID, "ts": float64(now.Unix()), "agent": "claude", "native": i.Native, "trigger": "startup"},
	}})
	if err != nil {
		t.Fatal(err)
	}
	set := func(key, val string) {
		t.Helper()
		if err := st.SetFleetSetting(key, val, time.Now()); err != nil {
			t.Fatal(err)
		}
	}
	// The unrelated Codex selector has to stay live throughout Claude review.
	set(NativeHandoffKey, i.Run)
	observe := func(agent, state string, count int) {
		t.Helper()
		rows := []map[string]any{}
		for k := 0; k < count; k++ {
			rows = append(rows, map[string]any{"worker_id": fleet + "/" + i.ID, "identity": i.ID, "state": state, "agent": agent,
				"cold": true, "window_id": "", "worktree": "/workspace/project", "key": "o-r:issue-7", "issue": 7, "repo": "o/r"})
		}
		raw, _ := json.Marshal(rows)
		raw = consistentWorkers(fleet, raw, h.srv.setting(NativeHandoffKey), h.srv.setting(NativeClaudeHandoffKey))
		rejected, err := st.RecordFleetSnapshot(fl.EndpointID, "mac-d", "frank", machineA, []store.FleetReport{{FleetID: fleet, Name: "fleet", State: "running", WorkersJSON: string(raw)}}, time.Now())
		if err != nil || len(rejected) != 0 {
			t.Fatalf("snapshot: %v", err)
		}
	}
	check := func(device string, want int) map[string]any {
		t.Helper()
		code, out := sessDo(t, h, "GET", NodeIDsPath+"/"+i.ID+"/native-claude", device, "", nil)
		if code != want {
			t.Fatalf("Claude check: got %d want %d", code, want)
		}
		return out
	}
	observe("claude", "parked", 1)
	check(node, 404)
	exerciseProviderSetup(t, h, owner, i, NativeClaudeHandoffKey)
	check(node, 404)
	observe("claude", "parked", 1)
	check(node, 404)
	// In-memory eligibility fixture only. A model or a sign-in is never needed.
	if err := st.PutCredential(owner, "claude", "fixture", []byte("fixture"), "", nil, now); err != nil {
		t.Fatal(err)
	}
	check(other, 404)
	observe("codex", "parked", 1)
	check(node, 404)
	observe("claude", "working", 1)
	check(node, 404)
	observe("claude", "parked", 2)
	check(node, 404)
	observe("claude", "parked", 1)
	found := check(node, 200)
	if len(found) != 12 || found["protocol"] != claudeCheckVersion || found["provider"] != "claude" ||
		found["id"] != i.ID || found["native"] != i.Native || found["node"] != "mac-d" ||
		found["worker"] != fleet+"/"+i.ID || found["task"] != task.Ref || found["attempt"] != task.AttemptID ||
		found["generation"] != float64(task.Generation) || found["workspace"] != "/workspace/project" ||
		found["candidates"] != float64(1) || found["can_start"] != false {
		t.Fatal("bad Claude projection")
	}
	code, caps := sessDo(t, h, "GET", NodeIDsPath+"/capabilities", node, "", nil)
	advertised, _ := caps["native_claude_check"].(map[string]any)
	if code != 200 || caps["native_claude_execution"] != claudeExecutionVersion || advertised["id"] != i.ID || advertised["protocol"] != claudeCheckVersion {
		t.Fatal("check not advertised")
	}
	if _, err := st.NativeHandoffForOwner(owner, i.Run); err == nil || h.srv.setting(NativeHandoffKey) != i.Run {
		t.Fatal("review altered an execution record or Codex selector")
	}
	call := func(action, tree string, want int, state string) {
		t.Helper()
		cmd := i
		cmd.Action, cmd.Workspace = action, tree
		code, out := sessDo(t, h, "POST", NodeNativeHandoffPath, node, "", cmd)
		if code != want {
			t.Fatalf("%s got %d want %d", action, code, want)
		}
		if code == 200 && (len(out) != 8 || out["provider"] != "claude" || out["state"] != state || out["task"] != i.Task || out["id"] != i.ID || out["native"] != i.Native || out["run"] != i.Run || out["node"] != "mac-d") {
			t.Fatalf("unexpected %s projection %+v", action, out)
		}
	}
	const tree = "/workspace/project"
	call("claude-prepare", "/other", 404, "")
	call("claude-prepare", tree, 200, "requested")
	call("claude-prepare", tree, 409, "")
	call("claude-claim", tree, 409, "")
	call("claude-release", "", 409, "")
	call("status", "", 404, "")
	page := nativeReviewTestPage(t, h, i)
	page(pBob, "", 404)
	doc := page(owner, "", 200)
	if !strings.Contains(doc, "CLAUDE") || !strings.Contains(doc, "执行权") || strings.Contains(doc, "CODEX") || strings.Contains(doc, "fixture") {
		t.Fatal("Claude review page mismatch")
	}
	call("claude-status", "", 200, "requested")
	page(owner, "approve", 303)
	call("claude-status", "", 200, "approved")
	page(owner, "approve", 409)
	call("claude-claim", "/other", 404, "")
	observe("claude", "working", 1)
	call("claude-claim", tree, 404, "")
	observe("claude", "parked", 1)
	call("claude-claim", tree, 200, "claimed")
	call("claude-claim", tree, 409, "")
	call("claude-status", "", 200, "claimed")
	call("release", "", 404, "")
	if creds, err := st.SessionCreds(false, time.Now(), 20); err != nil || len(creds) != 0 {
		t.Fatal("execution approval changed CRED")
	}
	if h.srv.setting(NativeHandoffKey) != i.Run {
		t.Fatal("changed Codex gate")
	}
	// Even when an operator picks the wrong provider, Codex cannot start Claude.
	set(NativeHandoffKey, i.ID)
	if code, _ := sessDo(t, h, "POST", NodeNativeHandoffPath, node, "", i); code != 404 {
		t.Fatal("Claude entered Codex admission")
	}
	set(NativeClaudeHandoffKey, "off")
	check(node, 404)

	call("claude-status", "", 404, "")
	call("claude-release", "", 200, "released")
	call("claude-release", "", 409, "")
	call("claude-status", "", 200, "released")
	set(NativeHandoffKey, "off")
	set(NativeClaudeHandoffKey, i.ID)
	observe("claude", "parked", 1)
	i.Run = "77777777-1234-4234-8234-111111111111"
	call("claude-prepare", tree, 200, "requested")
	exerciseSignedNativeReview(t, h, i, node, tree)
	call("claude-status", "", 200, "approved")
	call("claude-claim", tree, 200, "claimed")
	call("claude-release", "", 200, "released")
}
