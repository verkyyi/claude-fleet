package api

import (
	"context"
	"reflect"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/schedule"
)

// A schedule's MCP list goes only to a runtime that takes one; without a list
// the older runtime is as good as before.
func TestScheduleMCPWaitsForCapableNode(t *testing.T) {
	h, _, _ := newVaultHarness(t)
	row := store.Schedule{Owner: pAlice, Endpoint: "schedule-node", Hostname: "mac-c", Login: "alice"}
	for _, capable := range []bool{false, true} {
		conn := &nodeConn{canSchedule: true, canScheduleMCP: capable}
		h.srv.nodes.put(row.Endpoint, conn)
		for _, c := range []struct {
			mcp []string
			ok  bool
		}{{nil, true}, {[]string{}, capable}, {[]string{"space"}, capable}} {
			row.Spec.MCP = c.mcp
			if _, err := h.srv.scheduleTarget(context.Background(), row); (err == nil) != c.ok {
				t.Errorf("capable %v, mcp %v: %v", capable, c.mcp, err)
			}
		}
		h.srv.nodes.drop(row.Endpoint, conn)
	}
}

// Over /mcp: a list is stored and delivered, an edit without one keeps it, []
// is a list of its own, ["*"] goes back to every server.
func TestScheduleMCPTool(t *testing.T) {
	h, n := scheduleNode(t)
	row, e := h.srv.Store.SaveSchedule(pAlice, "create", "create", store.Schedule{Endpoint: "ep_alice-mac-c", Hostname: "mac-c", Login: "alice",
		Spec: schedule.Spec{ID: "schedule-mcp", Revision: 1, Name: "Brief", Prompt: "brief", At: "08:00", Timezone: "Asia/Shanghai", Enabled: true}}, 0, time.Now())
	if e != nil {
		t.Fatal(e)
	}
	for i, c := range []struct {
		key  string
		val  any
		want []string
		sent any
	}{
		{"mcp", []any{"space", "github"}, []string{"space", "github"}, []any{"space", "github"}},
		{"name", "Brief 2", []string{"space", "github"}, []any{"space", "github"}},
		{"mcp", []any{}, []string{}, []any{}},
		{"mcp", []any{"*"}, nil, nil},
	} {
		args := map[string]any{"id": row.Spec.ID, "revision": float64(i + 1), "action": "update", "idempotency_key": "mcp-" + string(rune('a'+i)), c.key: c.val}
		if _, err := h.srv.CallSessionTool(agentReq(pAlice, "worker:start"), "schedule_update", args); err != nil {
			t.Fatal(c, err)
		}
		got, _ := h.srv.Store.Schedule(pAlice, row.Spec.ID)
		if !reflect.DeepEqual(got.Spec.MCP, c.want) || got.SyncState != "synced" {
			t.Fatalf("step %d: stored %#v (%s %s); want %#v", i, got.Spec.MCP, got.SyncState, got.SyncNote, c.want)
		}
		n.mu.Lock()
		sent := n.writes[len(n.writes)-1]["params"].(map[string]any)["schedule"].(map[string]any)["mcp"]
		n.mu.Unlock()
		if !reflect.DeepEqual(sent, c.sent) {
			t.Fatalf("step %d: sent %#v; want %#v", i, sent, c.sent)
		}
	}
	for _, bad := range []any{"space", []any{1.0}, []any{"a b"}} {
		args := map[string]any{"id": row.Spec.ID, "revision": 5.0, "action": "update", "idempotency_key": "mcp-bad", "mcp": bad}
		if _, err := h.srv.CallSessionTool(agentReq(pAlice, "worker:start"), "schedule_update", args); err == nil {
			t.Errorf("%v was taken", bad)
		}
	}
}
