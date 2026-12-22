package api

import (
	"context"
	"encoding/json"
	"errors"
	"strings"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/schedule"
)

func TestScheduleArtifactSwitch(t *testing.T) {
	for in, want := range map[string]string{"on": "on", "*": "on", "OFF": "off", " p:a , gh:1 ": "p:a,gh:1"} {
		if got, why := checkScheduleArtifact(nil, in); got != want || why != "" {
			t.Fatalf("%q → %q %q; want %q", in, got, why, want)
		}
	}
	for _, bad := range []string{"", "yes please", "p:a,not a principal"} {
		if _, why := checkScheduleArtifact(nil, bad); why == "" {
			t.Fatalf("%q accepted", bad)
		}
	}
	h := newFleetHarness(t)
	if h.srv.scheduleArtifactOn("p:a") {
		t.Fatal("on by default")
	}
	_ = h.srv.Store.SetFleetSetting(ScheduleArtifactKey, "p:a,gh:1", time.Now())
	if !h.srv.scheduleArtifactOn("p:a") || h.srv.scheduleArtifactOn("p:b") {
		t.Fatal("the list is not who it names")
	}
	_ = h.srv.Store.SetFleetSetting(ScheduleArtifactKey, "on", time.Now())
	if !h.srv.scheduleArtifactOn("p:b") {
		t.Fatal("on is not everyone")
	}
}

func TestRenderLightMarkdown(t *testing.T) {
	out := renderLightMarkdown("# 今日早报\n\n**要点**：<script>alert(1)</script>\n\n- 一\n- 二\n\n1. 甲\n\n| 名称 | 价格 |\n|---|---|\n| 金 | 760 |\n\n[来源](https://example.com/a?b=1&c=2) [坏](javascript:alert(1))\n\n```\n<b>x</b>\n```")
	for _, want := range []string{"<h2>今日早报</h2>", "<strong>要点</strong>", "&lt;script&gt;", "<ul><li>一</li><li>二</li></ul>", "<ol><li>甲</li></ol>",
		"<th>名称</th>", "<td>760</td>", `<a href="https://example.com/a?b=1&amp;c=2" rel="noopener">来源</a>`, "<pre>&lt;b&gt;x&lt;/b&gt;</pre>"} {
		if !strings.Contains(out, want) {
			t.Fatalf("missing %q in %s", want, out)
		}
	}
	for _, bad := range []string{"<script>", `href="javascript`} {
		if strings.Contains(out, bad) {
			t.Fatalf("%q in %s", bad, out)
		}
	}
}

func TestScheduleHeadline(t *testing.T) {
	for in, want := range map[string]string{
		"## 黄金价格提醒\n今日 760":   "黄金价格提醒",
		"\n---\n- **持仓** 无变化": "持仓 无变化",
		"":                    "",
	} {
		if got := scheduleHeadline(in); got != want {
			t.Fatalf("%q → %q; want %q", in, got, want)
		}
	}
}

