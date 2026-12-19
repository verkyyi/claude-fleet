package api

import (
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/schedule"
)

// The hub's own reading of a sentence: when it runs, when its card goes,
// paused or not, a run now — and a sentence it reads nothing in is a thing to
// keep in mind.
func TestSayRules(t *testing.T) {
	spec := schedule.Spec{ID: "schedule-0123456789abcdef0123456789abcdef", Revision: 1, Name: "n", Prompt: "p", Cron: "30 9 * * *", Timezone: "Asia/Shanghai", Enabled: true,
		Delivery: schedule.Delivery{WeChat: true}}
	on, off := true, false
	for text, want := range map[string]sayPlan{
		"改成每天早上8点":            {Cron: "0 8 * * *"},
		"改到每天晚上八点半":           {Cron: "30 20 * * *"},
		"每天 7:15 发":           {Cron: "15 7 * * *"},
		"以后工作日下午6点推送":         {Cron: "0 18 * * 1-5"},
		"改成每周一、周四早上九点":        {Cron: "0 9 * * 1,4"},
		"改成周一到周五":             {Cron: "30 9 * * 1-5"},
		"换成周末中午12点":           {Cron: "0 12 * * 6,0"},
		"改成每2小时一次":            {Cron: "30 */2 * * *"},
		"改成每天早上8点，以后只看A股不要港股": {Cron: "0 8 * * *", Note: true},
		"暂停一周":                {Enabled: &off},
		"先停掉吧":                {Enabled: &off},
		"恢复运行":                {Enabled: &on},
		"现在再跑一次":              {Run: true},
		"马上跑一次，重点看新能源板块":      {Run: true, Note: true},
		"有变化才通知我":             {Notify: "change"},
		"没变化就别发了":             {Notify: "change"},
		"不要推送了":               {Notify: "never"},
		"以后只看 A 股，不要港股":       {Note: true},
		"明天8点提醒我开会":           {Note: true},
		"每条控制在三句以内":           {Note: true},
		"不要提醒我喝水这种小事":         {Note: true},
		"暂停播报港股的内容，只留A股的部分，其余照旧": {Note: true},
	} {
		got, _ := sayRules(text, spec)
		same := got.Cron == want.Cron && got.Notify == want.Notify && got.Note == want.Note && got.Run == want.Run &&
			(got.Enabled == nil) == (want.Enabled == nil) && (got.Enabled == nil || *got.Enabled == *want.Enabled)
		if !same {
			e := "nil"
			if got.Enabled != nil {
				e = map[bool]string{true: "on", false: "off"}[*got.Enabled]
			}
			t.Errorf("%q: cron=%q notify=%q note=%v run=%v enabled=%s", text, got.Cron, got.Notify, got.Note, got.Run, e)
		}
	}
	// a task kept as a daily HH:MM stays one; the same push mode is no change
	daily := spec
	daily.Cron, daily.At = "", "09:30"
	p, _ := sayRules("改成每天早上8点", daily)
	if next := sayWithCron(daily, p.Cron); p.Cron != "0 8 * * *" || next.At != "08:00" || next.Cron != "" {
		t.Errorf("daily: %+v → %+v", p, next)
	}
	if next := sayWithCron(daily, "0 8 * * 1-5"); next.At != "" || next.Cron != "0 8 * * 1-5" {
		t.Errorf("daily to weekdays: %+v", next)
	}
	spec.Notify = "change"
	if p, read := sayRules("有变化才通知我", spec); read || p.Notify != "" {
		t.Errorf("the same push mode is a change: %+v", p)
	}
}

