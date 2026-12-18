package store

import (
	"encoding/json"
	"fmt"
	"strings"
	"testing"
	"time"
)

func TestRuntimeOwnerAndReceipt(t *testing.T) {
	s := newStore(t)
	if err := s.EnsureRunnerTasks(); err != nil {
		t.Fatal(err)
	}
	save := func(person string, n int64, want bool) {
		t.Helper()
		if ok, err := s.SaveRuntimeDocument(person, n, []byte("opaque")); err != nil || ok != want {
			t.Fatalf("revision %d: %v %v", n, ok, err)
		}
	}
	save("alice", 0, true)
	save("alice", 0, false)
	save("alice", 1, true)
	save("alice", 1, false)
	save("bob", 0, true)
	begin := func(binding, op string, want bool) {
		t.Helper()
		if ok, e := s.BeginRuntimePage("alice", "report", binding, op, nil); e != nil || ok != want {
			t.Fatalf("begin op %s: %v %v", op, ok, e)
		}
	}
	begin("account1", "a", true)
	begin("account1", "a", false)
	begin("account1", "b", false)
	p, _ := s.RuntimePage("alice", "report")
	p.Page, p.Version, p.State = "private", "v1", "published"
	if e := s.SaveRuntimePage("alice", p); e != nil {
		t.Fatal(e)
	}
	wrong := "v0"
	if ok, e := s.BeginRuntimePage("alice", "report", "account1", "b", &wrong); e != nil || ok {
		t.Fatal("saved over another version")
	}
	begin("account2", "b", false)
	begin("account1", "b", true)
	if e := s.SaveRuntimePage("alice", p); e == nil {
		t.Fatal("replaced current page with stale receipt")
	}
	latest, _ := s.RuntimePage("alice", "report")
	if latest.Page != p.Page || latest.Version != "" || latest.Operation != "b" {
		t.Fatal("expected existing page for new operation")
	}
	latest.State = "unconfirmed"
	if e := s.SaveRuntimePage("alice", latest); e != nil {
		t.Fatal(e)
	}
	begin("account1", "c", false)
	old, _ := s.RuntimePageOperation("alice", "report", "a")
	if old.Version != "v1" {
		t.Fatal("lost earlier receipt")
	}
	if e := s.pruneRuntime(time.Now().Add(time.Hour)); e != nil {
		t.Fatal(e)
	}
	old, _ = s.RuntimePageOperation("alice", "report", "a")
	if old.Version != "" {
		t.Fatal("receipt not pruned")
	}
	begin("account1", "c", false)
	if err := s.EraseRuntimeDocument("alice"); err != nil {
		t.Fatal(err)
	}
	if n, _, e := s.RuntimeDocument("alice"); e != nil || n != 0 {
		t.Fatal("not erased")
	}
	if n, _, e := s.RuntimeDocument("bob"); e != nil || n != 1 {
		t.Fatal("wrong person erased")
	}
	if cur, _ := s.RuntimePage("alice", "report"); cur.Page != "" {
		t.Fatal("page binding survived erasure")
	}
}

func TestRuntimeDemandSuppression(t *testing.T) {
	s := newStore(t)
	if err := s.EnsureRunnerTasks(); err != nil {
		t.Fatal(err)
	}
	now := time.Now().UTC().Truncate(24 * time.Hour)
	start := now.AddDate(0, 0, -7)
	for i := 0; i < 7; i++ {
		title, key, when := "新闻周报", "task", start
		if i < 4 {
			title += " 财经"
		}
		if i < 5 {
			key = "schedule:01"
		}
		if i == 6 {
			when = now
		}
		task, _, e := s.CreateRunnerTask(RunnerTask{Principal: fmt.Sprintf("secret-person-%d", i), Title: title, Agent: "codex", IdemKey: key, Prompt: "secret input"}, when)
		if e != nil {
			t.Fatal(e)
		}
		for _, ok := range []bool{false, i < 5, false} {
			if err := s.RecordRuntimeUse(task.ID, 1, "livepage", ok); err != nil {
				t.Fatal(err)
			}
		}
		if i < 4 {
			_ = s.RecordRuntimeUse(task.ID, 2, "custom", true)
		}
	}
	out, e := s.RuntimeDemand(start, now)
	if e != nil {
		t.Fatal(e)
	}
	raw, _ := json.Marshal(out)
	for _, word := range []string{"secret", "custom", "finance", "新闻"} {
		if strings.Contains(string(raw), word) {
			t.Error("unsuppressed data")
		}
	}
	if len(out["scenarios"]) != 3 || len(out["presets"]) != 1 {
		t.Fatal(string(raw))
	}
	for _, row := range out["scenarios"] {
		if row.People != 6 || row.Tasks != 6 || row.Scheduled != 5 || row.Successful != -1 {
			t.Fatal(row)
		}
	}
	if p := out["presets"][0]; p.Successful != 5 || p.Tasks != 6 || p.Key != "livepage" {
		t.Fatal(p)
	}
	if err := s.EraseRuntimeDocument("secret-person-0"); err != nil {
		t.Fatal(err)
	}
	if out, e = s.RuntimeDemand(start, now); e != nil || len(out["presets"]) != 1 || out["presets"][0].Successful != -1 {
		t.Fatalf("erasure: %v %v", e, out)
	}
	if err := s.pruneRuntime(now); err != nil {
		t.Fatal(err)
	}
	if out, e = s.RuntimeDemand(start, now); e != nil || len(out["presets"]) > 0 {
		t.Fatal("stale usage")
	}
}