// With the switch on, a succeeded run waits for its page before its card;
// the card then leads with the result and opens the page through /app/r/.
// A page that cannot be written still sends the card, with today's link.
func TestScheduleArtifactCard(t *testing.T) {
	h := newFleetHarness(t)
	now := time.Now()
	spec := schedule.Spec{ID: "schedule-art", Revision: 1, Name: "金价提醒", Prompt: "private prompt", Delivery: schedule.Delivery{WeChat: true}, At: "07:00", Timezone: "Asia/Shanghai", Enabled: true}
	row, e := h.srv.Store.SaveSchedule("alice", "create", "create", store.Schedule{Endpoint: "node", Spec: spec}, 0, now)
	if e != nil {
		t.Fatal(e)
	}
	_ = h.srv.Store.ScheduleSynced(row, "synced", "", "{}")
	day := 0
	admit := func(slot string) store.ScheduleRun {
		day++
		at := now.Add(time.Duration(day) * 25 * time.Hour)
		run, e := h.srv.Store.AdmitSchedule("alice", "node", row.Spec.ID, slot, 1, 1, false, at)
		if e != nil {
			t.Fatal(e)
		}
		run, e = h.srv.Store.FinishSchedule("alice", "node", run.ID, "succeeded", "## 金价 760，未到提醒线\n详情……", "", "fid", at)
		if e != nil {
			t.Fatal(e)
		}
		return run
	}

	// off: today's card, at once
	run := admit("slot-1")
	h.srv.scheduleNotify(run)
	if n, _ := h.srv.Store.Notice("nt-schedule-" + run.ID); n == nil {
		t.Fatal("off: no card")
	}

	_ = h.srv.Store.SetFleetSetting(ScheduleArtifactKey, "alice", now)
	run = admit("slot-2")
	h.srv.scheduleNotify(run)
	if n, _ := h.srv.Store.Notice("nt-schedule-" + run.ID); n != nil {
		t.Fatal("on: the card went before the page")
	}
	n, _ := h.srv.Store.Notice("na-schedule-" + run.ID)
	if n == nil || n.Kind != scheduleArtifactKind {
		t.Fatalf("on: no page notice: %+v", n)
	}

	// the page cannot be written here (no LivePage): retried, then given up —
	// and the card still goes, with the console's link
	for i := 0; i <= notifyRetries; i++ {
		n.Attempts = i
		h.srv.scheduleArtifactDelivery(context.Background(), *n, now)
	}
	card, _ := h.srv.Store.Notice("nt-schedule-" + run.ID)
	if card == nil {
		t.Fatal("a page that failed cost the card")
	}
	msg, ok, e := h.srv.noticeMsg(*card)
	if e != nil || !ok || !strings.Contains(msg.Link, "/app/schedules?id=") {
		t.Fatalf("fallback card: %v %v %+v", ok, e, msg)
	}

	// a written page: the card leads with the result and opens /app/r/<task>
	got, _ := h.srv.Store.ScheduleRun("alice", run.ID)
	delivery := map[string]any{}
	_ = json.Unmarshal(got.Delivery, &delivery)
	delivery["artifact"], delivery["artifact_url"] = "sent", "https://hub.example"+runtimeOpen+row.Spec.ID
	b, _ := json.Marshal(delivery)
	_ = h.srv.Store.ScheduleDelivery("alice", run.ID, b)
	msg, ok, e = h.srv.noticeMsg(*card)
	raw, _ := json.Marshal(msg)
	if e != nil || !ok || !strings.HasSuffix(msg.Link, resultPagePrefix+row.Spec.ID) || !strings.HasPrefix(oneLine(msg.Text+msg.Body), "") ||
		!strings.Contains(string(raw), "金价 760，未到提醒线 · 金价提醒") || strings.Contains(string(raw), "private prompt") {
		t.Fatalf("result card: %v %v %s", ok, e, raw)
	}
}

func TestScheduleArtifactHTML(t *testing.T) {
	spec := schedule.Spec{ID: "schedule-x", Revision: 1, Name: "AI <早报>", Prompt: "盯着 <公告>", At: "08:00", Timezone: "Asia/Shanghai", Enabled: true, Notify: "change"}
	spec.Delivery.WeChat = true
	now := time.Now()
	history := []store.ScheduleRun{
		{ID: "r3", State: "succeeded", Summary: "无变化", Ended: now.Add(-12 * time.Hour).Unix()},
		{ID: "r2", State: "succeeded", Summary: "## 昨天的<要点>\n- 旧", Ended: now.Add(-24 * time.Hour).Unix(), Delivery: []byte(`{"brief":"昨天一句话"}`)},
		{ID: "r1", State: "failed", Error: "PersonBudgetExceeded internal", Ended: now.Add(-48 * time.Hour).Unix()},
	}
	page := scheduleArtifactHTML(spec, store.ScheduleRun{Summary: "- 一条", Ended: now.Unix()}, history, "https://hub.example", now)
	for _, want := range []string{"AI &lt;早报&gt;", "<li>一条</li>", "<footer>Tokenman</footer>", `name="viewport"`, " 更新</span>",
		">往期<", ">这个任务<", "每天 08:00", "有变化才推送到微信", "昨天的&lt;要点&gt;", "<li>旧</li>", "昨天一句话", "这次没有跑完", "overflow-x:hidden",
		`href="https://hub.example/app/r/schedule-x?do=follow"`, "?do=run", "?do=pause", "?do=edit", "?do=all", `id="v2" data-when="往期 · `} {
		if !strings.Contains(page, want) {
			t.Fatalf("missing %q", want)
		}
	}
	// the result is the page: nothing about the task stands before it
	if strings.Index(page, "<li>一条</li>") > strings.Index(page, `class="bar"`) || strings.Contains(page, "任务定义") || strings.Contains(page, "盯着") {
		t.Fatal("the result comes first; the task's own words stay off the page")
	}
	if strings.Contains(page, "活页") || strings.Contains(page, "LivePage") || strings.Contains(page, "PersonBudgetExceeded") || strings.Contains(page, `id="v3"`) {
		t.Fatal("the page credits Tokenman only and keeps errors inside")
	}
	if first := scheduleArtifactHTML(spec, store.ScheduleRun{Summary: "x"}, nil, "", now); !strings.Contains(first, "这是第一次运行") {
		t.Fatal("first run")
	}
	spec.Enabled = false
	// a run that found nothing new shows what was last found, and when
	quiet := scheduleArtifactHTML(spec, store.ScheduleRun{Summary: "本期核对了 3 个栏目，无新增公告。", Ended: now.Unix(), Delivery: []byte(`{"changed":false}`)}, history, "", now)
	for _, want := range []string{"检查过，没有新变化", "本期核对了 3 个栏目", "上次变化 · ", "昨天的&lt;要点&gt;", "?do=resume", "已暂停"} {
		if !strings.Contains(quiet, want) {
			t.Fatalf("quiet run: missing %q", want)
		}
	}
	if never := scheduleArtifactHTML(spec, store.ScheduleRun{Summary: "无变化"}, nil, "", now); !strings.Contains(never, "在盯的事") || !strings.Contains(never, "盯着 &lt;公告&gt;") {
		t.Fatal("nothing found yet: the page says what it watches")
	}
}

