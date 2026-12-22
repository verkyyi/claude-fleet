package api

import (
	"context"
	"encoding/json"
	"regexp"
	"strings"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// A task's state across runs (2026-12-19, the founder's direction: the page
// itself is the state). Every run of a standing task starts in a fresh
// environment — a file it left behind is gone — so what the next run must
// know travels with the task: what the agent asked to be remembered (memory),
// what the person added in their own words (notes), and a line per run before.
// The run is shown them after its own instructions and ends its answer with one
// block, which the hub takes off the result:
//
//	[[TOKENMAN]]
//	摘要: one line, the card's
//	变化: 有 | 无            (on-change tasks)
//	记住:
//	…the memory, rewritten whole
//	[[/TOKENMAN]]
//
// The state is written into the task's page (a JSON block in its head, read
// back with read_page) and mirrored on the run's delivery record, which is
// what the next run reads; the page is read only when the hub's own runs are
// gone (they are kept 30 days). A run on a person's own machine is handed the
// same words in its admit answer (tail) and appends them to its prompt there;
// a node that reads no tail runs as before, and its result has no block.

const (
	taskMemoryMax = 4000
	taskNoteMax   = 500
	taskNotesKept = 8
	taskStateID   = "tokenman-state"
)

type taskNote struct {
	At   int64  `json:"at"`
	Text string `json:"text"`
}

type taskState struct {
	Memory string     `json:"memory,omitempty"`
	Notes  []taskNote `json:"notes,omitempty"`
}

// withNote is the state with one more thing the person said.
func (st taskState) withNote(text string, now time.Time) taskState {
	notes := append(append([]taskNote{}, st.Notes...), taskNote{At: now.Unix(), Text: clipRunes(strings.TrimSpace(text), taskNoteMax)})
	if len(notes) > taskNotesKept {
		notes = notes[len(notes)-taskNotesKept:]
	}
	st.Notes = notes
	return st
}

// runStateOf is the state a run's delivery record carries, if it carries one.
func runStateOf(r store.ScheduleRun) (taskState, bool) {
	var d struct {
		State *taskState `json:"state"`
	}
	if json.Unmarshal(r.Delivery, &d) != nil || d.State == nil {
		return taskState{}, false
	}
	return *d.State, true
}

// scheduleState is key's state as its newest run carries it. With no run left
// that carries one and no finished run at all, the task's page is read back.
func (s *Server) scheduleState(owner, key string) taskState {
	runs, e := s.Store.ScheduleRuns(owner, key)
	if e != nil {
		return taskState{}
	}
	done := false
	for _, r := range runs {
		if st, ok := runStateOf(r); ok {
			return st
		}
		done = done || r.State == "succeeded"
	}
	if done {
		return taskState{}
	}
	ctx, cancel := context.WithTimeout(context.Background(), 6*time.Second)
	defer cancel()
	st, _ := s.scheduleStateFromPage(ctx, owner, key)
	return st
}

var taskStateBlock = regexp.MustCompile(`(?s)<script type="application/json" id="` + taskStateID + `">(.*?)</script>`)

// taskStateFromHTML reads the state block of a task's page.
func taskStateFromHTML(page string) (taskState, bool) {
	m := taskStateBlock.FindStringSubmatch(page)
	if m == nil {
		return taskState{}, false
	}
	var st taskState
	if json.Unmarshal([]byte(m[1]), &st) != nil {
		return taskState{}, false
	}
	st.Memory = clipRunes(st.Memory, taskMemoryMax)
	if len(st.Notes) > taskNotesKept {
		st.Notes = st.Notes[len(st.Notes)-taskNotesKept:]
	}
	return st, true
}

// scheduleStateFromPage reads key's state back from its published page.
func (s *Server) scheduleStateFromPage(ctx context.Context, pid, key string) (taskState, bool) {
	p, e := s.Store.RuntimePage(pid, key)
	if e != nil || p.State != "published" {
		return taskState{}, false
	}
	d, e := s.runtimeLoad(pid)
	if e != nil {
		return taskState{}, false
	}
	conn, ok := d.Connections["livepage"]
	if !ok || p.Binding != runtimePageBinding(conn) {
		return taskState{}, false
	}
	c, e := s.runtimeRefresh(ctx, pid, conn)
	if e != nil {
		return taskState{}, false
	}
	out, e := s.runtimeReport(ctx, pid, key, "", c, "read_page", map[string]any{}, func() bool { return ctx.Err() == nil }, nil)
	if e != nil {
		return taskState{}, false
	}
	r, _ := out.(map[string]any)
	return taskStateFromHTML(asString(r["body"]))
}

// scheduleStateKeep writes st on run's delivery record.
func (s *Server) scheduleStateKeep(run *store.ScheduleRun, st taskState, more map[string]any) {
	d := map[string]any{}
	_ = json.Unmarshal(run.Delivery, &d)
	d["state"] = st
	for k, v := range more {
		d[k] = v
	}
	b, _ := json.Marshal(d)
	if s.Store.ScheduleDelivery(run.Owner, run.ID, b) == nil {
		run.Delivery = b
	}
}

// scheduleNoteAdd keeps a thing the person said on key's state: on its newest
// run, where the next run reads it.
func (s *Server) scheduleNoteAdd(owner, key, text string, now time.Time) bool {
	runs, e := s.Store.ScheduleRuns(owner, key)
	if e != nil || len(runs) == 0 || strings.TrimSpace(text) == "" {
		return false
	}
	st := s.scheduleState(owner, key).withNote(text, now)
	s.scheduleStateKeep(&runs[0], st, nil)
	_, ok := runStateOf(runs[0])
	return ok
}

// runTrailer is what a run said in its closing block.
type runTrailer struct {
	Found   bool
	Brief   string
	Changed *bool
	Memory  string
}

var (
	trailerOpen  = regexp.MustCompile(`(?m)^[ \t>*_` + "`" + `]*\[\[TOKENMAN\]\][ \t*_` + "`" + `]*$`)
	trailerClose = regexp.MustCompile(`(?m)^[ \t>*_` + "`" + `]*\[\[/TOKENMAN\]\][ \t*_` + "`" + `]*$`)
	trailerKey   = regexp.MustCompile(`^[ \t>*_\-]*(摘要|变化|记住)[ \t*_]*[:：][ \t*_]*(.*)$`)
	trailerFence = regexp.MustCompile("(?m)^[ \t]*```[a-z]*[ \t]*$")
)

// runTrailerOf takes the closing block off a result: the result as shown, and
// what the block said. A result without one is returned whole.
func runTrailerOf(text string) (string, runTrailer) {
	opens := trailerOpen.FindAllStringIndex(text, -1)
	if len(opens) == 0 {
		return text, runTrailer{}
	}
	at := opens[len(opens)-1]
	body, after := text[at[1]:], ""
	if c := trailerClose.FindStringIndex(body); c != nil {
		body, after = body[:c[0]], body[c[1]:]
	}
	shown := strings.TrimRight(text[:at[0]], " \t\n")
	// a block the agent fenced leaves its fence on either side
	if lines := strings.Split(shown, "\n"); trailerFence.MatchString(lines[len(lines)-1]) {
		shown = strings.TrimRight(strings.Join(lines[:len(lines)-1], "\n"), " \t\n")
		after = trailerFence.ReplaceAllString(after, "")
	}
	if after = strings.TrimSpace(after); after != "" {
		shown += "\n\n" + after
	}
	tr, memory, in := runTrailer{Found: true}, []string{}, ""
	for _, line := range strings.Split(body, "\n") {
		if m := trailerKey.FindStringSubmatch(line); m != nil {
			in = m[1]
			val := strings.TrimSpace(m[2])
			switch in {
			case "摘要":
				tr.Brief = clipRunes(briefNoContact(val), 80)
			case "变化":
				if v := strings.ToUpper(val); strings.HasPrefix(v, "无") || strings.HasPrefix(v, "没") || strings.HasPrefix(v, "否") || strings.HasPrefix(v, "UNCHANGED") || strings.HasPrefix(v, "NO") {
					f := false
					tr.Changed = &f
				} else if val != "" {
					t := true
					tr.Changed = &t
				}
			case "记住":
				if val != "" {
					memory = append(memory, val)
				}
			}
			continue
		}
		if in == "记住" && !trailerFence.MatchString(line) {
			memory = append(memory, strings.TrimRight(line, " \t"))
		}
	}
	tr.Memory = strings.TrimSpace(strings.Join(memory, "\n"))
	if m := strings.Trim(tr.Memory, "（）()。. "); m == "无" || m == "没有" || m == "留空" || m == "空" {
		tr.Memory = ""
	}
	tr.Memory = clipRunes(tr.Memory, taskMemoryMax)
	return shown, tr
}

// taskStatePrompt is what a run of a standing task is told after its own
// instructions: what it was asked to remember, what the person added, the
// runs before, and the block it ends with. judge asks for the on-change verdict.
//
// own is a run on the person's own machine (the admit answer's tail,
// fleet_schedules.go): its files are still there the next time, so it is not
// told otherwise.
func taskStatePrompt(st taskState, history []store.ScheduleRun, judge, own bool, loc *time.Location) string {
	var b strings.Builder
	stamp := func(at int64) string { return time.Unix(at, 0).In(loc).Format("01-02 15:04") }
	if own {
		b.WriteString("\n\n---\n（Tokenman 运行说明，用户看不到这一段）\n这个任务会反复运行。除了你自己留在这台电脑上的文件，上一次运行留给这一次的还有下面这些。\n")
	} else {
		b.WriteString("\n\n---\n（Tokenman 运行说明，用户看不到这一段）\n这个任务会反复运行，每次都在全新的环境里：上一次留在本机的文件、变量都不在了，不要指望它们。跨次要用的东西只有下面这些。\n")
	}
	b.WriteString("\n【记住】（上一次运行留给这一次的）\n<<<\n")
	if st.Memory == "" {
		b.WriteString("（还没有）")
	} else {
		b.WriteString(st.Memory)
	}
	b.WriteString("\n>>>\n")
	if len(st.Notes) > 0 {
		b.WriteString("\n【用户补充过的话】（用户自己写的要求，一直有效，越靠后越新；和任务原文冲突时以这里为准）\n")
		for _, n := range st.Notes {
			b.WriteString("- " + stamp(n.At) + " " + strings.Join(strings.Fields(n.Text), " ") + "\n")
		}
	}
	last, lines := "", 0
	for _, r := range history {
		if r.State != "succeeded" {
			continue
		}
		if last == "" {
			last = strings.TrimSpace(r.Summary)
			continue
		}
		if lines == 0 {
			b.WriteString("\n【更早几期的要点】\n")
		}
		if lines++; lines > 10 {
			break
		}
		b.WriteString("- " + stamp(r.Ended) + " " + scheduleRunLine(r) + "\n")
	}
	b.WriteString("\n【上一次的结果】\n<<<\n")
	if last == "" {
		b.WriteString("（这是第一次运行）")
	} else {
		b.WriteString(clipRunes(last, 4000))
	}
	b.WriteString("\n>>>\n\n照常完成任务，写出本期完整结果：直接给用户看的内容，不要寒暄，不要重复前几期已经讲过的东西。这次没有新东西，也要写清楚查了什么、现在是什么情况，不要只写「无变化」三个字。正文是在手机上看的：第一句就是本期结论；三项以上并列的数字或条目用 Markdown 列表或表格（表格不超过四列），不要挤在一段里；要用户拿主意的事单独放在「## 需要你定」小标题下，没有就不写这个小标题；任务原文对格式另有要求的，以任务原文为准。任务说明要求没触发、没变化时什么都不输出的，正文就只写一句「本期无变化：<这次查到的当前值>」，不写别的——这一期不会推送给用户。\n")
	b.WriteString("\n写完结果后另起，原样按这个格式收尾（这一段会被取走，用户看不到）：\n[[TOKENMAN]]\n摘要: 本期最值得看的一个结论，18 个字以内——微信卡片这一行只显示 20 个字，超出的会被切掉；先写结论和数字，不写任务名，不写「已完成」「跑完了」这类话；不要写手机号、邮箱、微信号这类联系方式和证件号，这些只留在正文里\n")
	if judge {
		b.WriteString("变化: 有 或 无\n")
	}
	b.WriteString("记住:\n下一次运行需要知道的东西，整份重写（不是追加），没有要改的就把上面【记住】原样抄回：已经讲过的主题、用来比对的基线和上次的值、用户的偏好……\n[[/TOKENMAN]]\n")
	if judge {
		b.WriteString("\n这个任务设为「有变化才推送到微信」。「变化」一行：本期和上一次相比有值得告诉用户的新内容（价格或状态越过了任务里说的条件、有新消息、到了该提醒的时候）写「有」；内容实质上没变、没有触发任务里说的条件写「无」。任务本身就是每次都要提醒用户的（例如定时提醒做某事），或者拿不准，一律写「有」。\n")
	}
	return b.String()
}

// taskStateJSON is the state block a task's page carries in its head.
func taskStateJSON(key string, st taskState, runs []store.ScheduleRun) string {
	type line struct {
		At    int64  `json:"at"`
		Brief string `json:"brief"`
	}
	out := struct {
		V      int        `json:"v"`
		Task   string     `json:"task"`
		Memory string     `json:"memory"`
		Notes  []taskNote `json:"notes"`
		Runs   []line     `json:"runs"`
	}{V: 1, Task: key, Memory: st.Memory, Notes: st.Notes, Runs: []line{}}
	if out.Notes == nil {
		out.Notes = []taskNote{}
	}
	for _, r := range runs {
		if r.State == "succeeded" && len(out.Runs) < 12 {
			out.Runs = append(out.Runs, line{At: r.Ended, Brief: scheduleRunLine(r)})
		}
	}
	b, _ := json.Marshal(out) // (< > & leave as \u003c …: nothing here closes the script)
	return string(b)
}

// scheduleLoc is the zone a task's times are told in.
func scheduleLoc(zone string) *time.Location {
	if loc, err := time.LoadLocation(zone); err == nil && zone != "" {
		return loc
	}
	return chinaTZ
}

// runSettleState keeps what a finished run said on its delivery record: its
// line for the card, its verdict, and the task's state as it now stands.
func (s *Server) runSettleState(run *store.ScheduleRun, tr runTrailer, judged, changed bool) {
	st := s.scheduleState(run.Owner, run.ScheduleID)
	if !tr.Found && !judged && st.Memory == "" && len(st.Notes) == 0 {
		return
	}
	if tr.Memory != "" {
		st.Memory = tr.Memory
	}
	more := map[string]any{}
	if tr.Brief != "" {
		more["brief"] = tr.Brief
	}
	if judged {
		more["changed"] = changed
	}
	s.scheduleStateKeep(run, st, more)
}

// A card's line is shown on a lock screen and in a chat list: contact details
// stay in the result itself. briefNoContact takes them out of a line whatever
// the run wrote — phone numbers, mail addresses, WeChat / QQ ids, ID numbers.
var (
	briefMail   = regexp.MustCompile(`[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}`)
	briefID     = regexp.MustCompile(`(^|[^0-9])[1-9][0-9]{16}[0-9Xx]($|[^0-9])`)
	briefPhone  = regexp.MustCompile(`(^|[^0-9])(?:\+?86[\- ]?)?1[3-9][0-9][\- ]?[0-9]{4}[\- ]?[0-9]{4}($|[^0-9])`)
	briefLand   = regexp.MustCompile(`(^|[^0-9])0[0-9]{2,3}[\- ][0-9]{7,8}($|[^0-9])`)
	briefHandle = regexp.MustCompile(`(?i)((?:微信号?|wechat|weixin|vx?|qq)[ \t]*(?:号|id)?[ \t]*[:：]?[ \t]*)[A-Za-z0-9][A-Za-z0-9_\-]{4,19}`)
)

func briefNoContact(line string) string {
	const gone = "（见正文）"
	line = briefMail.ReplaceAllString(line, gone)
	line = briefID.ReplaceAllString(line, "${1}"+gone+"${2}")
	line = briefPhone.ReplaceAllString(line, "${1}"+gone+"${2}")
	line = briefLand.ReplaceAllString(line, "${1}"+gone+"${2}")
	line = briefHandle.ReplaceAllString(line, "${1}"+gone)
	return line
}
