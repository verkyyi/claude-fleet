package api

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/control"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/schedule"
)

// secondLogin enrolls (host, login) as owner's and returns its node token.
func secondLogin(t *testing.T, h *harness, owner, name, host, login string) string {
	t.Helper()
	tok := enrollAs(t, h, login+"-"+host, host, login)
	p, err := h.srv.Store.AdoptPrincipal(owner, login, name, time.Now())
	if err != nil {
		t.Fatal(err)
	}
	if err = h.srv.Store.AdoptAccount(p, host, time.Now()); err != nil {
		t.Fatal(err)
	}
	return tok
}

// nodeSchedule is one request to /v1/node/schedules as the login tok is.
func nodeSchedule(t *testing.T, h *harness, tok, method, query, body string) (int, map[string]any) {
	t.Helper()
	r := httptest.NewRequest(method, NodeSchedulesPath+query, strings.NewReader(body))
	r.Header.Set("Authorization", "Bearer "+tok)
	w := httptest.NewRecorder()
	h.srv.handleNodeSchedules(w, r)
	out := map[string]any{}
	_ = json.Unmarshal(w.Body.Bytes(), &out)
	if out["error"] == nil && w.Code >= 400 {
		out["error"] = w.Body.String()
	}
	return w.Code, out
}

func heldSchedule(t *testing.T, h *harness, owner, id, endpoint, host, login string) store.Schedule {
	t.Helper()
	row, e := h.srv.Store.SaveSchedule(owner, "create-"+id, "create", store.Schedule{Endpoint: endpoint, Hostname: host, Login: login,
		Spec: schedule.Spec{ID: id, Revision: 1, Name: "Brief", Prompt: "write the brief", At: "08:00", Timezone: "Asia/Shanghai",
			Agent: "claude", Repo: "example/notes", Delivery: schedule.Delivery{WeChat: true}, Enabled: true}}, 0, time.Now())
	if e != nil {
		t.Fatal(e)
	}
	return row
}

// The same owner on two logins: the login that does not hold a schedule reads
// it in full and edits it in place — the spec changes on the hub, the holding
// endpoint stays, and the edit is delivered there.
func TestScheduleNodeEditsOwnersOtherLogin(t *testing.T) {
	h, holder := scheduleNode(t) // alice on mac-c, connected
	other := secondLogin(t, h, pAlice, "Alice", "mac-d", "alice")
	row := heldSchedule(t, h, pAlice, "schedule-cross", "ep_alice-mac-c", "mac-c", "alice")
	h.srv.installSchedule(context.Background(), row)

	code, list := nodeSchedule(t, h, other, "GET", "", "")
	if code != 200 || len(list["schedules"].([]any)) != 0 {
		t.Fatalf("list %d %v; want none of its own", code, list)
	}
	others := list["others"].([]any)
	if len(others) != 1 {
		t.Fatalf("others %v; want the one on mac-c", others)
	}
	o := others[0].(map[string]any)
	spec := o["spec"].(map[string]any)
	if spec["prompt"] != "write the brief" || spec["agent"] != "claude" || spec["repo"] != "example/notes" || spec["revision"] != float64(1) ||
		spec["delivery"].(map[string]any)["wechat"] != true || o["login"] != "alice" || o["machine"] != "mac-c" ||
		o["online"] != true || o["pending"] != false {
		t.Fatalf("other row is not the full row: %v", o)
	}
	// the flat fields an older reader knows
	if o["id"] != "schedule-cross" || o["name"] != "Brief" || o["at"] != "08:00" || o["enabled"] != true || o["slots"] != float64(1) {
		t.Fatalf("other row lost its old fields: %v", o)
	}

	calls := 0
	post := func(action string, rev int, extra string, want int) map[string]any {
		t.Helper()
		calls++
		body := fmt.Sprintf(`{"action":%q,"id":"schedule-cross","revision":%d,"idempotency_key":"cross-key-%d"%s}`, action, rev, calls, extra)
		code, out := nodeSchedule(t, h, other, "POST", "", body)
		if code != want {
			t.Fatalf("%s: %d %v; want %d", action, code, out, want)
		}
		return out
	}
	post("update", 1, `,"prompt":"write the long brief"`, 200)
	got, _ := h.srv.Store.Schedule(pAlice, "schedule-cross")
	if got.Spec.Prompt != "write the long brief" || got.Spec.Revision != 2 || got.Endpoint != "ep_alice-mac-c" || got.Login != "alice" ||
		got.Hostname != "mac-c" || got.SyncState != "synced" {
		t.Fatalf("after the edit: %+v", got)
	}
	holder.mu.Lock()
	last := holder.writes[len(holder.writes)-1]["params"].(map[string]any)
	holder.mu.Unlock()
	if last["action"] != "apply" || last["schedule"].(map[string]any)["prompt"] != "write the long brief" {
		t.Fatalf("the holding login was not sent the edit: %v", last)
	}
	post("update", 1, `,"prompt":"stale"`, 409) // a revision someone else moved past
	post("pause", 2, "", 200)
	post("resume", 3, "", 200)
	if code, out := nodeSchedule(t, h, other, "GET", "?id=schedule-cross", ""); code != 200 || out["runs"] == nil {
		t.Fatalf("runs: %d %v", code, out)
	}
	post("run-now", 4, "", 200)
	holder.mu.Lock()
	last = holder.writes[len(holder.writes)-1]["params"].(map[string]any)
	holder.mu.Unlock()
	if last["action"] != "run-now" || last["login"] != "alice" {
		t.Fatalf("run-now did not go to the holding login: %v", last)
	}
	post("delete", 4, "", 200)
	if got, _ = h.srv.Store.Schedule(pAlice, "schedule-cross"); !got.Spec.Deleted || got.Endpoint != "ep_alice-mac-c" {
		t.Fatalf("after delete: %+v", got)
	}
}

