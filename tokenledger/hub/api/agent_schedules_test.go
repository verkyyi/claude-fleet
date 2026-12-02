package api

import (
	"errors"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/schedule"
)

// The schedule tools: the person's own schedules through the console's road,
// a write held to the grant, the operator's door refused, a stale revision
// refused, and create defaulting the result to WeChat.
func TestScheduleToolsOwnRoadAndGrant(t *testing.T) {
	h := newFleetHarness(t)
	bob := store.Schedule{Spec: schedule.Spec{ID: "schedule-bob", Revision: 1, Name: "Bob's", Prompt: "bob only", At: "07:00", Timezone: "Asia/Shanghai", Enabled: true}}
	if _, e := h.srv.Store.SaveSchedule(pBob, "create", "create", bob, 0, time.Now()); e != nil {
		t.Fatal(e)
	}
	list, err := h.srv.CallSessionTool(agentReq(pAlice), "schedules_list", map[string]any{})
	if err != nil {
		t.Fatal(err)
	}
	if n := len(list.(map[string]any)["schedules"].([]any)); n != 0 {
		t.Fatalf("alice sees %d schedules; want none of bob's", n)
	}
	if _, err := h.srv.CallSessionTool(agentReq(pAlice), "schedule_get", map[string]any{"id": "schedule-bob"}); err == nil {
		t.Fatal("alice read bob's schedule")
	}

	create := map[string]any{"name": "早报", "prompt": "Write a short brief on AI news.", "cron": "0 8 * * *", "idempotency_key": "c1"}
	var f *FleetFault
	if _, err := h.srv.CallSessionTool(agentReq(pAlice), "schedule_create", create); !errors.As(err, &f) || f.Scope != "worker:start" {
		t.Fatalf("create without worker:start = %v; want the scope refusal", err)
	}
	got, err := h.srv.CallSessionTool(agentReq(pAlice, "worker:start"), "schedule_create", create)
	if err != nil {
		t.Fatal(err)
	}
	row, err := h.srv.Store.Schedule(pAlice, got.(map[string]any)["schedule"].(map[string]any)["spec"].(map[string]any)["id"].(string))
	if err != nil {
		t.Fatal(err)
	}
	if !row.Spec.Delivery.WeChat || row.Spec.Cron != "0 8 * * *" || row.Spec.Timezone != "Asia/Shanghai" {
		t.Fatalf("created %+v; want cron kept, Shanghai, WeChat delivery by default", row.Spec)
	}
	again, err := h.srv.CallSessionTool(agentReq(pAlice, "worker:start"), "schedule_create", create)
	if err != nil {
		t.Fatal(err)
	}
	if id := again.(map[string]any)["schedule"].(map[string]any)["spec"].(map[string]any)["id"]; id != row.Spec.ID {
		t.Fatalf("same idempotency_key made %v; want %s again", id, row.Spec.ID)
	}

	pause := map[string]any{"id": row.Spec.ID, "revision": float64(row.Spec.Revision), "action": "pause", "idempotency_key": "p1"}
	if _, err := h.srv.CallSessionTool(agentReq(pAlice, "worker:start"), "schedule_update", pause); err != nil {
		t.Fatal(err)
	}
	if after, _ := h.srv.Store.Schedule(pAlice, row.Spec.ID); after.Spec.Enabled {
		t.Fatal("pause left it enabled")
	}
	pause["idempotency_key"], pause["action"] = "p2", "resume"
	if _, err := h.srv.CallSessionTool(agentReq(pAlice, "worker:start"), "schedule_update", pause); err == nil {
		t.Fatal("a stale revision was applied")
	}

	op := agentReq("", "worker:start")
	if _, err := h.srv.CallSessionTool(op, "schedules_list", map[string]any{}); err == nil {
		t.Fatal("the operator's door listed a person's schedules")
	}
	if _, err := h.srv.CallSessionTool(agentReq(pAlice, "worker:start"), "schedule_create", map[string]any{"name": "x", "prompt": "y", "cron": "* * * * *", "idempotency_key": "bad", "entry": "x"}); err == nil {
		t.Fatal("an unknown field was accepted")
	}
}
