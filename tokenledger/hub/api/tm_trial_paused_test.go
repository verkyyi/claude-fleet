package api

import (
	"fmt"
	"strings"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/schedule"
)

// A task refused on a spent trial is said once — the WeChat notice and the
// page strip behind the switch, the row's own state without it — and nothing
// of it is left once the person is no longer on a spent trial.
func TestTrialPausedIsSaid(t *testing.T) {
	s, _ := newTmHarness(t, "on")
	pid, now := "p:paused", time.Now()
	spec := schedule.Spec{ID: "schedule-paused", Revision: 1, Name: "金价提醒", Prompt: "x", Delivery: schedule.Delivery{WeChat: true}, At: "07:00", Timezone: "Asia/Shanghai", Enabled: true}
	row, err := s.Store.SaveSchedule(pid, "create", "create", store.Schedule{Endpoint: taskRunnerEndpoint, Spec: spec}, 0, now)
	if err != nil {
		t.Fatal(err)
	}
	limits := "until=2020-01-01T00:00:00Z,tokens=1000000,since=2019-12-25T00:00:00Z"
	_ = s.Store.SetFleetSetting(MemberLimitsPrefix+pid, limits, now)
	st, err := s.personBudgetState(pid, now)
	if err != nil || !trialRanOut(st) {
		t.Fatalf("not a spent trial: %+v %v", st, err)
	}
	notices := func() (int, int) {
		a, _ := s.Store.NoticesOf(pid, tmNoticeKind)
		b, _ := s.Store.NoticesOf(pid, schedulePausedKind)
		return len(a), len(b)
	}

	// the row says so whatever the switch
	v, _ := s.scheduleView(row).(store.Schedule)
	if o := string(v.Observed); !strings.Contains(o, `"paused":"trial"`) || !strings.Contains(o, "试用已用完") || !strings.Contains(o, `"runner":true`) {
		t.Fatalf("row: %s", o)
	}

	// off: refused, audited, nobody written to
	s.scheduleRefused(row, "slot-1", st, now)
	if a, b := notices(); a+b != 0 {
		t.Fatalf("off: %d %d notices", a, b)
	}
	if ok, _ := s.Store.HubAuditTargetHas("schedule.refused.trial", pid); !ok {
		t.Fatal("refusal not audited")
	}

	// on for this person: one notice and one strip, however often refused
	_ = s.Store.SetFleetSetting(TmPausedNoticeKey, pid, now)
	for _, slot := range []string{"slot-2", "slot-2", "slot-3"} {
		s.scheduleRefused(row, slot, st, now)
	}
	if a, b := notices(); a != 1 || b != 1 {
		t.Fatalf("on: %d trial notices, %d strips", a, b)
	}
	m, ok, err := s.noticeMsg(store.Notice{ID: "x", Kind: tmNoticeKind, Owner: pid, Refs: []string{"trial", pid}})
	if w := fmt.Sprint(m); err != nil || !ok || !strings.Contains(w, "1 个定时任务已暂停") || !strings.Contains(w, tmPlanPage) {
		t.Fatalf("notice: ok=%v err=%v %s", ok, err, w)
	}
	s.WxGW = &WxGateway{}
	m, _, _ = s.noticeMsg(store.Notice{ID: "x", Kind: tmNoticeKind, Owner: pid, Refs: []string{"trial", pid}})
	if m.Tpl["thing2"] != "试用已用完，1个任务已暂停，点开继续使用" {
		t.Fatalf("card line: %q", m.Tpl["thing2"])
	}
	s.WxGW = nil
	// a 5h / week / paid-plan refusal is not this
	s.scheduleRefused(row, "slot-9", PersonBudgetState{Over: true, Window: "5h"}, now)
	if a, b := notices(); a != 1 || b != 1 {
		t.Fatalf("5h window wrote: %d %d", a, b)
	}

	// the strip is its own element ahead of the page's layout
	page := scheduleArtifactHTML(spec, store.ScheduleRun{Summary: "## 760"}, nil, "https://h", now)
	got := schedulePausedStrip(page, "任务已暂停：试用已用完", "https://h"+tmPlanPage)
	if !strings.Contains(got, `<body><div id="tm-paused"`) || !strings.Contains(got, "继续使用") || !strings.Contains(got, "https://h/app/me/plan") ||
		len(got)-len(page) > 700 || !strings.HasSuffix(got, page[strings.Index(page, "<body>")+6:]) {
		t.Fatalf("strip: %.400s", got)
	}

	// bought (limits lifted): the row reads as running again
	_ = s.Store.SetFleetSetting(MemberLimitsPrefix+pid, "sessions=3", now)
	s.trialPauseMemo().paused = map[string]trialPauseRead{}
	v, _ = s.scheduleView(row).(store.Schedule)
	if strings.Contains(string(v.Observed), "paused") {
		t.Fatalf("still paused after buying: %s", v.Observed)
	}

	// the plan page's opens are counted, once a minute
	s.tmPlanViewed(pid, TmPlanState{}, now)
	s.tmPlanViewed(pid, TmPlanState{}, now.Add(5*time.Second))
	if ok, _ := s.Store.HubAuditTargetHas("tm.plan.view", pid); !ok {
		t.Fatal("plan view not counted")
	}
	if out, bad := hubSettings[TmPausedNoticeKey].check(s, "not a principal!"); out != "" || !strings.Contains(bad, TmPausedNoticeKey) {
		t.Fatalf("check: %q %q", out, bad)
	}
}

// A trial with a day or less left, or four fifths used, is told on the result
// it is reading — and only behind the switch, and never once it is spent.
func TestTrialEndingWords(t *testing.T) {
	s, _ := newTmHarness(t, "on")
	pid, now := "p:ending", time.Now()
	set := func(v string) { _ = s.Store.SetFleetSetting(MemberLimitsPrefix+pid, v, now) }
	set("until=" + now.Add(5*time.Hour+time.Minute).UTC().Format(time.RFC3339) + ",tokens=1000000,since=" + now.Add(-7*24*time.Hour).UTC().Format(time.RFC3339))
	if w := s.trialEndingWords(pid, now); w != "" {
		t.Fatalf("switch off: %q", w)
	}
	_ = s.Store.SetFleetSetting(TmPausedNoticeKey, "on", now)
	if w := s.trialEndingWords(pid, now); w != "试用还剩 5 小时，到期后任务暂停" {
		t.Fatalf("hours: %q", w)
	}
	set("until=" + now.Add(72*time.Hour).UTC().Format(time.RFC3339) + ",tokens=1000000,since=" + now.Add(-7*24*time.Hour).UTC().Format(time.RFC3339))
	if w := s.trialEndingWords(pid, now); w != "" {
		t.Fatalf("three days left, nothing used: %q", w)
	}
	tmUse(t, s, pid, 850_000)
	if w := s.trialEndingWords(pid, time.Now()); w != "试用额度已用 85%，用完后任务暂停" {
		t.Fatalf("tokens: %q", w)
	}
	tmUse(t, s, pid, 200_000)
	if w := s.trialEndingWords(pid, time.Now()); w != "" {
		t.Fatalf("spent: %q", w)
	}
	set("sessions=3")
	if w := s.trialEndingWords(pid, time.Now()); w != "" {
		t.Fatalf("not on a trial: %q", w)
	}
}