// Another person's id is a 404 on every road, and never one of their rows.
func TestScheduleNodeNeverCrossesOwners(t *testing.T) {
	h, _ := scheduleNode(t)
	bob := secondLogin(t, h, pBob, "Bob", "mac-f", "bob")
	row := heldSchedule(t, h, pAlice, "schedule-private", "ep_alice-mac-c", "mac-c", "alice")
	h.srv.installSchedule(context.Background(), row)
	code, list := nodeSchedule(t, h, bob, "GET", "", "")
	if code != 200 || len(list["schedules"].([]any)) != 0 || len(list["others"].([]any)) != 0 {
		t.Fatalf("bob's list: %d %v", code, list)
	}
	if code, out := nodeSchedule(t, h, bob, "GET", "?id=schedule-private", ""); code != 404 {
		t.Fatalf("bob read it: %d %v", code, out)
	}
	for _, action := range []string{"update", "pause", "resume", "delete", "run-now", "read"} {
		body := fmt.Sprintf(`{"action":%q,"id":"schedule-private","revision":1,"idempotency_key":"bob-%s","prompt":"mine now"}`, action, action)
		if code, out := nodeSchedule(t, h, bob, "POST", "", body); code != 404 {
			t.Fatalf("bob %s: %d %v; want 404", action, code, out)
		}
	}
	got, _ := h.srv.Store.Schedule(pAlice, "schedule-private")
	if got.Spec.Prompt != "write the brief" || got.Spec.Revision != 1 || got.Spec.Deleted || !got.Spec.Enabled {
		t.Fatalf("alice's schedule changed: %+v", got.Spec)
	}
}

// The holding login offline: the edit is stored and the row reads pending,
// run-now refuses in plain words, and the edit lands when the login is back.
func TestScheduleNodeEditWaitsForOfflineHolder(t *testing.T) {
	h, tok, _ := newVaultHarness(t) // alice on mac-c: the login asking
	away := secondLogin(t, h, pAlice, "Alice", "mac-d", "alice")
	heldSchedule(t, h, pAlice, "schedule-away", "ep_alice-mac-d", "mac-d", "alice")

	code, out := nodeSchedule(t, h, tok, "POST", "", `{"action":"update","id":"schedule-away","revision":1,"idempotency_key":"away-1","prompt":"new words"}`)
	if code != 200 {
		t.Fatalf("update: %d %v", code, out)
	}
	if s := out["schedule"].(map[string]any); s["sync_state"] != "pending" || s["machine"] != "mac-d" {
		t.Fatalf("receipt: %v", s)
	}
	_, list := nodeSchedule(t, h, tok, "GET", "", "")
	o := list["others"].([]any)[0].(map[string]any)
	if o["pending"] != true || o["online"] != false || o["sync_state"] != "pending" || o["spec"].(map[string]any)["prompt"] != "new words" {
		t.Fatalf("offline row: %v", o)
	}
	code, out = nodeSchedule(t, h, tok, "POST", "", `{"action":"run-now","id":"schedule-away","revision":2,"idempotency_key":"away-run"}`)
	if msg := fmt.Sprint(out["error"]); code != 409 || !strings.Contains(msg, "offline") || !strings.Contains(msg, "mac-d") {
		t.Fatalf("run-now: %d %v; want a 409 naming the offline login", code, out)
	}

	n := connectWriteNodeCaps(t, h, away, control.CapRead, control.CapWrite, schedule.Capability, schedule.AgentCapability, schedule.ModelCapability)
	n.answer = scheduleRuntime
	awaitLinked(t, h, away, false)
	rows, e := h.srv.Store.PendingSchedules()
	if e != nil || len(rows) != 1 {
		t.Fatal(rows, e)
	}
	h.srv.installSchedule(context.Background(), rows[0])
	got, _ := h.srv.Store.Schedule(pAlice, "schedule-away")
	if got.SyncState != "synced" || got.Endpoint != "ep_alice-mac-d" {
		t.Fatalf("after it reconnected: %+v", got)
	}
	n.mu.Lock()
	defer n.mu.Unlock()
	if len(n.writes) != 1 || n.writes[0]["params"].(map[string]any)["schedule"].(map[string]any)["prompt"] != "new words" {
		t.Fatalf("delivered: %v", n.writes)
	}
}
