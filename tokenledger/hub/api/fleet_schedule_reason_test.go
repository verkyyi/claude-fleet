package api

import (
	"encoding/json"
	"net/http/httptest"
	"testing"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// A 429 names which limit held it; the words stay the old ones for an older node.
func TestScheduleErrorSaysReason(t *testing.T) {
	cases := []struct {
		err    error
		reason string
	}{
		{&store.ScheduleLimitError{Reason: store.ScheduleLimitInterval}, "interval"},
		{&store.ScheduleLimitError{Reason: store.ScheduleLimitRunning}, "running"},
		{store.ErrScheduleLimit, ""},
	}
	for _, c := range cases {
		w := httptest.NewRecorder()
		scheduleError(w, c.err)
		var body map[string]string
		_ = json.Unmarshal(w.Body.Bytes(), &body)
		if w.Code != 429 || body["error"] != "schedule limit reached" || body["reason"] != c.reason {
			t.Fatalf("%v: %d %v", c.err, w.Code, body)
		}
	}
	w := httptest.NewRecorder()
	scheduleDeferred(w, "budget", "over budget")
	if w.Code != 429 || w.Body.String() == "" {
		t.Fatal(w.Code, w.Body.String())
	}
	if got := resultActionWhy(&store.ScheduleLimitError{Reason: store.ScheduleLimitDaily}); got != "现在没法完成：今天的启动次数已经用完。明天再试。" {
		t.Fatal(got)
	}
}
