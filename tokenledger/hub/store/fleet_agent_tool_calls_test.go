package store

import (
	"testing"
	"time"
)

func TestCountAgentToolCall(t *testing.T) {
	s := newStore(t)
	if err := s.EnsureNodes(); err != nil {
		t.Fatal(err)
	}
	day := time.Date(2026, 12, 22, 1, 0, 0, 0, time.UTC)
	for _, c := range []struct {
		tool string
		bad  bool
		why  string
		at   time.Time
	}{
		{"schedules_list", false, "", day},
		{"schedule_create", true, "cron: five fields are needed", day},
		{"schedule_create", false, "ignored on success", day},
		{"schedule_create", true, "daily slots are used up", day.Add(24 * time.Hour)},
	} {
		if err := s.CountAgentToolCall("g1", c.tool, c.bad, c.why, c.at); err != nil {
			t.Fatal(err)
		}
	}
	got, last, err := s.AgentToolCalls("g1")
	if err != nil || got["schedules_list"] != [2]int64{1, 0} || got["schedule_create"] != [2]int64{3, 2} || last != "daily slots are used up" {
		t.Fatalf("calls = %v last %q err %v", got, last, err)
	}
	if other, _, _ := s.AgentToolCalls("g2"); len(other) != 0 {
		t.Fatalf("another grant's calls: %v", other)
	}
}
