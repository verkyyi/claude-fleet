//go:build runtime_integration

package api

import (
	"bytes"
	"context"
	"encoding/json"
	"os"
	"os/exec"
	"strings"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// Real Hub claim, worker, SDK, MCP tool dispatch and result. All credentials
// are test credentials. A loopback model fixture scripts a tool call and a
// final answer, so this does not require a cloud model subscription.
func TestRuntimeWorkerContract(t *testing.T) {
	if os.Getenv("TOKENMAN_TEST_WORKER") != "1" {
		t.Skip("opt-in: install extras/task-runner dependencies first")
	}
	for _, agent := range []string{"codex", "claude"} {
		for _, engine := range []string{"light", "full"} {
			t.Run(agent+"-"+engine, func(t *testing.T) {
				h, tok := runtimeRig(t)
				f := runtimeApproved(t, h)
				runnerSet(t, h, TaskRunnerEngineKey, "light")
				_ = runnerEngineClaim(t, h, tok, "worker", "", nil, bothEngines)
				runtimeAction(t, h, pAlice, map[string]any{"action": "runtime_save", "name": "docs", "agent": agent, "engine": engine, "instructions": "Keep sources.", "tools": map[string][]string{"source": {"find"}}})
				out := runtimeAction(t, h, pAlice, map[string]any{"action": "runtime_run", "text": "Find a public document.", "profile": "docs@1", "idempotency_key": runnerKey("worker-1")})
				if out["opened"] != float64(1) {
					t.Fatalf("not scheduled: %v", out)
				}
				runRuntimeWorker(t, h, tok, agent, engine, "custom")
				if f.calls.Load() != 1 {
					t.Fatal("incorrect call count")
				}
				t.Logf("actual %s %s SDK and worker with local model and tool fixtures passed", agent, engine)
			})
		}
	}
}

func runRuntimeWorker(t *testing.T, h *harness, tok, agent, engine, scenario string) store.RunnerTask {
	t.Helper()
	s := h.srv
	ctx, cancel := context.WithTimeout(context.Background(), 70*time.Second)
	defer cancel()
	js := exec.CommandContext(ctx, "node", "../../../extras/task-runner/test/runtime-worker.mjs")
	data, _ := json.Marshal(map[string]string{"url": h.http.URL, "credential": tok, "agent": agent, "engine": engine, "scenario": scenario})
	js.Stdin = bytes.NewReader(data)
	raw, e := js.CombinedOutput()
	if bytes.Contains(raw, []byte(tok)) || bytes.Contains(raw, []byte(runtimeFakeKey)) {
		t.Fatal("secret in worker log")
	}
	if e != nil {
		t.Fatalf("worker: %v %.1400s", e, raw)
	}
	tasks, e := s.Store.RunnerTasksOf(pAlice, time.Now().Add(-time.Hour))
	if e != nil || len(tasks) != 1 {
		t.Fatal("task missing")
	}
	task := tasks[0]
	if task.State != store.RunnerIdle || !strings.Contains(task.Final, "Verified response") || task.Agent != agent || task.EngineOf() != engine {
		t.Fatalf("worker state=%s code=%s %.1400s", task.State, task.ErrorCode, raw)
	}
	return task
}

func TestRuntimeWorkerScheduledPublicRead(t *testing.T) {
	if os.Getenv("TOKENMAN_TEST_WORKER") != "1" || os.Getenv("TOKENMAN_TEST_PUBLIC_MCP") != "1" {
		t.Skip("opt-in public MCP and worker")
	}
	h, tok := localRuntimeFixture(t)
	s := h.srv
	now := time.Now().Truncate(time.Minute)
	runnerSet(t, h, TaskRunnerEngineKey, "light")
	_ = runnerEngineClaim(t, h, tok, "worker", "", nil, bothEngines)
	runtimePublicProfile(t, h, "light")
	row := runtimeSchedule(t, h, "docs@1", now, true)
	s.taskRunnerSchedules(now)
	task := runRuntimeWorker(t, h, tok, "codex", "light", "report")
	page, e := s.Store.RuntimePage(pAlice, row.Spec.ID)
	if e != nil || page.State != "published" || page.Version == "" {
		t.Fatal("worker did not save a report")
	}
	s.taskRunnerSchedules(now.Add(time.Minute))
	runs := runnerScheduleRuns(t, h, row.Spec.ID)
	if len(runs) != 1 || runs[0].State != "succeeded" {
		t.Fatal("schedule failed")
	}
	notice, err := s.Store.Notice("np-schedule-" + runs[0].ID)
	if err != nil || notice == nil {
		t.Fatal("no delivery notice")
	}
	s.schedulePageDelivery(context.Background(), *notice, now)
	run, err := s.Store.ScheduleRun(pAlice, runs[0].ID)
	var receipt map[string]any
	if err != nil || json.Unmarshal(run.Delivery, &receipt) != nil || receipt["version_id"] != page.Version || receipt["livepage"] != "sent" {
		t.Fatal("schedule delivery did not reuse worker receipt")
	}
	_, d, err := s.runtimeProfileFor(pAlice, "docs@1")
	if err != nil {
		t.Fatal(err)
	}
	out, err := s.runtimeLivePage(context.Background(), task, d.Connections["livepage"], "read_page", nil, func() bool { return true })
	if err != nil || !strings.Contains(asString(out.(map[string]any)["body"]), "learn.microsoft.com/") {
		t.Fatal("missing external source")
	}
	t.Log("Web setup, MCP schedule, Hub tick, actual Codex light worker with scripted model, live Microsoft Learn search, private local page and single delivery receipt verified")
}
