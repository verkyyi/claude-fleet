package api

import (
	"bytes"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/schedule"
)

// The closing block is taken off the result; what it said is read line by line.
func TestRunTrailer(t *testing.T) {
	text, tr := runTrailerOf("## 今天\n- 香蕉怎么吃\n\n[[TOKENMAN]]\n摘要: 两岁吃香蕉的三个注意\n变化: 无\n记住:\n- 讲过：香蕉、分享玩具\n- 用户偏好：短\n[[/TOKENMAN]]")
	if text != "## 今天\n- 香蕉怎么吃" || !tr.Found || tr.Brief != "两岁吃香蕉的三个注意" || tr.Changed == nil || *tr.Changed ||
		tr.Memory != "- 讲过：香蕉、分享玩具\n- 用户偏好：短" {
		t.Fatalf("%q %+v", text, tr)
	}
	// fenced, bold keys, a full-width colon, no closing tag, 记住 left empty
	text, tr = runTrailerOf("结果\n```\n[[TOKENMAN]]\n**摘要**：金价 790\n变化：有\n记住: 无\n```")
	if text != "结果" || tr.Brief != "金价 790" || tr.Changed == nil || !*tr.Changed || tr.Memory != "" {
		t.Fatalf("%q %+v", text, tr)
	}
	if text, tr = runTrailerOf("没有收尾"); text != "没有收尾" || tr.Found {
		t.Fatalf("%q %+v", text, tr)
	}
	// the block's own words quoted mid-line are the result's
	if text, tr = runTrailerOf("格式是 [[TOKENMAN]] 这样"); tr.Found || text != "格式是 [[TOKENMAN]] 这样" {
		t.Fatalf("%q %+v", text, tr)
	}
}

func TestTaskStatePromptAndPage(t *testing.T) {
	now := time.Now()
	st := taskState{Memory: "讲过：香蕉"}.withNote("  以后短一点\n别超过三句 ", now)
	hist := []store.ScheduleRun{
		{State: "succeeded", Summary: "上一期全文", Ended: now.Add(-time.Hour).Unix()},
		{State: "failed", Ended: now.Add(-2 * time.Hour).Unix()},
		{State: "succeeded", Summary: "更早全文", Ended: now.Add(-3 * time.Hour).Unix(), Delivery: []byte(`{"brief":"更早一句"}`)},
	}
	p := taskStatePrompt(st, hist, true, false, chinaTZ)
	for _, want := range []string{"讲过：香蕉", "以后短一点 别超过三句", "上一期全文", "更早一句", "[[TOKENMAN]]", "变化: 有 或 无", "全新的环境"} {
		if !strings.Contains(p, want) {
			t.Fatalf("prompt misses %q:\n%s", want, p)
		}
	}
	if p = taskStatePrompt(taskState{}, nil, false, false, chinaTZ); strings.Contains(p, "变化:") || !strings.Contains(p, "这是第一次运行") || !strings.Contains(p, "（还没有）") {
		t.Fatalf("first run:\n%s", p)
	}
	// the page carries the state in its head, and it reads back the same
	d, _ := json.Marshal(map[string]any{"state": st, "brief": "本期一句"})
	spec := schedule.Spec{ID: "schedule-x", Name: "n", At: "08:00", Enabled: true}
	page := scheduleArtifactHTML(spec, store.ScheduleRun{State: "succeeded", Summary: "</script><b>x", Ended: now.Unix(), Delivery: d}, hist, "", now)
	got, ok := taskStateFromHTML(page)
	if !ok || got.Memory != st.Memory || len(got.Notes) != 1 || got.Notes[0].Text != "以后短一点\n别超过三句" {
		t.Fatalf("read back %+v %v", got, ok)
	}
	if strings.Index(page, taskStateID) > 400 || !strings.Contains(page, "你补充过的话") || !strings.Contains(page, `"brief":"本期一句"`) {
		t.Fatal("the state block opens the head; the sheet lists what the person added")
	}
	if _, ok = taskStateFromHTML("<html>"); ok {
		t.Fatal("a page without the block has no state")
	}
}

