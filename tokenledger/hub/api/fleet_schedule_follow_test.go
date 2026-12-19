package api

import (
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// From the result page: a sentence in the person's own words is kept and a run
// starts at once that reads it; pause and resume are the task's own; a
// request from another site does nothing.
func TestResultPageFollow(t *testing.T) {
	h, tok := runnerRig(t)
	runnerSet(t, h, TaskRunnerKey, "on", TaskRunnerPrefix+pAlice, "on")
	_ = h.srv.Store.SetFleetSetting(ScheduleArtifactKey, "on", time.Now())
	now := time.Now().Truncate(time.Minute)
	row := runnerScheduleCreate(t, h, "fw1", runnerScheduleAt(now, 5*time.Minute))
	h.srv.taskRunnerSchedules(now)
	runnerFinish(t, h, tok, true, "first result\n\n[[TOKENMAN]]\n摘要: first\n记住:\nbaseline 10\n[[/TOKENMAN]]")
	h.srv.taskRunnerSchedules(now.Add(time.Minute))

	do := func(method, action, text string, sameSite bool) *httptest.ResponseRecorder {
		t.Helper()
		target := "https://hub.example" + resultPagePrefix + row.Spec.ID + "?do=" + action
		var r *http.Request
		if method == http.MethodPost {
			r = httptest.NewRequest(method, target, strings.NewReader(url.Values{"text": {text}}.Encode()))
			r.Header.Set("Content-Type", "application/x-www-form-urlencoded")
			r.Header.Set("Origin", "https://evil.example")
			if sameSite {
				r.Header.Set("Origin", "https://hub.example")
			}
		} else {
			r = httptest.NewRequest(method, target, nil)
		}
		r.Host = "hub.example"
		w := httptest.NewRecorder()
		h.srv.serveResultPage(w, r.WithContext(withPrincipal(r.Context(), pAlice)), row.Spec.ID)
		return w
	}
	if w := do(http.MethodGet, "follow", "", false); w.Code != 200 || !strings.Contains(w.Body.String(), `name="text"`) || !strings.Contains(w.Body.String(), "Daily notes") {
		t.Fatalf("form: %d %s", w.Code, w.Body)
	}
	if w := do(http.MethodGet, "all", "", false); w.Code != http.StatusSeeOther || w.Header().Get("Location") != AppPrefix+"/schedules" {
		t.Fatalf("all: %d %s", w.Code, w.Header().Get("Location"))
	}
	if w := do(http.MethodGet, "edit", "", false); w.Code != http.StatusSeeOther || !strings.Contains(w.Header().Get("Location"), "/schedules?id="+row.Spec.ID) {
		t.Fatalf("edit: %d", w.Code)
	}
	if w := do(http.MethodPost, "follow", "only A shares", false); w.Code != http.StatusForbidden {
		t.Fatalf("cross-site: %d", w.Code)
	}
	if st := h.srv.scheduleState(pAlice, row.Spec.ID); len(st.Notes) != 0 {
		t.Fatalf("a refused request kept a note: %+v", st)
	}
	w := do(http.MethodPost, "follow", "only A shares <b>", true)
	if w.Code != 200 || !strings.Contains(w.Body.String(), "记下了") {
		t.Fatalf("follow: %d %s", w.Code, w.Body)
	}
	var running store.ScheduleRun
	for _, r := range runnerScheduleRuns(t, h, row.Spec.ID) {
		if r.State == "running" {
			running = r
		}
	}
	task, err := h.srv.Store.RunnerTaskByIdem(pAlice, taskRunnerScheduleIdem+running.ID)
	if err != nil || !strings.Contains(task.Prompt, "only A shares <b>") || !strings.Contains(task.Prompt, "baseline 10") || !strings.Contains(task.Prompt, "first result") {
		t.Fatalf("the run does not read the sentence: %v %q", err, task.Prompt)
	}
	// a second tap in the same minute is the same run; the task is running
	if w = do(http.MethodPost, "run", "", true); len(runnerScheduleRuns(t, h, row.Spec.ID)) != 2 {
		t.Fatalf("a second run started: %d %s", w.Code, w.Body)
	}
	runnerFinish(t, h, tok, true, "second result\n\n[[TOKENMAN]]\n摘要: second\n记住:\nbaseline 11\n[[/TOKENMAN]]")
	h.srv.taskRunnerSchedules(now.Add(2 * time.Minute))
	st := h.srv.scheduleState(pAlice, row.Spec.ID)
	if st.Memory != "baseline 11" || len(st.Notes) != 1 || st.Notes[0].Text != "only A shares <b>" {
		t.Fatalf("after the run %+v", st)
	}
	if w = do(http.MethodGet, "follow", "", false); !strings.Contains(w.Body.String(), "only A shares &lt;b&gt;") {
		t.Fatalf("the form does not list what was added: %s", w.Body)
	}

	if w = do(http.MethodPost, "pause", "", true); w.Code != 200 || !strings.Contains(w.Body.String(), "已暂停") {
		t.Fatalf("pause: %d %s", w.Code, w.Body)
	}
	if got, _ := h.srv.Store.Schedule(pAlice, row.Spec.ID); got.Spec.Enabled || got.Spec.Revision != row.Spec.Revision+1 {
		t.Fatalf("paused %+v", got.Spec)
	}
	if w = do(http.MethodPost, "resume", "", true); w.Code != 200 {
		t.Fatalf("resume: %d %s", w.Code, w.Body)
	}
	if got, _ := h.srv.Store.Schedule(pAlice, row.Spec.ID); !got.Spec.Enabled {
		t.Fatalf("resumed %+v", got.Spec)
	}
}
