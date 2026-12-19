package api

import (
	"bytes"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/schedule"
)

// runnerScheduleCreate makes pAlice a schedule through the API (no node) that
// fires at "at" (Asia/Shanghai) and answers its row.
func runnerScheduleCreate(t *testing.T, h *harness, key, at string) store.Schedule {
	t.Helper()
	body, _ := json.Marshal(map[string]any{"action": "create", "idempotency_key": runnerKey(key), "name": "Daily notes",
		"prompt": "summarize the news", "at": at, "agent": "codex"})
	w := httptest.NewRecorder()
	h.srv.scheduleRequest(w, httptest.NewRequest(http.MethodPost, SchedulesPath, bytes.NewReader(body)), pAlice, nil)
	if w.Code != 200 {
		t.Fatalf("create: %d %s", w.Code, w.Body.String())
	}
	var out struct {
		Schedule store.Schedule `json:"schedule"`
	}
	_ = json.Unmarshal(w.Body.Bytes(), &out)
	row, err := h.srv.Store.Schedule(pAlice, out.Schedule.Spec.ID)
	if err != nil {
		t.Fatal(err)
	}
	return row
}

func runnerScheduleAt(now time.Time, ago time.Duration) string {
	loc, _ := time.LoadLocation("Asia/Shanghai")
	return now.Add(-ago).In(loc).Format("15:04")
}

func runnerScheduleRuns(t *testing.T, h *harness, id string) []store.ScheduleRun {
	t.Helper()
	runs, err := h.srv.Store.ScheduleRuns(pAlice, id)
	if err != nil {
		t.Fatal(err)
	}
	return runs
}

// runnerFinish claims the one queued turn and ends it with ok / final.
func runnerFinish(t *testing.T, h *harness, tok string, ok bool, final string) string {
	t.Helper()
	tasks := runnerClaim(t, h, tok, "r1", 4)
	if len(tasks) != 1 {
		t.Fatalf("claimed %v", tasks)
	}
	task := tasks[0].(map[string]any)
	id := task["id"].(string)
	body := map[string]any{"runner": "r1", "ok": ok, "final": final}
	if !ok {
		body["error_code"], body["error"] = "agent_error", "the agent stopped"
	}
	if st, res := svcDo(t, h, http.MethodPost, TaskRunnerPath+id+"/result", tok, body); st != http.StatusOK {
		t.Fatalf("result: %d %v", st, res)
	}
	return id
}

func TestTaskRunnerScheduleRunsOnTheRunner(t *testing.T) {
	h, tok := runnerRig(t)
	runnerSet(t, h, TaskRunnerKey, "on", TaskRunnerPrefix+pAlice, "on")
	now := time.Now().Truncate(time.Minute)
	row := runnerScheduleCreate(t, h, "s1", runnerScheduleAt(now, 5*time.Minute))
	if row.Endpoint != taskRunnerEndpoint || row.Hostname != taskRunnerMachine || row.SyncState != "synced" {
		t.Fatalf("a routed person's schedule is not on the runner: %+v", row)
	}
	if isUserPodName(row.Hostname) {
		t.Fatalf("a runner-bound schedule would wake a pod: %+v", row)
	}

	h.srv.taskRunnerSchedules(now)
	h.srv.taskRunnerSchedules(now) // a second pass starts nothing more
	runs := runnerScheduleRuns(t, h, row.Spec.ID)
	if len(runs) != 1 || runs[0].State != "running" || runs[0].Attempt != 1 {
		t.Fatalf("runs %+v", runs)
	}
	task, err := h.srv.Store.RunnerTaskByIdem(pAlice, taskRunnerScheduleIdem+runs[0].ID)
	if err != nil {
		t.Fatal(err)
	}
	if runs[0].SessionID != task.Ref() || task.Agent != "codex" || task.Prompt != "summarize the news" || task.State != store.RunnerQueued {
		t.Fatalf("run %+v task %+v", runs[0], task)
	}
	if ts, _ := h.srv.Store.RunnerTasksOf(pAlice, now.Add(-time.Hour)); len(ts) != 1 {
		t.Fatalf("%d runner tasks; want 1", len(ts))
	}

	// the result keeps its lines: the result page draws its Markdown from them
	final := "Here is today's summary.\n\n## Today\n- one\n- two"
	runnerFinish(t, h, tok, true, final)
	h.srv.taskRunnerSchedules(now.Add(time.Minute))
	runs = runnerScheduleRuns(t, h, row.Spec.ID)
	if len(runs) != 1 || runs[0].State != "succeeded" || runs[0].Summary != final || runs[0].SessionID != task.Ref() {
		t.Fatalf("finished runs %+v", runs)
	}
	if left, _ := h.srv.Store.ScheduleUnqueued(); len(left) != 0 {
		t.Fatalf("the finished run's notices were not queued: %+v", left)
	}
	// the same slot never runs twice
	h.srv.taskRunnerSchedules(now.Add(2 * time.Minute))
	if ts, _ := h.srv.Store.RunnerTasksOf(pAlice, now.Add(-time.Hour)); len(ts) != 1 {
		t.Fatalf("%d runner tasks after the run; want 1", len(ts))
	}
}

