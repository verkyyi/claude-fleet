package api

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credvault"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

func runtimeRig(t *testing.T) (*harness, string) {
	t.Helper()
	h, tok := runnerRig(t)
	sl, err := credvault.NewSealer(bytes.Repeat([]byte{8}, 32))
	if err != nil {
		t.Fatal(err)
	}
	h.srv.Vault = &credvault.Vault{Store: h.srv.Store, Sealer: sl}
	runnerSet(t, h, TaskRunnerKey, "all")
	h.srv.FleetPublicURL = "https://test.example.org"
	h.srv.MCPPublicURL = h.srv.FleetPublicURL
	return h, tok
}

type runtimeRT func(*http.Request) (*http.Response, error)

func (f runtimeRT) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }

func runtimeBrowser(t *testing.T, s *Server, pid, path string, body any, status int) (*httptest.ResponseRecorder, map[string]any) {
	t.Helper()
	method := "GET"
	if body != nil {
		method = "POST"
	}
	data, _ := json.Marshal(body)
	req := httptest.NewRequest(method, s.FleetPublicURL+path, bytes.NewReader(data))
	req.Header.Set("Origin", s.FleetPublicURL)
	req.Header.Set("Content-Type", "application/json")
	req = req.WithContext(context.WithValue(withViewer(req.Context(), pid), principalKey{}, pid))
	w := httptest.NewRecorder()
	s.handleRuntime(w, req)
	if w.Code != status {
		t.Fatalf("runtime HTTP %s: status %d, want %d: %.180s", method, w.Code, status, w.Body.String())
	}
	var out map[string]any
	if status == 200 {
		if err := json.Unmarshal(w.Body.Bytes(), &out); err != nil {
			t.Error(err)
		}
	}
	return w, out
}

func runtimeAction(t *testing.T, h *harness, person string, body map[string]any) map[string]any {
	t.Helper()
	_, res := runtimeBrowser(t, h.srv, person, runtimePath, body, 200)
	return res
}

func runtimeClaim(t *testing.T, h *harness, tok string) map[string]any {
	t.Helper()
	if tasks := runnerClaim(t, h, tok, "legacy", 1); len(tasks) > 0 {
		t.Fatal("legacy runner claimed a profile task")
	}
	st, out := svcDo(t, h, http.MethodPost, TaskRunnerPath+"claim", tok, map[string]any{"runner": "cloud", "runtime_v1": true, "max": 1})
	tasks, _ := out["tasks"].([]any)
	if st != 200 || len(tasks) != 1 {
		t.Fatalf("claim status %d, tasks %d", st, len(tasks))
	}
	task := tasks[0].(map[string]any)
	if task["profile"] == nil || asString(task["tool_lease"]) == "" {
		t.Fatal("unversioned claim")
	}
	return task
}
func runtimeBridge(t *testing.T, h *harness, tok string, task, args map[string]any, want int) map[string]any {
	t.Helper()
	in := map[string]any{"runner": "cloud", "lease": task["tool_lease"], "turn": task["turn"], "attempt": task["attempt"]}
	for k, v := range args {
		in[k] = v
	}
	status, reply := svcDo(t, h, http.MethodPost, TaskRunnerPath+asString(task["id"])+"/mcp", tok, in)
	if status != want {
		t.Fatalf("bridge %v: HTTP %d, want %d (%v)", in["action"], status, want, reply["error"])
	}
	return reply
}
func runtimeFinish(t *testing.T, h *harness, tok string, task map[string]any, summary string) {
	t.Helper()
	status, reply := svcDo(t, h, http.MethodPost, TaskRunnerPath+asString(task["id"])+"/result", tok, map[string]any{"runner": "cloud", "ok": true, "final": summary, "turn": task["turn"], "attempt": task["attempt"]})
	if status != 200 {
		t.Fatalf("result: HTTP %d (%v)", status, reply["error"])
	}
}
func runtimeSchedule(t *testing.T, h *harness, ref string, now time.Time, page bool) store.Schedule {
	t.Helper()
	request := map[string]any{"name": "Daily notes", "prompt": "summarize the news", "at": runnerScheduleAt(now, 2*time.Minute), "idempotency_key": runnerKey("scheduled"), "profile": ref, "delivery": map[string]any{"livepage": page}}
	if _, err := h.srv.CallSessionTool(agentReq(pAlice, "worker:start"), "schedule_create", request); err == nil {
		t.Fatal("profile without grant")
	}
	if _, err := h.srv.CallSessionTool(agentReq(pAlice, "worker:start", "runtime:use"), "schedule_create", request); err != nil {
		t.Fatal(err)
	}
	schedules, err := h.srv.Store.Schedules(pAlice)
	if err != nil || len(schedules) != 1 || schedules[0].Spec.Profile != ref || schedules[0].Endpoint != taskRunnerEndpoint {
		t.Fatalf("scheduled definition: %v", err)
	}
	return schedules[0]
}
