package store

import (
	"errors"
	"fmt"
	"sync"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/shared/schedule"
)

func scheduleFixture(id string) Schedule {
	return Schedule{Endpoint: "node-a", Hostname: "host-a", Login: "alice", Spec: schedule.Spec{ID: id, Revision: 1, Name: "Daily", Prompt: "Summarize", At: "07:00", Timezone: "Asia/Shanghai", Enabled: true}}
}
func TestScheduleConcurrentLimitsAndOwnership(t *testing.T) {
	s := newStore(t)
	now := time.Now()
	var wg sync.WaitGroup
	var mu sync.Mutex
	accepted := 0
	for i := 0; i < 16; i++ {
		wg.Add(1)
		go func(i int) {
			defer wg.Done()
			id := fmt.Sprintf("schedule-%d", i)
			_, e := s.SaveSchedule("alice", id, id, scheduleFixture(id), 0, now)
			mu.Lock()
			defer mu.Unlock()
			if e == nil {
				accepted++
			} else if !errors.Is(e, ErrScheduleLimit) {
				t.Errorf("registration: %v", e)
			}
		}(i)
	}
	wg.Wait()
	if accepted != 10 {
		t.Fatalf("accepted %d", accepted)
	}
	rows, e := s.Schedules("bob")
	if e != nil || len(rows) != 0 {
		t.Fatalf("cross owner list: %v %v", rows, e)
	}
	rows, _ = s.Schedules("alice")
	row := rows[0]
	if _, e = s.Schedule("bob", row.Spec.ID); e == nil {
		t.Fatal("cross owner read")
	}
	row.Spec.Revision++
	if _, e = s.SaveSchedule("bob", "edit", "edit", row, 1, now); e == nil {
		t.Fatal("cross owner write")
	}
	if _, e = s.SaveSchedule("alice", "edit", "edit", row, 9, now); !errors.Is(e, ErrScheduleConflict) {
		t.Fatal("revision fence", e)
	}
}
func TestScheduleAdmissionRestartAndResult(t *testing.T) {
	s := newStore(t)
	now := time.Now()
	row, e := s.SaveSchedule("alice", "create", "create", scheduleFixture("schedule-test"), 0, now)
	if e != nil {
		t.Fatal(e)
	}
	if e = s.ScheduleSynced(row, "synced", "", "{}"); e != nil {
		t.Fatal(e)
	}
	r, e := s.AdmitSchedule("alice", "node-a", row.Spec.ID, "slot1", 1, 1, false, now)
	if e != nil {
		t.Fatal(e)
	}
	again, e := s.AdmitSchedule("alice", "node-a", row.Spec.ID, "slot1", 1, 1, false, now)
	if e != nil || again.ID != r.ID {
		t.Fatal("restart duplicated run", e)
	}
	if _, e = s.AdmitSchedule("alice", "node-a", row.Spec.ID, "slot2", 1, 1, false, now.Add(time.Hour)); !errors.Is(e, ErrScheduleLimit) {
		t.Fatal("active run overlap", e)
	}
	if _, e = s.FinishSchedule("alice", "node-a", r.ID, "succeeded", "", "", "fid", now); e == nil {
		t.Fatal("opened mistaken for success")
	}
	if _, e = s.FinishSchedule("alice", "node-b", r.ID, "succeeded", "result", "", "fid", now); e == nil {
		t.Fatal("another node finished run")
	}
	if _, e = s.FinishSchedule("alice", "node-a", r.ID, "succeeded", "result", "", "fid", now); e != nil {
		t.Fatal(e)
	}
	if _, e = s.AdmitSchedule("alice", "node-a", row.Spec.ID, "slot2", 1, 1, false, now.Add(time.Minute)); !errors.Is(e, ErrScheduleLimit) {
		t.Fatal("minute burst", e)
	}
	if _, e = s.AdmitSchedule("alice", "node-a", row.Spec.ID, "slot3", 1, 1, true, now); e == nil {
		t.Fatal("unauthorized manual run")
	}
}
func TestScheduleIdempotencyAndDailyBudget(t *testing.T) {
	s := newStore(t)
	now := time.Now()
	row, e := s.SaveSchedule("alice", "create", "create", scheduleFixture("schedule-test"), 0, now)
	if e != nil {
		t.Fatal(e)
	}
	again, e := s.SaveSchedule("alice", "create", "create", scheduleFixture("schedule-test"), 0, now)
	if e != nil || again.Spec.ID != row.Spec.ID {
		t.Fatal("duplicate create", e)
	}
	if _, e = s.SaveSchedule("alice", "create", "different", scheduleFixture("schedule-test"), 0, now); !errors.Is(e, ErrScheduleConflict) {
		t.Fatal("changed key", e)
	}
	_ = s.ScheduleSynced(row, "synced", "", "{}")
	for i := 0; i < 30; i++ {
		slot := fmt.Sprintf("manual-%d", i)
		_ = s.ScheduleManual("alice", row.Spec.ID, slot, now)
		run, e := s.AdmitSchedule("alice", "node-a", row.Spec.ID, slot, 1, 1, true, now)
		if e != nil {
			t.Fatal(i, e)
		}
		if _, e = s.FinishSchedule("alice", "node-a", run.ID, "succeeded", "done", "", "fid", now); e != nil {
			t.Fatal(e)
		}
	}
	_ = s.ScheduleManual("alice", row.Spec.ID, "manual-over", now)
	if _, e = s.AdmitSchedule("alice", "node-a", row.Spec.ID, "manual-over", 1, 1, true, now); !errors.Is(e, ErrScheduleLimit) {
		t.Fatal("daily cap", e)
	}
}