func TestTaskRunnerScheduleRetriesAFailedRun(t *testing.T) {
	h, tok := runnerRig(t)
	runnerSet(t, h, TaskRunnerKey, "on", TaskRunnerPrefix+pAlice, "on")
	now := time.Now().Truncate(time.Minute)
	row := runnerScheduleCreate(t, h, "s2", runnerScheduleAt(now, 2*time.Minute))
	h.srv.taskRunnerSchedules(now)
	runnerFinish(t, h, tok, false, "")
	h.srv.taskRunnerSchedules(now.Add(time.Minute))
	runs := runnerScheduleRuns(t, h, row.Spec.ID)
	byAttempt := map[int]store.ScheduleRun{}
	for _, r := range runs {
		byAttempt[r.Attempt] = r
	}
	if len(runs) != 2 || byAttempt[1].State != "failed" || byAttempt[1].Error == "" || byAttempt[2].State != "running" {
		t.Fatalf("runs after a failure %+v", runs)
	}
	if byAttempt[2].SessionID == byAttempt[1].SessionID || byAttempt[2].SessionID == "" {
		t.Fatalf("the retry has no task of its own: %+v", runs)
	}
}

func TestTaskRunnerScheduleRunNowAndUnroute(t *testing.T) {
	h, _ := runnerRig(t)
	runnerSet(t, h, TaskRunnerKey, "on", TaskRunnerPrefix+pAlice, "on")
	now := time.Now()
	row := runnerScheduleCreate(t, h, "s3", runnerScheduleAt(now, -3*time.Hour)) // not due
	h.srv.taskRunnerSchedules(now)
	if runs := runnerScheduleRuns(t, h, row.Spec.ID); len(runs) != 0 {
		t.Fatalf("a schedule not due ran: %+v", runs)
	}
	body, _ := json.Marshal(map[string]any{"action": "run-now", "id": row.Spec.ID, "idempotency_key": runnerKey("now1")})
	w := httptest.NewRecorder()
	h.srv.scheduleRequest(w, httptest.NewRequest(http.MethodPost, SchedulesPath, bytes.NewReader(body)), pAlice, nil)
	if w.Code != 200 {
		t.Fatalf("run-now: %d %s", w.Code, w.Body.String())
	}
	runs := runnerScheduleRuns(t, h, row.Spec.ID)
	if len(runs) != 1 || runs[0].State != "running" || runs[0].SessionID == "" {
		t.Fatalf("run-now runs %+v", runs)
	}
	if _, err := h.srv.Store.RunnerTaskByIdem(pAlice, taskRunnerScheduleIdem+runs[0].ID); err != nil {
		t.Fatalf("run-now opened no runner task: %v", err)
	}

	// a pod's daemon still holding the definition is refused at admit
	if _, err := h.srv.Store.AdmitScheduleWithin(h.srv.scheduleLimitsFor(pAlice), pAlice, "node-old", row.Spec.ID,
		fmt.Sprint(now.Unix()), row.Spec.Revision, 1, false, now); err == nil {
		t.Fatal("a pod admitted a runner-bound schedule")
	}

	// no longer routed ⇒ back to the pod road
	runnerSet(t, h, TaskRunnerPrefix+pAlice, "off")
	h.srv.taskRunnerSchedules(now)
	got, _ := h.srv.Store.Schedule(pAlice, row.Spec.ID)
	if got.Endpoint != "" || got.SyncState != "pending" {
		t.Fatalf("an unrouted person's schedule stayed on the runner: %+v", got)
	}
}

