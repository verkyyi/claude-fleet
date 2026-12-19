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