func TestScheduleWhen(t *testing.T) {
	for cron, want := range map[string]string{"": "每天 07:30", "5 9 * * *": "每天 09:05", "0 8 * * 1-5": "工作日 08:00", "0 20 * * 1,3": "每周一、三 20:00",
		"0 9 1,15 * *": "每月 1、15 日 09:00", "*/90 * * * *": "按计划运行", "0 9,15,21 * * *": "每天 09:00、15:00、21:00",
		"17 9-21/3 * * *": "每天 09:17–21:17 每 3 小时", "*/15 * * * *": "每天每 15 分钟", "30 * * * *": "每天每小时", "0 */4 * * 1-5": "工作日每 4 小时",
		"0 9-18 * * *": "每天 09:00–18:00 每小时", "0 8 * 6 *": "按计划运行", "x 8 * * *": "按计划运行"} {
		spec := schedule.Spec{Cron: cron}
		if cron == "" {
			spec.At = "07:30"
		}
		if got := scheduleWhen(spec); got != want {
			t.Fatalf("%q → %q; want %q", cron, got, want)
		}
	}
}

func TestTokenmanSpaceName(t *testing.T) {
	for in, want := range map[string]string{"张三": "张三的空间", "": "我的空间", "微信用户": "我的空间", "微信用户_3f2a": "我的空间", "p:abc": "我的空间", " <b>李四</b> ": "b李四/b的空间"} {
		if got := tokenmanSpaceName(in, "p:abc"); got != want {
			t.Fatalf("%q → %q; want %q", in, got, want)
		}
	}
}

// A space Tokenman opened is named once after its person and every result
// page is filed under «Tokenman 任务», the folder made once and remembered.
func TestScheduleSpaceTidy(t *testing.T) {
	h := newFleetHarness(t)
	var calls []string
	folders := []any{map[string]any{"folder_id": "f-other", "name": "别的"}}
	renamedBy := ""
	call := func(tool string, in map[string]any) (map[string]any, error) {
		calls = append(calls, tool)
		switch tool {
		case "rename_workspace":
			prev := "从容的琥珀 4070 的工作区"
			if renamedBy != "" {
				prev = renamedBy
			}
			renamedBy = ""
			return map[string]any{"name": in["name"], "previous_name": prev, "changed": true}, nil
		case "list_folders":
			return map[string]any{"folders": folders}, nil
		case "create_folder":
			folders = append(folders, map[string]any{"folder_id": "f-task", "name": in["name"]})
			return map[string]any{"folder_id": "f-task", "name": in["name"]}, nil
		case "move_proposal":
			return map[string]any{"proposal_id": in["proposal_id"], "folder_id": in["folder_id"]}, nil
		}
		return nil, errors.New("unexpected " + tool)
	}
	c := runtimeConnection{Auth: "tokenman", SpaceName: "从容的琥珀 4070 的工作区"}
	if !h.srv.scheduleSpaceTidy(&c, "p:nobody", "pg1", call) || c.Named != "我的空间" || c.SpaceName != "我的空间" || c.TaskFolder != "f-task" {
		t.Fatalf("first run: %+v %v", c, calls)
	}
	calls = nil
	if h.srv.scheduleSpaceTidy(&c, "p:nobody", "pg2", call) || strings.Join(calls, ",") != "move_proposal" {
		t.Fatalf("second run should only file: %v", calls)
	}
	// a name the person chose stands
	renamedBy = "老王的店"
	c2 := runtimeConnection{Auth: "tokenman", SpaceName: "从容的琥珀 4070 的工作区"}
	calls = nil
	h.srv.scheduleSpaceTidy(&c2, "p:nobody", "", call)
	if c2.Named != "老王的店" || strings.Join(calls, ",") != "rename_workspace,rename_workspace" {
		t.Fatalf("owner's name not kept: %+v %v", c2, calls)
	}
	// a space not opened under a generated name, or one the person connected, is never renamed
	for _, c3 := range []runtimeConnection{{Auth: "tokenman", SpaceName: "我的店"}, {Auth: "oauth", SpaceName: "从容的琥珀 4070 的工作区"}} {
		calls = nil
		h.srv.scheduleSpaceTidy(&c3, "p:nobody", "pg", call)
		for _, x := range calls {
			if x == "rename_workspace" {
				t.Fatalf("renamed %+v", c3)
			}
		}
	}
	// a folder that vanished is looked up again next run
	bad := func(tool string, in map[string]any) (map[string]any, error) {
		if tool == "move_proposal" {
			return nil, errors.New("folder not found")
		}
		return call(tool, in)
	}
	if !h.srv.scheduleSpaceTidy(&c, "p:nobody", "pg3", bad) || c.TaskFolder != "" {
		t.Fatalf("lost folder kept: %+v", c)
	}
}

