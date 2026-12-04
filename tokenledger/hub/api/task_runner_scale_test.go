package api

import (
	"bytes"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/shared/control"
)

// scaleRig is a hub with the runner on for alice, the cluster's ops link up
// and spares off, so the only tickets are the runner's.
func scaleRig(t *testing.T) (*harness, *fakeOps, string) {
	t.Helper()
	runnerKeyRun.Add(1)
	h, ops := podRig(t)
	setHubSetting(t, h.srv, SparesKey, "off")
	h.srv.SessionCredKey = bytes.Repeat([]byte{7}, 32)
	enablePeople(t, h, pAlice)
	tok := svcSetup(t, h, "tokenman-runner", "tasks:run")
	runnerSet(t, h, TaskRunnerKey, "on", TaskRunnerPrefix+pAlice, "on", TaskRunnerClusterKey, testCluster)
	return h, ops, tok
}

func TestTaskRunnerAutoscaleOffSendsNothing(t *testing.T) {
	h, ops, _ := scaleRig(t)
	runnerNewTask(t, h, pAlice, "q", "hello")
	if op := h.srv.taskRunnerScaleStep(time.Now(), true); op != "" {
		t.Fatalf("autoscale off sent %s", op)
	}
	ops.quiet(300 * time.Millisecond)
}

// A queued turn wakes the runner at once (from session_new, not the tick);
// while it runs nothing is sent; idle_minutes after the last work the leader
// puts it to sleep, once; a non-leader never sleeps it; the next turn wakes it.
func TestTaskRunnerAutoscaleWakesAndSleeps(t *testing.T) {
	h, ops, tok := scaleRig(t)
	runnerSet(t, h, TaskRunnerAutoscaleKey, "on", TaskRunnerIdleMinsKey, "10")
	id := runnerNewTask(t, h, pAlice, "q", "hello")
	if tk := ops.expect(control.ClusterWakeTaskRunner); tk.Pod != "" || tk.Cluster != testCluster {
		t.Fatalf("wake ticket %+v: want the cluster alone", tk)
	}
	now := time.Now()
	waitFor(t, 3*time.Second, "the wake booked", func() bool {
		h.srv.runnerScale.mu.Lock()
		defer h.srv.runnerScale.mu.Unlock()
		return h.srv.runnerScale.state == "awake"
	})
	// awake and queued: nothing more until the resend
	if op := h.srv.taskRunnerScaleStep(now.Add(30*time.Second), true); op != "" {
		t.Fatalf("an awake runner was sent %s", op)
	}
	if tasks := runnerClaim(t, h, tok, "r1", 1); len(tasks) != 1 {
		t.Fatalf("claimed %v", tasks)
	}
	// running for long: never asleep
	if op := h.srv.taskRunnerScaleStep(now.Add(time.Hour), true); op != "" {
		t.Fatalf("a running turn's runner was sent %s", op)
	}
	if st, out := svcDo(t, h, "POST", TaskRunnerPath+id+"/result", tok, map[string]any{"runner": "r1", "ok": true, "final": "hi"}); st != 200 {
		t.Fatalf("result %d %v", st, out)
	}
	busy := now.Add(time.Hour)
	h.srv.taskRunnerScaleStep(busy, true) // idle from here
	if op := h.srv.taskRunnerScaleStep(busy.Add(9*time.Minute), true); op != "" {
		t.Fatalf("9 idle minutes sent %s", op)
	}
	if op := h.srv.taskRunnerScaleStep(busy.Add(11*time.Minute), false); op != "" {
		t.Fatalf("a non-leader sent %s", op)
	}
	if op := h.srv.taskRunnerScaleStep(busy.Add(11*time.Minute), true); op != control.ClusterSleepTaskRunner {
		t.Fatalf("11 idle minutes sent %q; want sleep", op)
	}
	ops.expect(control.ClusterSleepTaskRunner)
	if op := h.srv.taskRunnerScaleStep(busy.Add(30*time.Minute), true); op != "" {
		t.Fatalf("an asleep runner was sent %s again", op)
	}
	// the next turn wakes it
	if _, err := h.srv.CallSessionTool(agentReq(pAlice, "worker:message"), "session_say",
		map[string]any{"id": id, "text": "again", "idempotency_key": runnerKey("again")}); err != nil {
		t.Fatal(err)
	}
	ops.expect(control.ClusterWakeTaskRunner)
	if q, _, _ := h.srv.Store.RunnerDemand(); q != 1 {
		t.Fatalf("queued = %d", q)
	}
}

// A wake the cluster refused is sent again after the resend interval, not on
// every tick.
func TestTaskRunnerAutoscaleResendsAFailedWake(t *testing.T) {
	h, ops, _ := scaleRig(t)
	runnerSet(t, h, TaskRunnerAutoscaleKey, "on")
	ops.mu.Lock()
	ops.rc = 1
	ops.mu.Unlock()
	runnerNewTask(t, h, pAlice, "q", "hello")
	ops.expect(control.ClusterWakeTaskRunner)
	time.Sleep(200 * time.Millisecond)
	now := time.Now()
	if op := h.srv.taskRunnerScaleStep(now.Add(time.Minute), true); op != "" {
		t.Fatalf("a refused wake was resent after a minute: %s", op)
	}
	ops.mu.Lock()
	ops.rc = 0
	ops.mu.Unlock()
	if op := h.srv.taskRunnerScaleStep(now.Add(3*time.Minute), true); op != control.ClusterWakeTaskRunner {
		t.Fatalf("after the resend interval: %q; want wake", op)
	}
	ops.expect(control.ClusterWakeTaskRunner)
}

// While the hub scales the aws runner to zero, a light-capable runner seen
// hours ago (asleep now) still counts: a light turn stays light and waits for
// the wake instead of being run on the full engine. Without autoscale the
// short live window holds as before; the ack pool never gets the long view.
func TestTaskRunnerAutoscaleSleepingRunnerKeepsLight(t *testing.T) {
	h, _, _ := scaleRig(t)
	now := time.Now()
	if err := h.srv.Store.RunnerSeen("svc:tokenman-runner/old", "aws", []string{"claude", "codex"},
		[]string{"full", "light"}, now.Add(-3*time.Hour)); err != nil {
		t.Fatal(err)
	}
	if err := h.srv.Store.RunnerSeen("svc:tokenman-runner-ack/old", "ack", []string{"codex"},
		[]string{"light"}, now.Add(-3*time.Hour)); err != nil {
		t.Fatal(err)
	}
	if h.srv.runnerLightLive("aws", "codex", now) {
		t.Fatal("autoscale off: a runner last seen 3 h ago counted as live")
	}
	runnerSet(t, h, TaskRunnerAutoscaleKey, "on")
	if !h.srv.runnerLightLive("aws", "codex", now) {
		t.Fatal("autoscale on: the sleeping aws runner's light engine did not count")
	}
	if h.srv.runnerLightLive("ack", "codex", now) {
		t.Fatal("autoscale on: the ack pool got the sleeping runner's long view")
	}
	if h.srv.runnerLightLive("aws", "codex", now.Add(8*24*time.Hour)) {
		t.Fatal("a runner last seen 8 days ago still counted")
	}
}