func TestSayAgentPlan(t *testing.T) {
	row := store.Schedule{Spec: schedule.Spec{ID: "schedule-0123456789abcdef0123456789abcdef", Revision: 1, Name: "n", Prompt: "看 A 股和港股", Cron: "30 9 * * *", Timezone: "Asia/Shanghai",
		Enabled: true, Delivery: schedule.Delivery{WeChat: true}}}
	p, ok := sayAgentPlan("好的\n```json\n{\"cron\":\"0 8 * * 1-5\",\"enabled\":null,\"notify\":\"change\",\"prompt\":\"只看 A 股\",\"note\":false,\"run\":true}\n```", row)
	if !ok || p.Cron != "0 8 * * 1-5" || p.Notify != "change" || p.Prompt != "只看 A 股" || !p.Run || p.Enabled != nil {
		t.Fatalf("plan %+v %v", p, ok)
	}
	// nothing asked, a cron that is not one, the task as it is: no plan
	for _, final := range []string{"我不确定", `{"cron":"every day","enabled":true,"notify":"every","prompt":"看 A 股和港股"}`} {
		if p, ok := sayAgentPlan(final, row); ok {
			t.Errorf("%q made a plan: %+v", final, p)
		}
	}
}

// From the page: the sentence is read and shown as a plan, nothing changes
// until the person's own confirmation, and only for the people the setting
// covers.
func TestResultPageSay(t *testing.T) {
	h, tok := runnerRig(t)
	runnerSet(t, h, TaskRunnerKey, "on", TaskRunnerPrefix+pAlice, "on")
	_ = h.srv.Store.SetFleetSetting(ScheduleArtifactKey, "on", time.Now())
	now := time.Now().Truncate(time.Minute)
	row := runnerScheduleCreate(t, h, "say1", runnerScheduleAt(now, 5*time.Minute))
	h.srv.taskRunnerSchedules(now)
	runnerFinish(t, h, tok, true, "first result")
	h.srv.taskRunnerSchedules(now.Add(time.Minute))

	do := func(method string, q, form url.Values, origin string) *httptest.ResponseRecorder {
		t.Helper()
		q.Set("do", "say")
		target := "https://hub.example" + resultPagePrefix + row.Spec.ID + "?" + q.Encode()
		var r *http.Request
		if method == http.MethodPost {
			r = httptest.NewRequest(method, target, strings.NewReader(form.Encode()))
			r.Header.Set("Content-Type", "application/x-www-form-urlencoded")
			r.Header.Set("Origin", origin)
		} else {
			r = httptest.NewRequest(method, target, nil)
		}
		r.Host = "hub.example"
		w := httptest.NewRecorder()
		h.srv.serveResultPage(w, r.WithContext(withPrincipal(r.Context(), pAlice)), row.Spec.ID)
		return w
	}
	const mine = "https://hub.example"
	// off: the old form
	if w := do(http.MethodGet, url.Values{"text": {"暂停"}}, nil, ""); w.Code != http.StatusSeeOther || !strings.Contains(w.Header().Get("Location"), "do=follow") {
		t.Fatalf("off: %d %s", w.Code, w.Header().Get("Location"))
	}
	_ = h.srv.Store.SetFleetSetting(ResultPageSayKey, pAlice, time.Now())

	// a GET shows the plan and changes nothing
	w := do(http.MethodGet, url.Values{"text": {"改成每天早上8点"}}, nil, "")
	if w.Code != 200 || !strings.Contains(w.Body.String(), "我打算这样改") || !strings.Contains(w.Body.String(), "每天 08:00") || !strings.Contains(w.Body.String(), `name="cron" value="0 8 * * *"`) {
		t.Fatalf("plan: %d %s", w.Code, w.Body)
	}
	if got, _ := h.srv.Store.Schedule(pAlice, row.Spec.ID); got.Spec.At != row.Spec.At || got.Spec.Revision != row.Spec.Revision {
		t.Fatalf("a GET changed the task: %q", got.Spec.At)
	}
	// another site's POST does nothing
	apply := url.Values{"step": {"apply"}, "text": {"改成每天早上8点"}, "cron": {"0 8 * * *"}}
	if w = do(http.MethodPost, url.Values{}, apply, "https://evil.example"); w.Code != http.StatusForbidden {
		t.Fatalf("cross-site: %d", w.Code)
	}
	if w = do(http.MethodPost, url.Values{}, apply, mine); w.Code != 200 || !strings.Contains(w.Body.String(), "改好了") {
		t.Fatalf("apply: %d %s", w.Code, w.Body)
	}
	got, _ := h.srv.Store.Schedule(pAlice, row.Spec.ID)
	if got.Spec.At != "08:00" || got.Spec.Cron != "" || got.Spec.Revision != row.Spec.Revision+1 {
		t.Fatalf("after apply: %q %q rev %d", got.Spec.At, got.Spec.Cron, got.Spec.Revision)
	}
	// a cron that is not one is refused
	if w = do(http.MethodPost, url.Values{}, url.Values{"step": {"apply"}, "cron": {"nonsense"}}, mine); w.Code != http.StatusConflict {
		t.Fatalf("bad cron: %d", w.Code)
	}
	// a sentence the rules read nothing in: kept, with the question of a run
	w = do(http.MethodGet, url.Values{"text": {"以后只看 A 股 <b>"}}, nil, "")
	if w.Code != 200 || !strings.Contains(w.Body.String(), "记下，马上再跑一次") || !strings.Contains(w.Body.String(), "A 股 &lt;b&gt;") || strings.Contains(w.Body.String(), "<b>") {
		t.Fatalf("note: %d %s", w.Code, w.Body)
	}
	if w = do(http.MethodPost, url.Values{}, url.Values{"step": {"apply"}, "text": {"以后只看 A 股"}, "note": {"1"}}, mine); w.Code != 200 || !strings.Contains(w.Body.String(), "记下了") {
		t.Fatalf("keep: %d %s", w.Code, w.Body)
	}
	if st := h.srv.scheduleState(pAlice, row.Spec.ID); len(st.Notes) != 1 || st.Notes[0].Text != "以后只看 A 股" {
		t.Fatalf("state %+v", st)
	}
	// pause by saying so; push mode too
	if w = do(http.MethodPost, url.Values{}, url.Values{"step": {"apply"}, "text": {"暂停"}, "enabled": {"0"}, "notify": {"change"}}, mine); w.Code != 200 {
		t.Fatalf("pause: %d %s", w.Code, w.Body)
	}
	if got, _ = h.srv.Store.Schedule(pAlice, row.Spec.ID); got.Spec.Enabled || got.Spec.Notify != "change" {
		t.Fatalf("after pause: %+v", got.Spec)
	}

	// handed to an agent: a turn on the runner, hidden from the conversations,
	// its answer a plan to confirm
	w = do(http.MethodPost, url.Values{}, url.Values{"step": {"agent"}, "text": {"把任务改成只关注深圳"}}, mine)
	loc := w.Header().Get("Location")
	if w.Code != http.StatusSeeOther || !strings.Contains(loc, "wait=") {
		t.Fatalf("agent: %d %s %s", w.Code, loc, w.Body)
	}
	u, _ := url.Parse(loc)
	if w = do(http.MethodGet, u.Query(), nil, ""); w.Code != 200 || !strings.Contains(w.Body.String(), `http-equiv="refresh"`) {
		t.Fatalf("wait: %d %s", w.Code, w.Body)
	}
	for _, r := range h.srv.runnerRows(httptest.NewRequest("GET", "https://hub.example/", nil), pAlice) {
		if strings.Contains(r.Title, "改任务") {
			t.Fatalf("the reading turn is listed as a conversation: %+v", r)
		}
	}
	runnerFinish(t, h, tok, true, `{"cron":"","enabled":null,"notify":"","prompt":"只关注深圳的房价","note":false,"run":false}`)
	if w = do(http.MethodGet, u.Query(), nil, ""); w.Code != 200 || !strings.Contains(w.Body.String(), "任务说明改成") || !strings.Contains(w.Body.String(), `name="prompt" value="只关注深圳的房价"`) {
		t.Fatalf("agent plan: %d %s", w.Code, w.Body)
	}

	// the page carries the input for the people covered
	doc := scheduleSayBar(scheduleArtifactHTML(got.Spec, store.ScheduleRun{State: "succeeded", Summary: "x"}, nil, "https://hub.example", now), "https://hub.example", got.Spec.ID)
	if !strings.Contains(doc, `name="do" value="say"`) || strings.Contains(doc, `class="go" href=`) {
		t.Fatalf("the page has no input")
	}
}
