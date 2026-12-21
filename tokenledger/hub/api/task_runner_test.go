package api

import (
	"bytes"
	"fmt"
	"net/http"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credvault"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// The shared task runner (task_runner.go, docs/dev/TASK-RUNNER.md): off adds
// nothing; on, a named person's session_new queues a runner conversation, the
// runner claims it with a pass for that person alone, and the MCP tools see it
// in the same shapes as a pod's session.

func runnerRig(t *testing.T) (*harness, string) {
	t.Helper()
	runnerKeyRun.Add(1)
	h := newFleetHarness(t)
	h.srv.SessionCredKey = bytes.Repeat([]byte{7}, 32)
	enablePeople(t, h, pAlice, pBob)
	tok := svcSetup(t, h, "tokenman-runner", "tasks:run")
	return h, tok
}

func runnerSet(t *testing.T, h *harness, kv ...string) {
	t.Helper()
	for i := 0; i+1 < len(kv); i += 2 {
		if err := h.srv.Store.SetFleetSetting(kv[i], kv[i+1], time.Now()); err != nil {
			t.Fatal(err)
		}
	}
}

// runnerKeyRun keeps idempotency keys apart between runs: sessionIdems is
// process-wide, and a fresh store numbers its tasks from rt1 again, so a
// repeated test (-count) would otherwise replay the last run's answer.
// runnerRig starts a new run; within one run a key stays the same key.
var runnerKeyRun atomic.Int64

func runnerKey(k string) string { return fmt.Sprintf("%s-%d", k, runnerKeyRun.Load()) }

func runnerNewTask(t *testing.T, h *harness, who, key, text string) string {
	t.Helper()
	out, err := h.srv.CallSessionTool(agentReq(who, "worker:start"), "session_new", map[string]any{
		"idempotency_key": runnerKey(key), "items": []any{map[string]any{"text": text, "agent": "claude"}}})
	if err != nil {
		t.Fatal(err)
	}
	items := out.(map[string]any)["sessions"].([]map[string]any)
	if items[0]["state"] != "opened" {
		t.Fatalf("session_new: %v", items[0])
	}
	return items[0]["id"].(string)
}

func runnerClaim(t *testing.T, h *harness, tok, runner string, max int) []any {
	t.Helper()
	st, out := svcDo(t, h, http.MethodPost, TaskRunnerPath+"claim", tok, map[string]any{"runner": runner, "max": max})
	if st != http.StatusOK {
		t.Fatalf("claim: %d %v", st, out)
	}
	tasks, _ := out["tasks"].([]any)
	return tasks
}

func runnerRowOf(t *testing.T, h *harness, who, id string) SessionRow {
	t.Helper()
	out, err := h.srv.CallSessionTool(agentReq(who), "session_get", map[string]any{"id": id})
	if err != nil {
		t.Fatalf("session_get %s: %v", id, err)
	}
	return out.(map[string]any)["session"].(SessionRow)
}

func TestTaskRunnerOffAddsNothing(t *testing.T) {
	h, tok := runnerRig(t)
	runnerSet(t, h, TaskRunnerPrefix+pAlice, "on") // named, but the switch is off
	if h.srv.taskRunnerFor(pAlice) {
		t.Fatal("off routes a person")
	}
	if st, _ := svcDo(t, h, http.MethodPost, TaskRunnerPath+"claim", tok, map[string]any{"runner": "r1"}); st != http.StatusServiceUnavailable {
		t.Fatalf("claim with the switch off: %d; want 503", st)
	}
	runnerSet(t, h, TaskRunnerKey, "shadow")
	if h.srv.taskRunnerFor(pAlice) {
		t.Fatal("shadow routes a person")
	}
	if tasks := runnerClaim(t, h, tok, "r1", 1); len(tasks) != 0 {
		t.Fatalf("shadow claimed %v", tasks)
	}
	// a token without tasks:run never reaches the routes
	other := svcSetup(t, h, "livepage", "runs:write")
	if st, _ := svcDo(t, h, http.MethodPost, TaskRunnerPath+"claim", other, map[string]any{"runner": "r1"}); st != http.StatusForbidden {
		t.Fatalf("claim without tasks:run: %d; want 403", st)
	}
}

func TestTaskRunnerRoundTrip(t *testing.T) {
	h, tok := runnerRig(t)
	runnerSet(t, h, TaskRunnerKey, "on", TaskRunnerPrefix+pAlice, "on", TaskRunnerPrefix+pBob, "on")
	id := runnerNewTask(t, h, pAlice, "k1", "write hello.txt")
	if again := runnerNewTask(t, h, pAlice, "k1", "write hello.txt"); again != id {
		t.Fatalf("a retried session_new opened %s beside %s", again, id)
	}
	if row := runnerRowOf(t, h, pAlice, id); row.Status != "working" || row.State != "queued" || row.Agent != "claude" {
		t.Fatalf("queued row %+v", row)
	}
	// bob neither sees nor reads alice's
	out, err := h.srv.CallSessionTool(agentReq(pBob), "sessions_list", map[string]any{"view": "all"})
	if err != nil {
		t.Fatal(err)
	}
	for _, r := range listOf(t, out) {
		if r.ID == id {
			t.Fatalf("bob sees alice's runner task %+v", r)
		}
	}
	if _, err := h.srv.CallSessionTool(agentReq(pBob), "session_read", map[string]any{"id": id}); err == nil {
		t.Fatal("bob read alice's runner task")
	}

	tasks := runnerClaim(t, h, tok, "r1", 4)
	if len(tasks) != 1 {
		t.Fatalf("claimed %v", tasks)
	}
	task := tasks[0].(map[string]any)
	pass := task["pass"].(string)
	c, why := h.srv.parseSessionPass(pass, time.Now())
	if c == nil || why != "" || c.Principal != pAlice || c.Machine != taskRunnerMachine || len(c.Providers) != 1 || c.Providers[0] != credvault.Claude {
		t.Fatalf("pass claims %+v %q", c, why)
	}
	if v, _ := h.srv.verifySessionCred(pass, pAlice, credvault.Claude, true, time.Now()); !v.Valid {
		t.Fatalf("pass does not verify for claude: %+v", v)
	}
	if v, _ := h.srv.verifySessionCred(pass, "", credvault.Codex, true, time.Now()); v.Valid {
		t.Fatal("a claude task's pass covers codex")
	}
	if more := runnerClaim(t, h, tok, "r2", 4); len(more) != 0 {
		t.Fatalf("a running turn was claimed twice: %v", more)
	}
	// another runner may not report on it
	if st, _ := svcDo(t, h, http.MethodPost, TaskRunnerPath+id+"/events", tok, map[string]any{"runner": "r2",
		"events": []any{map[string]any{"kind": "tool", "text": "x"}}}); st != http.StatusConflict {
		t.Fatalf("another runner's events: %d; want 409", st)
	}
	st, ev := svcDo(t, h, http.MethodPost, TaskRunnerPath+id+"/events", tok, map[string]any{"runner": "r1",
		"events": []any{map[string]any{"kind": "tool", "text": "Write hello.txt"}}})
	if st != http.StatusOK || ev["cancel"] != false {
		t.Fatalf("events: %d %v", st, ev)
	}
	st, res := svcDo(t, h, http.MethodPost, TaskRunnerPath+id+"/result", tok, map[string]any{"runner": "r1", "ok": true,
		"final": "Done: hello.txt", "thread_id": "th-1", "archive": "QUJD",
		"files": []any{map[string]any{"path": "hello.txt", "content": "hi"}, map[string]any{"path": "../x", "content": "no"}}})
	if st != http.StatusOK || res["state"] != store.RunnerIdle {
		t.Fatalf("result: %d %v", st, res)
	}
	if v, _ := h.srv.verifySessionCred(pass, pAlice, credvault.Claude, true, time.Now()); v.Valid {
		t.Fatal("the turn's pass outlived the turn")
	}
	if row := runnerRowOf(t, h, pAlice, id); row.Status != "idle" || row.State != "turn_done" || !row.CanTalk {
		t.Fatalf("done row %+v", row)
	}
	rd, err := h.srv.CallSessionTool(agentReq(pAlice), "session_read", map[string]any{"id": id})
	if err != nil {
		t.Fatal(err)
	}
	m := rd.(map[string]any)
	turns := m["turns"].([]map[string]any)
	if len(turns) != 4 || turns[0]["role"] != "user" || turns[1]["kind"] != "tool" || turns[2]["text"] != "Done: hello.txt" || turns[3]["kind"] != "file" {
		t.Fatalf("turns %v", turns)
	}
	if files, _ := m["outputs"].([]runnerFile); len(files) != 1 || files[0].Path != "hello.txt" {
		t.Fatalf("outputs %v", m["outputs"])
	}

	// a follow-up resumes the thread
	if _, err := h.srv.CallSessionTool(agentReq(pAlice, "worker:message"), "session_say",
		map[string]any{"id": id, "text": "now add a line", "idempotency_key": runnerKey("s1")}); err != nil {
		t.Fatal(err)
	}
	tasks = runnerClaim(t, h, tok, "r1", 4)
	if len(tasks) != 1 {
		t.Fatalf("follow-up claimed %v", tasks)
	}
	task = tasks[0].(map[string]any)
	if task["turn"] != float64(2) || task["thread_id"] != "th-1" || task["archive"] != "QUJD" || task["prompt"] != "now add a line" {
		t.Fatalf("follow-up turn %v", task)
	}
	if _, err := h.srv.CallSessionTool(agentReq(pAlice, "worker:message"), "session_say",
		map[string]any{"id": id, "text": "and more", "idempotency_key": runnerKey("s2")}); err == nil {
		t.Fatal("a say while the turn runs was taken")
	}
	// stop: the runner hears it, the conversation stays open
	if _, err := h.srv.CallSessionTool(agentReq(pAlice, "worker:stop"), "session_stop", map[string]any{"id": id}); err != nil {
		t.Fatal(err)
	}
	_, ev = svcDo(t, h, http.MethodPost, TaskRunnerPath+id+"/events", tok, map[string]any{"runner": "r1", "events": []any{}})
	if ev["cancel"] != true {
		t.Fatalf("the runner did not hear the stop: %v", ev)
	}
	svcDo(t, h, http.MethodPost, TaskRunnerPath+id+"/result", tok, map[string]any{"runner": "r1", "ok": false, "error_code": "aborted"})
	if row := runnerRowOf(t, h, pAlice, id); row.Status != "idle" || row.State != "stopped" {
		t.Fatalf("stopped row %+v", row)
	}
}

func TestTaskRunnerLimits(t *testing.T) {
	h, tok := runnerRig(t)
	runnerSet(t, h, TaskRunnerKey, "on", TaskRunnerPrefix+pAlice, "on", TaskRunnerPrefix+pBob, "on",
		WorkingLimitPrefix+pAlice, "1", TaskRunnerMaxKey, "2")
	for _, k := range []string{"a1", "a2", "a3"} {
		runnerNewTask(t, h, pAlice, k, "task "+k)
	}
	runnerNewTask(t, h, pBob, "b1", "bob's")
	runnerNewTask(t, h, pBob, "b2", "bob's too")
	tasks := runnerClaim(t, h, tok, "r1", 8)
	if len(tasks) != 2 {
		t.Fatalf("claimed %d; want 2 (alice 1 by her limit, then the global cap)", len(tasks))
	}
	who := map[string]int{}
	for _, x := range tasks {
		p, _ := h.srv.parseSessionPass(x.(map[string]any)["pass"].(string), time.Now())
		who[p.Principal]++
	}
	if who[pAlice] != 1 || who[pBob] != 1 {
		t.Fatalf("claimed per person %v", who)
	}
	if more := runnerClaim(t, h, tok, "r1", 8); len(more) != 0 {
		t.Fatalf("past the global cap: %v", more)
	}
}

func TestTaskRunnerSweep(t *testing.T) {
	h, tok := runnerRig(t)
	runnerSet(t, h, TaskRunnerKey, "on", TaskRunnerPrefix+pAlice, "on")
	id := runnerNewTask(t, h, pAlice, "k", "hello")
	first := runnerClaim(t, h, tok, "r1", 1)[0].(map[string]any)["pass"].(string)
	// the runner goes silent: re-queued once, its pass revoked
	h.srv.TaskRunnerSweep(time.Now().Add(taskRunnerLease + time.Second))
	if row := runnerRowOf(t, h, pAlice, id); row.State != "queued" {
		t.Fatalf("after one silence %+v", row)
	}
	if v, _ := h.srv.verifySessionCred(first, pAlice, credvault.Claude, true, time.Now()); v.Valid {
		t.Fatal("a lost runner's pass still holds")
	}
	runnerClaim(t, h, tok, "r1", 1)
	h.srv.TaskRunnerSweep(time.Now().Add(taskRunnerLease + time.Second))
	row := runnerRowOf(t, h, pAlice, id)
	if row.Status != "needs_you" || row.State != "failed" {
		t.Fatalf("after two silences %+v", row)
	}
}

func TestTaskRunnerClaimWaits(t *testing.T) {
	h, tok := runnerRig(t)
	runnerSet(t, h, TaskRunnerKey, "on", TaskRunnerPrefix+pAlice, "on")
	done := make(chan []any, 1)
	go func() {
		st, out := svcDo(t, h, http.MethodPost, TaskRunnerPath+"claim", tok, map[string]any{"runner": "r1", "max": 1, "wait_s": 20})
		if st != http.StatusOK {
			done <- nil
			return
		}
		tasks, _ := out["tasks"].([]any)
		done <- tasks
	}()
	time.Sleep(300 * time.Millisecond)
	start := time.Now()
	runnerNewTask(t, h, pAlice, "k", "hello")
	select {
	case tasks := <-done:
		if len(tasks) != 1 {
			t.Fatalf("the held claim answered %v", tasks)
		}
		if time.Since(start) > 5*time.Second {
			t.Fatalf("the held claim took %v to see a new task", time.Since(start))
		}
	case <-time.After(15 * time.Second):
		t.Fatal("the held claim never woke")
	}
}

// A runner pass has no endpoint. With machine allowlists in force elsewhere
// its policy is machine task-runner's, not «unknown machine»: with no
// fleet.cred_allow.node.task-runner only the person's list and pools apply,
// for Claude and Codex alike; a list of its own narrows it.
func TestTaskRunnerPassResolvesUnderMachineLists(t *testing.T) {
	r := newCPRig(t)
	runnerSet(t, r.h, credNodeKey("mac-c"), `"*"`, credUserKey("gh:1005"), `"*"`)
	pass := func(id int64, agent string) string {
		t.Helper()
		p, _, err := r.h.srv.runnerPass(store.RunnerTask{ID: id, Principal: "gh:1005", Agent: agent}, time.Now())
		if err != nil {
			t.Fatal(err)
		}
		return p
	}
	if out := cpResolve(t, r, pass(1, credvault.Claude), credvault.Claude); out["valid"] != true || out["owner"] != "gh:1005" {
		t.Fatalf("claude runner pass: %v", out)
	}
	if out := cpResolve(t, r, pass(2, credvault.Codex), credvault.Codex); out["valid"] != true || out["owner"] != store.PoolPrincipal {
		t.Fatalf("codex runner pass: %v", out)
	}
	// the preflight of a runner-machine pass (物料台's codex-image) reads the
	// same policy as the resolve: never «unknown machine» where the pass works
	runner := credgate.Claims{Sub: "gh:1005", Machine: credgate.TaskRunnerMachine}
	if v, why, _ := r.h.srv.cred().Preflight(runner, credvault.Codex); v != "ok" {
		t.Fatalf("codex preflight on the runner machine = %s: %s", v, why)
	}
	if ok, why := codexImageReady(r.h.srv, "gh:1005"); !ok {
		t.Fatalf("codex-image not ready where the runner pass resolves: %s", why)
	}
	// its own machine list applies when set
	runnerSet(t, r.h, credNodeKey(taskRunnerMachine), "[]")
	if out := cpResolve(t, r, pass(3, credvault.Claude), credvault.Claude); out["valid"] == true {
		t.Fatalf("a task-runner list of [] still let a claude pass through: %v", out)
	}
	if v, why, _ := r.h.srv.cred().Preflight(runner, credvault.Claude); v == "ok" || !strings.Contains(why, "task-runner") {
		t.Fatalf("claude preflight under a task-runner list of [] = %s: %s", v, why)
	}
	// a node pass with no endpoint is still «unknown machine»: only the
	// runner's own record (machine task-runner, no endpoint) is read this way
	if got := policyEndpointOf(store.SessionCred{Machine: "mac-c"}); got != "" {
		t.Fatalf("an endpoint-less node pass reads as %q", got)
	}
}

// wait wakes when a runner turn ends, as it does for a pod session: until=done
// on a queued/running task answers working → idle at the turn's end, not at
// its timeout; until=needs_you answers a failed turn.
func TestTaskRunnerWaitWakesOnTurnEnd(t *testing.T) {
	h, tok := runnerRig(t)
	runnerSet(t, h, TaskRunnerKey, "on", TaskRunnerPrefix+pAlice, "on")
	for _, tc := range []struct {
		until, want string
		ok          bool
	}{{"done", "idle", true}, {"needs_you", "needs_you", false}, {"any", "idle", true}} {
		id := runnerNewTask(t, h, pAlice, "w-"+tc.until, "task "+tc.until)
		type res struct {
			out any
			err error
		}
		got := make(chan res, 1)
		go func() {
			out, err := h.srv.CallSessionTool(agentReq(pAlice), "wait", map[string]any{"ids": []any{id}, "until": tc.until, "timeout_s": 30})
			got <- res{out, err}
		}()
		time.Sleep(300 * time.Millisecond) // the wait has read its baseline
		tasks := runnerClaim(t, h, tok, "r1", 1)
		if len(tasks) != 1 {
			t.Fatalf("%s: claimed %v", tc.until, tasks)
		}
		if st, out := svcDo(t, h, http.MethodPost, TaskRunnerPath+id+"/result", tok, map[string]any{"runner": "r1", "ok": tc.ok,
			"final": "answer", "error_code": map[bool]string{true: "", false: "engine_error"}[tc.ok], "error": map[bool]string{true: "", false: "boom"}[tc.ok]}); st != http.StatusOK {
			t.Fatalf("%s: result %d %v", tc.until, st, out)
		}
		start := time.Now()
		select {
		case r := <-got:
			if r.err != nil {
				t.Fatalf("%s: wait: %v", tc.until, r.err)
			}
			m := r.out.(map[string]any)
			evs, _ := m["events"].([]map[string]any)
			if m["timed_out"] != false || len(evs) != 1 || evs[0]["id"] != id || evs[0]["to"] != tc.want {
				t.Fatalf("%s: wait answered %v", tc.until, m)
			}
		case <-time.After(5 * time.Second):
			t.Fatalf("%s: wait did not wake within 5 s of the turn's end", tc.until)
		}
		if d := time.Since(start); d > 3*time.Second {
			t.Fatalf("%s: wait woke %s after the turn's end", tc.until, d)
		}
	}
}

// A runner turn can end before the caller's wait reads anything (a 2 s turn):
// a cursor-less wait still answers it at once, and a wait holding a cursor from
// the last turn answers a follow-up turn that started and ended between reads.
func TestTaskRunnerWaitSeesATurnThatEndedFirst(t *testing.T) {
	h, tok := runnerRig(t)
	runnerSet(t, h, TaskRunnerKey, "on", TaskRunnerPrefix+pAlice, "on")
	id := runnerNewTask(t, h, pAlice, "fast", "quick one")
	finish := func() {
		t.Helper()
		if tasks := runnerClaim(t, h, tok, "r1", 1); len(tasks) != 1 {
			t.Fatalf("claimed %v", tasks)
		}
		if st, out := svcDo(t, h, http.MethodPost, TaskRunnerPath+id+"/result", tok, map[string]any{"runner": "r1", "ok": true, "final": "42"}); st != http.StatusOK {
			t.Fatalf("result %d %v", st, out)
		}
	}
	wait := func(args map[string]any) map[string]any {
		t.Helper()
		start := time.Now()
		out, err := h.srv.CallSessionTool(agentReq(pAlice), "wait", args)
		if err != nil {
			t.Fatal(err)
		}
		if d := time.Since(start); d > 3*time.Second {
			t.Fatalf("wait %v took %s", args, d)
		}
		return out.(map[string]any)
	}
	finish() // the turn is over before anyone waits
	m := wait(map[string]any{"ids": []any{id}, "until": "done", "timeout_s": 20})
	evs, _ := m["events"].([]map[string]any)
	if m["timed_out"] != false || len(evs) != 1 || evs[0]["to"] != "idle" {
		t.Fatalf("a cursor-less wait after a fast turn: %v", m)
	}
	cursor := m["cursor"].(string)
	// the cursor holds the ended turn: nothing new
	if m := wait(map[string]any{"ids": []any{id}, "until": "done", "timeout_s": 1, "cursor": cursor}); m["timed_out"] != true {
		t.Fatalf("the same turn answered twice: %v", m)
	}
	// a follow-up turn starts and ends between two reads
	if _, err := h.srv.CallSessionTool(agentReq(pAlice, "worker:message"), "session_say",
		map[string]any{"id": id, "text": "again", "idempotency_key": runnerKey("again")}); err != nil {
		t.Fatal(err)
	}
	finish()
	m = wait(map[string]any{"ids": []any{id}, "until": "done", "timeout_s": 20, "cursor": cursor})
	if evs, _ := m["events"].([]map[string]any); m["timed_out"] != false || len(evs) != 1 || evs[0]["to"] != "idle" {
		t.Fatalf("a follow-up turn that ended between reads: %v", m)
	}
}

// A Codex task runs the same road: its turn's pass covers codex only.
func TestTaskRunnerCodexTurn(t *testing.T) {
	h, tok := runnerRig(t)
	runnerSet(t, h, TaskRunnerKey, "on", TaskRunnerPrefix+pAlice, "on")
	out, err := h.srv.CallSessionTool(agentReq(pAlice, "worker:start"), "session_new", map[string]any{
		"idempotency_key": runnerKey("cx1"), "items": []any{map[string]any{"text": "list files", "agent": "codex"}}})
	if err != nil {
		t.Fatal(err)
	}
	id := out.(map[string]any)["sessions"].([]map[string]any)[0]["id"].(string)
	tasks := runnerClaim(t, h, tok, "r1", 4)
	if len(tasks) != 1 || tasks[0].(map[string]any)["agent"] != "codex" {
		t.Fatalf("claimed %v", tasks)
	}
	pass := tasks[0].(map[string]any)["pass"].(string)
	if v, _ := h.srv.verifySessionCred(pass, pAlice, credvault.Codex, true, time.Now()); !v.Valid {
		t.Fatalf("a codex task's pass does not verify for codex: %+v", v)
	}
	if v, _ := h.srv.verifySessionCred(pass, "", credvault.Claude, true, time.Now()); v.Valid {
		t.Fatal("a codex task's pass covers claude")
	}
	if st, res := svcDo(t, h, http.MethodPost, TaskRunnerPath+id+"/result", tok, map[string]any{"runner": "r1", "ok": true,
		"final": "a.txt b.txt", "thread_id": "codex-thread-1"}); st != http.StatusOK || res["state"] != store.RunnerIdle {
		t.Fatalf("result: %d %v", st, res)
	}
	if row := runnerRowOf(t, h, pAlice, id); row.Agent != "codex" || row.State != "turn_done" {
		t.Fatalf("codex row %+v", row)
	}
}