// A standing task on the runner: each run is shown the state, ends with the
// block, and the next run reads what the last one kept — and what the person
// added in between.
func TestTaskRunnerScheduleCarriesState(t *testing.T) {
	h, tok := runnerRig(t)
	runnerSet(t, h, TaskRunnerKey, "on", TaskRunnerPrefix+pAlice, "on")
	_ = h.srv.Store.SetFleetSetting(ScheduleArtifactKey, "on", time.Now())
	now := time.Now().Truncate(time.Minute)
	row := runnerScheduleCreate(t, h, "st1", runnerScheduleAt(now, 5*time.Minute))
	h.srv.taskRunnerSchedules(now)
	runs := runnerScheduleRuns(t, h, row.Spec.ID)
	task, err := h.srv.Store.RunnerTaskByIdem(pAlice, taskRunnerScheduleIdem+runs[0].ID)
	if err != nil || !strings.HasPrefix(task.Prompt, "summarize the news\n\n---\n") || !strings.Contains(task.Prompt, "这是第一次运行") || strings.Contains(task.Prompt, "变化:") {
		t.Fatalf("first prompt: %v %q", err, task.Prompt)
	}
	runnerFinish(t, h, tok, true, "## Today\n- one\n\n[[TOKENMAN]]\n摘要: one thing today\n记住:\ncovered: one\n[[/TOKENMAN]]")
	h.srv.taskRunnerSchedules(now.Add(time.Minute))
	runs = runnerScheduleRuns(t, h, row.Spec.ID)
	var d struct {
		Brief   string    `json:"brief"`
		Changed *bool     `json:"changed"`
		State   taskState `json:"state"`
	}
	_ = json.Unmarshal(runs[0].Delivery, &d)
	if runs[0].State != "succeeded" || runs[0].Summary != "## Today\n- one" || d.Brief != "one thing today" || d.Changed != nil || d.State.Memory != "covered: one" {
		t.Fatalf("settled %+v %+v", runs[0], d)
	}
	if h.srv.scheduleState(pAlice, row.Spec.ID).Memory != "covered: one" {
		t.Fatal("the state is the newest run's")
	}

	// the person adds a word; the next run (run now) reads all of it, and a
	// run that forgets the block keeps the state it was given
	if !h.srv.scheduleNoteAdd(pAlice, row.Spec.ID, "shorter please", now.Add(2*time.Minute)) {
		t.Fatal("note not kept")
	}
	body, _ := json.Marshal(map[string]any{"action": "run-now", "id": row.Spec.ID, "idempotency_key": runnerKey("st-now")})
	w := httptest.NewRecorder()
	h.srv.scheduleRequest(w, httptest.NewRequest(http.MethodPost, SchedulesPath, bytes.NewReader(body)), pAlice, nil)
	if w.Code != 200 {
		t.Fatalf("run-now: %d %s", w.Code, w.Body)
	}
	var second store.ScheduleRun
	for _, r := range runnerScheduleRuns(t, h, row.Spec.ID) {
		if r.State == "running" {
			second = r
		}
	}
	task, err = h.srv.Store.RunnerTaskByIdem(pAlice, taskRunnerScheduleIdem+second.ID)
	for _, want := range []string{"covered: one", "shorter please", "## Today\n- one"} {
		if err != nil || !strings.Contains(task.Prompt, want) {
			t.Fatalf("second prompt misses %q: %v\n%s", want, err, task.Prompt)
		}
	}
	runnerFinish(t, h, tok, true, "nothing new")
	h.srv.taskRunnerSchedules(now.Add(3 * time.Minute))
	st := h.srv.scheduleState(pAlice, row.Spec.ID)
	if st.Memory != "covered: one" || len(st.Notes) != 1 || st.Notes[0].Text != "shorter please" {
		t.Fatalf("carried state %+v", st)
	}
	for _, r := range runnerScheduleRuns(t, h, row.Spec.ID) {
		if r.ID == second.ID {
			if got, ok := runStateOf(r); !ok || got.Memory != "covered: one" || r.Summary != "nothing new" {
				t.Fatalf("second run %+v %+v", r, got)
			}
		}
	}
}

func TestBriefNoContact(t *testing.T) {
	for in, want := range map[string]string{
		"张老师电话 13812345678，周三上课":      "张老师电话 （见正文），周三上课",
		"联系 +86 138-1234-5678":        "联系 （见正文）",
		"发到 a.b@example.com 即可":       "发到 （见正文） 即可",
		"微信号：abc_12345 加我":            "微信号：（见正文） 加我",
		"vx: Tom-2026":                "vx: （见正文）",
		"身份证 44030119900101123X 已核对":  "身份证 （见正文） 已核对",
		"座机 0755-12345678":            "座机 （见正文）",
		"金价 2650.30 美元，较昨日涨 1.2%":     "金价 2650.30 美元，较昨日涨 1.2%",
		"订单 20261219000123456789 已发货": "订单 20261219000123456789 已发货",
		"沪指 3312.45，成交 13800 亿":       "沪指 3312.45，成交 13800 亿",
	} {
		if got := briefNoContact(in); got != want {
			t.Errorf("briefNoContact(%q) = %q, want %q", in, got, want)
		}
	}
	_, tr := runTrailerOf("正文\n[[TOKENMAN]]\n摘要: 找到房东 13912345678\n记住:\n无\n[[/TOKENMAN]]")
	if strings.Contains(tr.Brief, "139") {
		t.Errorf("brief keeps a phone number: %q", tr.Brief)
	}
	if h := scheduleHeadline("# 联系人 x@y.cn\n正文"); strings.Contains(h, "@") {
		t.Errorf("headline keeps a mail address: %q", h)
	}
}

func TestTaskStatePromptOwnMachine(t *testing.T) {
	own := taskStatePrompt(taskState{}, nil, false, true, chinaTZ)
	if strings.Contains(own, "全新的环境") || !strings.Contains(own, "留在这台电脑上的文件") || !strings.Contains(own, "[[TOKENMAN]]") {
		t.Fatalf("own-machine prompt = %q", own)
	}
}

func TestRunSaid(t *testing.T) {
	shown, tr, judged, changed := runSaid("新招呼 6 人\n\n[[TOKENMAN]]\n摘要: 新招呼 6 人，1 人已发两问\n变化: 无\n记住:\nr195\n[[/TOKENMAN]]")
	if shown != "新招呼 6 人" || tr.Brief != "新招呼 6 人，1 人已发两问" || tr.Memory != "r195" || !judged || changed {
		t.Fatalf("runSaid = %q %+v %v %v", shown, tr, judged, changed)
	}
	if shown, tr, judged, _ = runSaid("没有收尾块的结果"); shown != "没有收尾块的结果" || tr.Found || judged {
		t.Fatalf("plain result = %q %+v %v", shown, tr, judged)
	}
	if shown, _, judged, changed = runSaid("[[TOKENMAN]]\n摘要: 无\n[[/TOKENMAN]]"); shown != silentWords || !judged || changed {
		t.Fatalf("block only = %q %v %v", shown, judged, changed)
	}
}