func TestPushVerdict(t *testing.T) {
	for in, want := range map[string]struct {
		text    string
		changed bool
	}{
		"金价 760\n\n[[TOKENMAN:UNCHANGED]]":        {"金价 760", false},
		"金价 790，越过 780\n**[[TOKENMAN:CHANGED]]**": {"金价 790，越过 780", true},
		"没有判断行": {"没有判断行", true},
		"a\n[[TOKENMAN:UNCHANGED]]\nb\n[[TOKENMAN:CHANGED]]": {"a\nb", true},
	} {
		text, changed := pushVerdict(in)
		if text != want.text || changed != want.changed {
			t.Fatalf("%q → %q %v; want %q %v", in, text, changed, want.text, want.changed)
		}
	}
	if !scheduleWatchesChange("金价跌破 700 告诉我") || !scheduleWatchesChange("监控这个网页") || scheduleWatchesChange("每天写一篇 AI 早报") {
		t.Fatal("watch words")
	}
}

// An on-change task's run that says nothing changed sends no card; one that
// changed, or says nothing, does; an every-run task always does.
func TestPushHeld(t *testing.T) {
	no, _ := json.Marshal(map[string]any{"changed": false})
	yes, _ := json.Marshal(map[string]any{"changed": true})
	for _, c := range []struct {
		delivery json.RawMessage
		notify   string
		held     bool
	}{{no, "change", true}, {yes, "change", false}, {json.RawMessage(`{}`), "change", false}, {no, "", false}} {
		if got := pushHeld(store.ScheduleRun{Delivery: c.delivery}, c.notify); got != c.held {
			t.Fatalf("%s %q → %v", c.delivery, c.notify, got)
		}
	}
}

func TestRenderLightMarkdownMovesAndAsk(t *testing.T) {
	got := renderLightMarkdown("## 需要你定\n沪指 +1.2%，创业板 -0.8%（成交 −12%）。\n\n见 https://x.example/a-5%20b?q=-3%2F 与 A-5% 不算")
	for _, want := range []string{`<h3 class="ask">需要你定</h3>`, `<span class="up">+1.2%</span>`, `<span class="dn">-0.8%</span>`, `<span class="dn">−12%</span>`} {
		if !strings.Contains(got, want) {
			t.Errorf("missing %q in %s", want, got)
		}
	}
	if n := strings.Count(got, "<span"); n != 3 {
		t.Errorf("%d spans (an address or a word was coloured): %s", n, got)
	}
	if strings.Contains(renderLightMarkdown("## 本期要点"), "ask") {
		t.Error("a plain heading was marked as a decision")
	}
}

func TestScheduleArtifactHTMLLead(t *testing.T) {
	now := time.Unix(1766300000, 0)
	spec := schedule.Spec{ID: "schedule-a", Name: "行情", Enabled: true}
	long := strings.Repeat("今天大盘震荡，成交放量。", 8)
	page := scheduleArtifactHTML(spec, store.ScheduleRun{Summary: long, Ended: now.Unix(), Delivery: []byte(`{"brief":"沪指收涨<1.2%>"}`)}, nil, "", now)
	if !strings.Contains(page, `<p class="lead">沪指收涨&lt;1.2%&gt;</p><div class="doc">`) {
		t.Error("the run's own line does not lead the page")
	}
	for _, r := range []store.ScheduleRun{
		{Summary: long, Ended: now.Unix()}, // no line of its own
		{Summary: "沪指收涨", Ended: now.Unix(), Delivery: []byte(`{"brief":"沪指收涨"}`)},              // the result is the line
		{Summary: long, Ended: now.Unix(), Delivery: []byte(`{"brief":"无新增","changed":false}`)}, // a quiet run
	} {
		if strings.Contains(scheduleArtifactHTML(spec, r, nil, "", now), `class="lead"`) {
			t.Errorf("a lead on %s", r.Delivery)
		}
	}
}
