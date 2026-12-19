package api

import (
	"bytes"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// push sets the card's mode; a watching task with WeChat on defaults to on
// change at create; anything else keeps every run.
func TestSchedulePushMode(t *testing.T) {
	h, _ := runnerRig(t)
	runnerSet(t, h, TaskRunnerKey, "on", TaskRunnerPrefix+pAlice, "on")
	call := func(key, prompt string, extra map[string]any) (int, store.Schedule) {
		t.Helper()
		m := map[string]any{"action": "create", "idempotency_key": runnerKey(key), "name": "n", "prompt": prompt,
			"at": runnerScheduleAt(time.Now().Truncate(time.Minute), 5*time.Minute)}
		for k, v := range extra {
			m[k] = v
		}
		body, _ := json.Marshal(m)
		w := httptest.NewRecorder()
		h.srv.scheduleRequest(w, httptest.NewRequest(http.MethodPost, SchedulesPath, bytes.NewReader(body)), pAlice, nil)
		var out struct {
			Schedule store.Schedule `json:"schedule"`
		}
		_ = json.Unmarshal(w.Body.Bytes(), &out)
		return w.Code, out.Schedule
	}
	wechat := map[string]any{"delivery": map[string]any{"wechat": true}}
	if c, r := call("p1", "金价跌破 700 告诉我", wechat); c != 200 || r.Spec.Notify != "change" || !r.Spec.Delivery.WeChat {
		t.Fatalf("watching default: %d %+v", c, r.Spec)
	}
	if c, r := call("p2", "每天写一篇 AI 早报", wechat); c != 200 || r.Spec.Notify != "" {
		t.Fatalf("report default: %d %+v", c, r.Spec)
	}
	if c, r := call("p3", "金价跌破 700 告诉我", map[string]any{"delivery": map[string]any{"wechat": true}, "push": "every"}); c != 200 || r.Spec.Notify != "" || !r.Spec.Delivery.WeChat {
		t.Fatalf("named every: %d %+v", c, r.Spec)
	}
	if c, r := call("p4", "写早报", map[string]any{"push": "change"}); c != 200 || r.Spec.Notify != "change" || !r.Spec.Delivery.WeChat {
		t.Fatalf("named change: %d %+v", c, r.Spec)
	}
	if c, r := call("p5", "金价监控", map[string]any{"delivery": map[string]any{"wechat": true}, "push": "never"}); c != 200 || r.Spec.Notify != "" || r.Spec.Delivery.WeChat {
		t.Fatalf("named never: %d %+v", c, r.Spec)
	}
	if c, _ := call("p6", "写早报", map[string]any{"push": "sometimes"}); c != 400 {
		t.Fatalf("bad push: %d", c)
	}
}

// The operator's move of existing tasks to on change: only tasks still pushing
// as from move, a dry run moves nothing, and the undo is the same call swapped.
func TestAdminSchedulePush(t *testing.T) {
	h, _ := runnerRig(t)
	runnerSet(t, h, TaskRunnerKey, "on", TaskRunnerPrefix+pAlice, "on")
	mk := func(key, prompt string, extra map[string]any) store.Schedule {
		t.Helper()
		m := map[string]any{"action": "create", "idempotency_key": runnerKey(key), "name": "n", "prompt": prompt,
			"at": runnerScheduleAt(time.Now().Truncate(time.Minute), 5*time.Minute), "delivery": map[string]any{"wechat": true}}
		for k, v := range extra {
			m[k] = v
		}
		body, _ := json.Marshal(m)
		w := httptest.NewRecorder()
		h.srv.scheduleRequest(w, httptest.NewRequest(http.MethodPost, SchedulesPath, bytes.NewReader(body)), pAlice, nil)
		var out struct {
			Schedule store.Schedule `json:"schedule"`
		}
		_ = json.Unmarshal(w.Body.Bytes(), &out)
		if w.Code != 200 {
			t.Fatalf("create: %d %s", w.Code, w.Body)
		}
		return out.Schedule
	}
	every := mk("a1", "机票监控", map[string]any{"push": "every"})
	chosen := mk("a2", "机票监控", map[string]any{"push": "every"})
	post := func(body map[string]any) map[string]any {
		t.Helper()
		b, _ := json.Marshal(body)
		w := httptest.NewRecorder()
		h.srv.handleAdminSchedulePush(w, httptest.NewRequest(http.MethodPost, AdminSchedulePushPath, bytes.NewReader(b)))
		if w.Code != 200 {
			t.Fatalf("push: %d %s", w.Code, w.Body)
		}
		var out map[string]any
		_ = json.Unmarshal(w.Body.Bytes(), &out)
		return out
	}
	items := []map[string]string{{"owner": pAlice, "id": every.Spec.ID}, {"owner": pAlice, "id": chosen.Spec.ID}, {"owner": pAlice, "id": "schedule-nope"}}
	if out := post(map[string]any{"items": items, "to": "change", "from": "every", "dry_run": true}); out["moved"].(float64) != 0 {
		t.Fatalf("dry run moved: %v", out)
	}
	if r, _ := h.srv.Store.Schedule(pAlice, every.Spec.ID); r.Spec.Notify != "" {
		t.Fatalf("dry run wrote: %+v", r.Spec)
	}
	// the person picks on change themselves for the second before the move
	b, _ := json.Marshal(map[string]any{"action": "update", "idempotency_key": runnerKey("a2u"), "id": chosen.Spec.ID, "revision": chosen.Spec.Revision, "push": "never"})
	w := httptest.NewRecorder()
	h.srv.scheduleRequest(w, httptest.NewRequest(http.MethodPost, SchedulesPath, bytes.NewReader(b)), pAlice, nil)
	if w.Code != 200 {
		t.Fatalf("own update: %d %s", w.Code, w.Body)
	}
	if out := post(map[string]any{"items": items, "to": "change", "from": "every"}); out["moved"].(float64) != 1 {
		t.Fatalf("move: %v", out)
	}
	if r, _ := h.srv.Store.Schedule(pAlice, every.Spec.ID); r.Spec.Notify != "change" || r.Spec.Revision != every.Spec.Revision+1 {
		t.Fatalf("moved: %+v", r.Spec)
	}
	if r, _ := h.srv.Store.Schedule(pAlice, chosen.Spec.ID); r.Spec.Notify != "" || r.Spec.Delivery.WeChat {
		t.Fatalf("the person's own choice overwritten: %+v", r.Spec)
	}
	if out := post(map[string]any{"items": items[:1], "to": "every", "from": "change"}); out["moved"].(float64) != 1 {
		t.Fatalf("undo: %v", out)
	}
	if r, _ := h.srv.Store.Schedule(pAlice, every.Spec.ID); r.Spec.Notify != "" {
		t.Fatalf("undone: %+v", r.Spec)
	}
}