func TestTaskRunnerScheduleMovesAPodSchedule(t *testing.T) {
	h, _ := runnerRig(t)
	now := time.Now()
	row, err := h.srv.Store.SaveSchedule(pAlice, runnerKey("pod"), "create", store.Schedule{Endpoint: "node-pod", Hostname: "fleetu1", Login: "u1",
		Spec: schedule.Spec{ID: "schedule-pod-" + runnerKey("x"), Revision: 1, Name: "Notes", Prompt: "notes", At: "07:00", Timezone: "Asia/Shanghai", Enabled: true}}, 0, now)
	if err != nil {
		t.Fatal(err)
	}
	// the runner on, the person not routed: left on their pod
	runnerSet(t, h, TaskRunnerKey, "on")
	h.srv.taskRunnerSchedules(now)
	if got, _ := h.srv.Store.Schedule(pAlice, row.Spec.ID); got.Endpoint != "node-pod" {
		t.Fatalf("an unrouted person's schedule moved: %+v", got)
	}
	runnerSet(t, h, TaskRunnerPrefix+pAlice, "on")
	h.srv.taskRunnerSchedules(now)
	got, _ := h.srv.Store.Schedule(pAlice, row.Spec.ID)
	if got.Endpoint != taskRunnerEndpoint || got.SyncState != "synced" {
		t.Fatalf("a routed person's pod schedule stayed: %+v", got)
	}
	// the runner switched off: every runner-bound schedule goes back
	runnerSet(t, h, TaskRunnerKey, "off")
	h.srv.taskRunnerSchedules(now)
	if got, _ := h.srv.Store.Schedule(pAlice, row.Spec.ID); got.Endpoint != "" || got.SyncState != "pending" {
		t.Fatalf("with the runner off the schedule stayed on it: %+v", got)
	}
}

// A turn that ends on its own with nothing to say — a price watch whose
// condition did not trip, its words asking for silence — is a silent run: it
// succeeds as unchanged, is not tried again, and sends no card. So is a run
// that wrote only «本期无变化：…». A turn that failed is still a failure.
func TestTaskRunnerScheduleSilentRun(t *testing.T) {
	for i, final := range []string{"", "  \n", "本期无变化：伦敦金 3652.1 美元/盎司（-0.3%）",
		"[[TOKENMAN]]\n摘要: 无\n记住:\n基线 3650\n[[/TOKENMAN]]"} {
		h, tok := runnerRig(t)
		runnerSet(t, h, TaskRunnerKey, "on", TaskRunnerPrefix+pAlice, "on")
		now := time.Now().Truncate(time.Minute)
		row := runnerScheduleCreate(t, h, fmt.Sprintf("q%d", i), runnerScheduleAt(now, 2*time.Minute))
		h.srv.taskRunnerSchedules(now)
		runnerFinish(t, h, tok, true, final)
		h.srv.taskRunnerSchedules(now.Add(time.Minute))
		runs := runnerScheduleRuns(t, h, row.Spec.ID)
		if len(runs) != 1 || runs[0].State != "succeeded" || runs[0].Error != "" {
			t.Fatalf("%q: a silent run failed or was tried again: %+v", final, runs)
		}
		if n := runNoteOf(runs[0]); n.Changed == nil || *n.Changed {
			t.Fatalf("%q: a silent run is not kept as unchanged: %s", final, runs[0].Delivery)
		}
		if n, _ := h.srv.Store.Notice("nt-schedule-" + runs[0].ID); n != nil {
			t.Fatalf("%q: a silent run sent a card: %+v", final, n)
		}
		if left, _ := h.srv.Store.ScheduleUnqueued(); len(left) != 0 {
			t.Fatalf("%q: the silent run was left unqueued: %+v", final, left)
		}
	}
	if !runSilent("本期无变化：3650") || runSilent("本期无变化：3650\n另外，美元走强") || runSilent("【伦敦金提醒】当前 3610") {
		t.Fatal("runSilent reads the wrong runs as silent")
	}
}