func TestScheduleSessionBindingAndSnapshot(t *testing.T) {
	s := newStore(t)
	now := time.Now()
	row, err := s.SaveSchedule("alice", "create", "create", scheduleFixture("schedule-test"), 0, now)
	if err != nil {
		t.Fatal(err)
	}
	if err = s.ScheduleSynced(row, "synced", "", "{}"); err != nil {
		t.Fatal(err)
	}
	run, err := s.AdmitSchedule("alice", "node-a", row.Spec.ID, "slot1", 1, 1, false, now)
	// Python uuid.uuid5(uuid.NAMESPACE_URL, 'schedule-test:slot1:1').
	if err != nil || run.SessionID != "78193701-6fac-5c18-bc40-62be38235c5b" {
		t.Fatalf("admission identity: %+v %v", run, err)
	}
	again, err := s.AdmitSchedule("alice", "node-a", row.Spec.ID, "slot1", 1, 1, false, now.Add(time.Minute))
	if err != nil || again.SessionID != run.SessionID {
		t.Fatal("replay changed identity", err)
	}
	other, err := s.ScheduleSessions("bob")
	if err != nil || len(other) != 0 {
		t.Fatal("cross-owner provenance", other, err)
	}
	finished, err := s.FinishSchedule("alice", "node-a", run.ID, "succeeded", "answer", "", "arbitrary-other-session", now)
	if err != nil || finished.SessionID != run.SessionID {
		t.Fatal("finish rebound admitted session", finished, err)
	}
	row.Spec.Name = "Renamed"
	row.Spec.Revision++
	row.Spec.Deleted = true
	row.Spec.Enabled = false
	if _, err = s.SaveSchedule("alice", "delete", "delete", row, 1, now); err != nil {
		t.Fatal(err)
	}
	own, err := s.ScheduleSessions("alice")
	if err != nil || own[run.SessionID].ID != run.ID || own[run.SessionID].Title != "Daily "+now.In(time.FixedZone("Shanghai", 8*3600)).Format("01-02") {
		t.Fatal("rename/delete changed historical source", own, err)
	}
}

