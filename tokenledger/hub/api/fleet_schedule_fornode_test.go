package api

import (
	"context"
	"fmt"
	"strings"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/control"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/schedule"
)

// nodeScheduleFields is bin/fleet_schedule.py's FIELDS — what a login's
// runtime accepts before it refuses the whole schedule (the shared package's
// TestSpecFieldsNodeOrRunnerOnly holds the list to the script).
var nodeScheduleFields = map[string]bool{"id": true, "revision": true, "name": true, "prompt": true, "at": true, "cron": true,
	"timezone": true, "enabled": true, "deleted": true, "delivery": true, "repo": true, "entry": true, "agent": true, "model": true, "mcp": true}

// scheduleRuntime answers a schedule_control write the way a login's agent +
// fleet_schedule.py do: a field it does not know refuses the whole schedule.
func scheduleRuntime(env map[string]any) (any, *control.Error) {
	params, _ := env["params"].(map[string]any)
	spec, _ := params["schedule"].(map[string]any)
	status, result := "succeeded", map[string]any{"revision": spec["revision"]}
	unknown := []string{}
	for k := range spec {
		if !nodeScheduleFields[k] {
			unknown = append(unknown, k)
		}
	}
	if len(unknown) > 0 {
		status = "failed"
		result = map[string]any{"error": map[string]string{"code": "REFUSED",
			"message": "schedule: unsupported schedule fields: " + strings.Join(unknown, ", ") + "\n"}}
	}
	return map[string]any{"operation_id": env["operation_id"], "fleet_id": env["fleet_id"], "action": env["action"],
		"status": status, "result": result}, nil
}

func scheduleNode(t *testing.T) (*harness, *writeNode) {
	t.Helper()
	h, tok, _ := newVaultHarness(t)
	n := connectWriteNodeCaps(t, h, tok, control.CapRead, control.CapWrite,
		schedule.Capability, schedule.AgentCapability, schedule.ModelCapability, schedule.MCPCapability)
	n.answer = scheduleRuntime
	return h, n
}

// 2026-12-05: a schedule saved after #5836 carries engine ("full"); the hub
// sent it as is and a login's runtime refused the whole schedule, pending
// forever. The hub now sends the runtime's form (schedule.ForNode), and a row
// already stuck — pending, its apply operation failed under the same key —
// syncs on the next pass with no node upgrade and no hand step.
func TestScheduleRunnerOnlyFieldsNeverReachTheNode(t *testing.T) {
	h, n := scheduleNode(t)
	now := time.Now()
	row, e := h.srv.Store.SaveSchedule(pAlice, "create", "create", store.Schedule{Endpoint: "ep_alice-mac-c", Hostname: "mac-c", Login: "alice",
		Spec: schedule.Spec{ID: "schedule-engine", Revision: 1, Name: "周报", Prompt: "write the weekly", At: "08:00",
			Timezone: "Asia/Shanghai", Enabled: true, Engine: "full", EngineSet: true, Site: "global"}}, 0, now)
	if e != nil {
		t.Fatal(e)
	}
	// the stuck state: an earlier hub's apply, refused, under the key this one uses
	key := scheduleHash(fmt.Sprintf("schedule-%s-%d-%s-%s", row.Spec.ID, row.Spec.Revision, "apply", ""))
	stale := `{"error":{"code":"REFUSED","message":"schedule: unsupported schedule fields\n"}}`
	if e = h.srv.Store.InsertFleetOperation(store.FleetOperation{ID: "schedule-" + key, Actor: pAlice, Idem: key, Action: "schedule_control",
		Request: "{}", Status: "failed", Result: stale, Created: now, Updated: now, TaskOwner: pAlice}); e != nil {
		t.Fatal(e)
	}
	if e = h.srv.Store.ScheduleSynced(row, "pending", "runtime has not confirmed apply: "+stale, "{}"); e != nil {
		t.Fatal(e)
	}
	h.srv.installSchedule(context.Background(), row)
	got, e := h.srv.Store.Schedule(pAlice, row.Spec.ID)
	if e != nil {
		t.Fatal(e)
	}
	if got.SyncState != "synced" || got.SyncNote != "" {
		t.Fatalf("sync %q %q; want synced", got.SyncState, got.SyncNote)
	}
	if got.Spec.Engine != "full" || !got.Spec.EngineSet || got.Spec.Site != "global" {
		t.Fatalf("the hub's own record lost the runner fields: %+v", got.Spec)
	}
	n.mu.Lock()
	defer n.mu.Unlock()
	if len(n.writes) != 1 {
		t.Fatalf("writes %d; want 1", len(n.writes))
	}
	w := n.writes[0]
	if w["operation_id"] != "schedule-"+key {
		t.Fatalf("operation %v; want the stuck one re-sent", w["operation_id"])
	}
	spec := w["params"].(map[string]any)["schedule"].(map[string]any)
	for _, k := range schedule.RunnerOnly {
		if _, ok := spec[k]; ok {
			t.Fatalf("node was sent runner-only %q: %v", k, spec)
		}
	}
}

// A refusal's sync note is the runtime's own words, not a clipped JSON blob.
func TestScheduleRefusalNoteSaysWhy(t *testing.T) {
	h, n := scheduleNode(t)
	n.answer = func(env map[string]any) (any, *control.Error) {
		return map[string]any{"operation_id": env["operation_id"], "fleet_id": env["fleet_id"], "action": env["action"], "status": "failed",
			"result": map[string]any{"error": map[string]string{"code": "REFUSED", "message": "schedule: unsupported schedule fields: colour\n"}}}, nil
	}
	row, e := h.srv.Store.SaveSchedule(pAlice, "create", "create", store.Schedule{Endpoint: "ep_alice-mac-c", Hostname: "mac-c", Login: "alice",
		Spec: schedule.Spec{ID: "schedule-refused", Revision: 1, Name: "Brief", Prompt: "brief", At: "08:00", Timezone: "Asia/Shanghai", Enabled: true}}, 0, time.Now())
	if e != nil {
		t.Fatal(e)
	}
	h.srv.installSchedule(context.Background(), row)
	got, _ := h.srv.Store.Schedule(pAlice, row.Spec.ID)
	if want := "runtime refused apply (REFUSED): schedule: unsupported schedule fields: colour"; got.SyncState != "pending" || got.SyncNote != want {
		t.Fatalf("sync %q %q; want pending %q", got.SyncState, got.SyncNote, want)
	}
}

func TestScheduleRefusalForms(t *testing.T) {
	for _, c := range []struct{ status, result, want string }{
		{"failed", `{"error":{"code":"REFUSED","message":"wrong login"}}`, "runtime refused apply (REFUSED): wrong login"},
		{"unknown", `{"error":{"code":"TIMEOUT","message":"the node did not acknowledge"}}`, "runtime has not confirmed apply (TIMEOUT): the node did not acknowledge"},
		{"failed", `{"error":{"message":"line one\n  line two"}}`, "runtime refused apply: line one line two"},
		{"failed", `not json`, "runtime has not confirmed apply: not json"},
		{"failed", `{"error":{"code":"X","message":"  "}}`, `runtime has not confirmed apply: {"error":{"code":"X","message":"  "}}`},
	} {
		if got := scheduleRefusal("apply", c.status, c.result); got != c.want {
			t.Errorf("%s %s: %q; want %q", c.status, c.result, got, c.want)
		}
	}
}
