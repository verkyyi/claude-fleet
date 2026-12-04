package api

import (
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/schedule"
)

// fleet.task_runner=all (P2, docs/dev/TASK-RUNNER.md «Everyone: all»): every
// person but those named =off goes to the runner, and nothing opens, wakes or
// keeps a pod for them.

func TestTaskRunnerAllRoutesEveryoneButOff(t *testing.T) {
	h, _ := runnerRig(t)
	runnerSet(t, h, TaskRunnerKey, "all", TaskRunnerPrefix+pBob, "off")
	if !h.srv.taskRunnerFor(pAlice) || !h.srv.taskRunnerOnly(pAlice) {
		t.Fatal("all does not route a person nobody named")
	}
	if h.srv.taskRunnerFor(pBob) || h.srv.taskRunnerOnly(pBob) {
		t.Fatal("all routes a person named =off")
	}
	// on keeps today's rule: only =on people; =off and unnamed are not routed
	runnerSet(t, h, TaskRunnerKey, "on")
	if h.srv.taskRunnerFor(pAlice) || h.srv.taskRunnerFor(pBob) || h.srv.taskRunnerOnly(pAlice) {
		t.Fatal("on routes a person not named =on")
	}
	runnerSet(t, h, TaskRunnerPrefix+pAlice, "on")
	if !h.srv.taskRunnerFor(pAlice) || h.srv.taskRunnerOnly(pAlice) {
		t.Fatal("on: a person named =on is routed but keeps their pod")
	}
}

func TestTaskRunnerRoutedByRule(t *testing.T) {
	set := map[string]string{TaskRunnerPrefix + "gh:1": "on", TaskRunnerPrefix + "gh:2": "OFF"}
	for _, c := range []struct {
		mode, pid string
		want      bool
	}{
		{"on", "gh:1", true}, {"on", "gh:2", false}, {"on", "gh:3", false},
		{"all", "gh:1", true}, {"all", "gh:2", false}, {"all", "gh:3", true},
		{"shadow", "gh:1", false}, {"off", "gh:3", false}, {"all", "", false},
	} {
		if got := taskRunnerRoutedBy(c.mode, c.pid, set); got != c.want {
			t.Errorf("%s %s: %v; want %v", c.mode, c.pid, got, c.want)
		}
	}
}

func TestTaskRunnerAllSignInOpensNothing(t *testing.T) {
	h := newFleetHarness(t)
	const pZhang = "gh:2001"
	enablePeople(t, h, pZhang)
	h.srv.FleetAdmins = []string{"ivan"}
	setHubSetting(t, h.srv, AutoAssignKey, "mac-c")
	runnerSet(t, h, TaskRunnerKey, "all")
	admin := connectNode(t, h, "mac-c-op", "mac-c", "ivan", true)
	defer admin.c.Close(websocket.StatusNormalClosure, "")

	h.srv.onPrincipalSignIn(pZhang, "zhangsan")
	if got, ok := readMsg(admin.tnode, 400*time.Millisecond); ok {
		t.Fatalf("all: a sign-in sent the machine %+v", got)
	}
	if accts, err := h.srv.Store.FleetAccounts(pZhang); err != nil || len(accts) != 0 {
		t.Fatalf("all: a sign-in recorded accounts %+v (%v)", accts, err)
	}
	st := h.srv.accountStateOf(pZhang, time.Now())
	if st == nil || st.State != "none" || !strings.Contains(st.Why, "MCP") {
		t.Fatalf("all: account state %+v; want none saying why", st)
	}

	// a person named =off signs in as before
	runnerSet(t, h, TaskRunnerPrefix+pZhang, "off")
	h.srv.onPrincipalSignIn(pZhang, "zhangsan")
	if _, op := expectAccountOp(t, admin.tnode); op.Login == "" {
		t.Fatalf("=off: no create %+v", op)
	}
}

func TestTaskRunnerAllSchedulesBindFromPods(t *testing.T) {
	h, _ := runnerRig(t)
	now := time.Now()
	mine := func(owner, id string) {
		t.Helper()
		sc := store.Schedule{Spec: schedule.Spec{ID: id, Revision: 1, Name: id, Prompt: "summarize the news", At: "07:00", Timezone: "Asia/Shanghai", Enabled: true}}
		row, err := h.srv.Store.SaveSchedule(owner, "create-"+id, "create-"+id, sc, 0, now)
		if err != nil {
			t.Fatal(err)
		}
		host := "u-" + strings.NewReplacer(":", "", "@", "").Replace(owner) + "0x"
		if err := h.srv.Store.BindSchedule(row, "ep-"+host, host, "fleetu1"); err != nil {
			t.Fatal(err)
		}
	}
	mine(pAlice, "schedule-a1")
	mine(pBob, "schedule-b1")
	runnerSet(t, h, TaskRunnerKey, "all", TaskRunnerPrefix+pBob, "off")
	h.srv.taskRunnerSchedules(now)
	a, err := h.srv.Store.Schedule(pAlice, "schedule-a1")
	if err != nil || a.Endpoint != taskRunnerEndpoint {
		t.Fatalf("all: alice's pod schedule not on the runner: %+v (%v)", a, err)
	}
	b, err := h.srv.Store.Schedule(pBob, "schedule-b1")
	if err != nil || b.Endpoint == taskRunnerEndpoint {
		t.Fatalf("all: =off bob's schedule moved to the runner: %+v (%v)", b, err)
	}
}