// A run-now is not a scheduled slot and a late start is not a late slot: the
// hourly minimum is between the occurrences' due times (task: 小绿书 held to
// «last start + 1 h» after every 立即运行, the delay carried to every hour after).
func TestScheduleIntervalBySlotNotStart(t *testing.T) {
	s := newStore(t)
	la, _ := time.LoadLocation("America/Los_Angeles")
	t0 := time.Date(2026, 12, 18, 19, 0, 0, 0, la)
	row, e := s.SaveSchedule("alice", "create", "create", scheduleFixture("schedule-hourly"), 0, t0)
	if e != nil {
		t.Fatal(e)
	}
	_ = s.ScheduleSynced(row, "synced", "", "{}")
	id := row.Spec.ID
	slot := func(h time.Duration) string { return fmt.Sprint(t0.Add(h).Unix()) }
	admit := func(slot string, manual bool, at time.Time) (ScheduleRun, error) {
		return s.AdmitSchedule("alice", "node-a", id, slot, 1, 1, manual, at)
	}
	finish := func(r ScheduleRun, at time.Time) {
		t.Helper()
		if _, e := s.FinishSchedule("alice", "node-a", r.ID, "succeeded", "done", "", "fid", at); e != nil {
			t.Fatal(e)
		}
	}
	mustRun := func(what, slot string, manual bool, at time.Time) ScheduleRun {
		t.Helper()
		r, e := admit(slot, manual, at)
		if e != nil {
			t.Fatalf("%s: %v", what, e)
		}
		return r
	}
	refused := func(what, slot string, manual bool, at time.Time, reason string) {
		t.Helper()
		_, e := admit(slot, manual, at)
		if !errors.Is(e, ErrScheduleLimit) || ScheduleLimitReason(e) != reason || e.Error() != "schedule limit reached" {
			t.Fatalf("%s: want %s, got %v (%q)", what, reason, e, ScheduleLimitReason(e))
		}
	}
	finish(mustRun("19:00 slot", slot(0), false, t0), t0.Add(5*time.Minute))
	// 19:13 立即运行
	_ = s.ScheduleManual("alice", id, "manual-a1", t0)
	finish(mustRun("19:13 run-now", "manual-a1", true, t0.Add(13*time.Minute)), t0.Add(30*time.Minute))
	// the 20:00 slot starts at 20:00, not 20:13
	finish(mustRun("20:00 slot after a run-now", slot(time.Hour), false, t0.Add(time.Hour)), t0.Add(time.Hour+10*time.Minute))
	// the 21:00 slot is held by a run of the schedule still going, starts 21:42
	_ = s.ScheduleManual("alice", id, "manual-a2", t0)
	long := mustRun("20:50 run-now", "manual-a2", true, t0.Add(110*time.Minute))
	refused("21:00 slot while a run goes", slot(2*time.Hour), false, t0.Add(2*time.Hour), ScheduleLimitRunning)
	finish(long, t0.Add(161*time.Minute))
	late := mustRun("21:00 slot, late", slot(2*time.Hour), false, t0.Add(162*time.Minute))
	finish(late, t0.Add(170*time.Minute))
	// …and the 22:00 slot is not pushed to 22:42
	finish(mustRun("22:00 slot after a late one", slot(3*time.Hour), false, t0.Add(3*time.Hour)), t0.Add(3*time.Hour+time.Minute))
	// adjacent scheduled slots under an hour apart are still refused, an older one too
	refused("22:30 slot", slot(3*time.Hour+30*time.Minute), false, t0.Add(3*time.Hour+30*time.Minute), ScheduleLimitInterval)
	refused("an older slot", slot(150*time.Minute), false, t0.Add(3*time.Hour+31*time.Minute), ScheduleLimitInterval)
	// a run-now is never held by the hour
	_ = s.ScheduleManual("alice", id, "manual-a3", t0)
	finish(mustRun("22:02 run-now", "manual-a3", true, t0.Add(3*time.Hour+2*time.Minute)), t0.Add(3*time.Hour+3*time.Minute))
	// an older node's slot (not an epoch) keeps the old measure, a run-now excluded
	refused("non-epoch slot within the hour", "slot-x", false, t0.Add(3*time.Hour+30*time.Minute), ScheduleLimitInterval)
	finish(mustRun("non-epoch slot past the hour", "slot-x", false, t0.Add(4*time.Hour+2*time.Minute)), t0.Add(4*time.Hour+3*time.Minute))
}

// A run-now is held by the owner's runs at once and starts per day, the hour aside.
func TestScheduleManualStillHeldByParallelAndDaily(t *testing.T) {
	s := newStore(t)
	now := time.Now()
	a, _ := s.SaveSchedule("alice", "a", "a", scheduleFixture("schedule-a"), 0, now)
	b, _ := s.SaveSchedule("alice", "b", "b", scheduleFixture("schedule-b"), 0, now)
	_ = s.ScheduleSynced(a, "synced", "", "{}")
	_ = s.ScheduleSynced(b, "synced", "", "{}")
	lim := ScheduleLimits{Tasks: 10, DailySlots: 24, DailyStarts: 2, Concurrent: 1}
	_ = s.ScheduleManual("alice", a.Spec.ID, "manual-1", now)
	_ = s.ScheduleManual("alice", b.Spec.ID, "manual-2", now)
	_ = s.ScheduleManual("alice", b.Spec.ID, "manual-3", now)
	r, e := s.AdmitScheduleWithin(lim, "alice", "node-a", a.Spec.ID, "manual-1", 1, 1, true, now)
	if e != nil {
		t.Fatal(e)
	}
	if _, e = s.AdmitScheduleWithin(lim, "alice", "node-a", b.Spec.ID, "manual-2", 1, 1, true, now); ScheduleLimitReason(e) != ScheduleLimitParallel {
		t.Fatal("runs at once", e)
	}
	_, _ = s.FinishSchedule("alice", "node-a", r.ID, "succeeded", "done", "", "fid", now)
	r, e = s.AdmitScheduleWithin(lim, "alice", "node-a", b.Spec.ID, "manual-2", 1, 1, true, now)
	if e != nil {
		t.Fatal(e)
	}
	_, _ = s.FinishSchedule("alice", "node-a", r.ID, "succeeded", "done", "", "fid", now)
	if _, e = s.AdmitScheduleWithin(lim, "alice", "node-a", b.Spec.ID, "manual-3", 1, 1, true, now); ScheduleLimitReason(e) != ScheduleLimitDaily {
		t.Fatal("starts per day", e)
	}
}
