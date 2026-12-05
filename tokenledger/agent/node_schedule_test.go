package agent

import (
	"context"
	"encoding/json"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/control"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/schedule"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestScheduleLaneAndStdin(t *testing.T) {
	d := t.TempDir()
	script := filepath.Join(d, "supervisor.py")
	seen := filepath.Join(d, "seen")
	_ = os.WriteFile(script, []byte("import sys,json\nopen("+quoted(seen)+",'w').write(json.dumps({'argv':sys.argv[1:],'body':json.load(sys.stdin)}))\nprint('{}')\n"), 0600)
	a := &Agent{cfg: Config{RunAs: &RunAs{Login: "alice"}, ServiceCtl: script}}
	spec := schedule.Spec{ID: "schedule-test", Revision: 1, Name: "daily", Prompt: "do not put me in argv", Agent: "claude", At: "07:00", Timezone: "Asia/Shanghai", Enabled: true}
	send := func(login string) string {
		env, _ := json.Marshal(map[string]any{"operation_id": "op1", "action": "schedule_control", "params": map[string]any{"login": login, "action": "apply", "schedule": spec}})
		m, _ := control.New(control.TypeWrite, control.Request{Method: "submit", Params: env})
		l := &capLink{}
		if !a.scheduleWrite(context.Background(), l, m) || len(l.got) != 1 {
			t.Fatal("not handled")
		}
		return string(l.got[0].Payload)
	}
	if out := send("bob"); !strings.Contains(out, "failed") {
		t.Fatal(out)
	}
	if _, e := os.Stat(seen); !os.IsNotExist(e) {
		t.Fatal("wrong lane executed")
	}
	if out := send("alice"); !strings.Contains(out, "succeeded") {
		t.Fatal(out)
	}
	var got struct {
		Argv []string       `json:"argv"`
		Body map[string]any `json:"body"`
	}
	raw, _ := os.ReadFile(seen)
	_ = json.Unmarshal(raw, &got)
	if strings.Join(got.Argv, " ") != "schedule --login alice" {
		t.Fatal(got.Argv)
	}
	if !strings.Contains(string(raw), spec.Prompt) {
		t.Fatal("prompt did not travel on stdin")
	}
	if got.Body["schedule"].(map[string]any)["agent"] != "claude" {
		t.Fatal("node dropped the selected agent", got.Body)
	}
	spec.Agent = "other"
	if out := send("alice"); !strings.Contains(out, "failed") {
		t.Fatal(out)
	}
}
func quoted(s string) string { b, _ := json.Marshal(s); return string(b) }

// A hub that still sends a runner-only field (task runner's engine / site,
// #5836) never makes the supervisor refuse the whole schedule: the agent hands
// it the runtime's form.
func TestScheduleRunnerOnlyFieldsStayOffTheSupervisor(t *testing.T) {
	d := t.TempDir()
	script := filepath.Join(d, "supervisor.py")
	seen := filepath.Join(d, "seen")
	_ = os.WriteFile(script, []byte("import sys,json\nopen("+quoted(seen)+",'w').write(sys.stdin.read())\nprint('{}')\n"), 0600)
	a := &Agent{cfg: Config{RunAs: &RunAs{Login: "alice"}, ServiceCtl: script}}
	spec := schedule.Spec{ID: "schedule-test", Revision: 1, Name: "weekly", Prompt: "p", Agent: "claude", Model: "opus", At: "07:00",
		Timezone: "Asia/Shanghai", Enabled: true, Engine: "full", EngineSet: true, Site: "global"}
	env, _ := json.Marshal(map[string]any{"operation_id": "op1", "action": "schedule_control", "params": map[string]any{"login": "alice", "action": "apply", "schedule": spec}})
	m, _ := control.New(control.TypeWrite, control.Request{Method: "submit", Params: env})
	l := &capLink{}
	if !a.scheduleWrite(context.Background(), l, m) || len(l.got) != 1 || !strings.Contains(string(l.got[0].Payload), "succeeded") {
		t.Fatal("not applied", l.got)
	}
	var body struct {
		Schedule map[string]any `json:"schedule"`
	}
	raw, _ := os.ReadFile(seen)
	if err := json.Unmarshal(raw, &body); err != nil {
		t.Fatal(err, string(raw))
	}
	for _, k := range schedule.RunnerOnly {
		if _, ok := body.Schedule[k]; ok {
			t.Fatalf("supervisor was handed runner-only %q: %s", k, raw)
		}
	}
	if body.Schedule["model"] != "opus" || body.Schedule["agent"] != "claude" {
		t.Fatalf("the node's own fields must travel: %s", raw)
	}
}
