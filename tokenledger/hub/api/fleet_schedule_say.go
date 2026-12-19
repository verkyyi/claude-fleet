package api

import (
	"context"
	"encoding/json"
	"errors"
	"html"
	"net/http"
	"net/url"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/schedule"
)

// «Say a sentence» on a result page (2026-12-19, the founder's call: a task is
// changed by saying so, the field-by-field form is the advanced way). The page
// carries one input; what is typed arrives here as /app/r/<task>?do=say&text=…
// (a top-level GET: the page is on LivePage's origin, and only a navigation
// brings this side's sign-in with it). Nothing is changed on that GET. The
// sentence is read into a plan — when it runs, paused or not, when its card
// goes, a thing to keep in mind, a run now — the plan is shown in words, and
// only the person's confirmation (a same-origin POST) does it.
//
// Reading the sentence: the hub's own rules first (instant, no model); a
// sentence they do not read is a thing to keep in mind — the task's own agent
// reads those every run and they outrank the task's text. The person may also
// hand the sentence to an agent (a short turn on the shared task runner, on
// the person's own budget — the hub has no model of its own), which may
// rewrite the task's text too; its plan is confirmed the same way.

// ResultPageSayKey gates all of it; off, the page keeps its link to «follow».
const ResultPageSayKey = "fleet.result_page_say"

const sayIdemPrefix = "page-say-"

func init() {
	hubSettings[ResultPageSayKey] = hubSetting{def: "off",
		help: "a result page takes a sentence and changes the task by it, after the person confirms: off | on (everyone) | principals comma-separated",
		check: func(_ *Server, v string) (string, string) {
			out, bad := checkScheduleArtifact(nil, v)
			return out, strings.ReplaceAll(bad, ScheduleArtifactKey, ResultPageSayKey)
		}}
}

func (s *Server) resultSayOn(pid string) bool {
	v := strings.TrimSpace(s.setting(ResultPageSayKey))
	switch strings.ToLower(v) {
	case "", "off":
		return false
	case "on", "*":
		return true
	}
	for _, p := range strings.Split(v, ",") {
		if strings.TrimSpace(p) == pid {
			return true
		}
	}
	return false
}

// sayPlan is what a sentence asks of a task. The zero value asks nothing.
type sayPlan struct {
	Cron    string // the new cron, "" = as it is
	Enabled *bool  // pause / resume
	Notify  string // every | change | never, "" = as it is
	Prompt  string // the task's text rewritten whole (an agent's plan only)
	Note    bool   // keep the sentence on the task's state
	Run     bool   // run now
}

func (p sayPlan) changesTask() bool {
	return p.Cron != "" || p.Enabled != nil || p.Notify != "" || p.Prompt != ""
}

func (p sayPlan) empty() bool { return !p.changesTask() && !p.Note && !p.Run }

var (
	sayNum   = `([0-9]{1,2}|[零〇一二两三四五六七八九十]{1,3})`
	sayClock = regexp.MustCompile(`(凌晨|早上|早晨|清晨|上午|中午|下午|傍晚|晚上|夜里|半夜)?[ \t]*` + sayNum + `[ \t]*(?:[:：点时])[ \t]*(半|一刻|三刻|整|` + sayNum + `分?)?`)
	sayRange = regexp.MustCompile(`(?:每个?)?(?:周|星期|礼拜)([一二三四五六日天])[ \t]*(?:到|至|-|~|～)[ \t]*(?:周|星期|礼拜)?([一二三四五六日天])`)
	sayDay   = regexp.MustCompile(`(?:每个?)?(?:周|星期|礼拜)([一二三四五六日天])`)
	sayDays  = regexp.MustCompile(`(?:[、,，和及跟与][ \t]*(?:周|星期|礼拜)?([一二三四五六日天]))`)
	sayDaily = regexp.MustCompile(`每天|每日|天天|每一天`)
	sayWork  = regexp.MustCompile(`每个?工作日|工作日`)
	sayWeekE = regexp.MustCompile(`每个?周末|周末`)
	sayHours = regexp.MustCompile(`每(?:隔)?[ \t]*` + sayNum + `?[ \t]*个?(?:小时|钟头)`)
	sayOnce  = regexp.MustCompile(`今天|明天|后天|今晚|明早|明晚|下周|下个?月|[0-9]+[月号日]`)
	sayCue   = regexp.MustCompile(`改|调|换|挪|设|变成|每天|每日|天天|每个?周|每个?星期|工作日|周末|每(?:隔)?[ \t0-9一二两三四五六七八九十]*个?(?:小时|钟头)`)

	sayPause  = regexp.MustCompile(`暂停|停掉|停止|停一下|先停|停了吧?$|别跑了|不用跑了|不要再跑|关掉(?:这个)?任务`)
	sayResume = regexp.MustCompile(`恢复|继续运行|继续跑|重新开始|重新开启|重新启用|接着跑`)
	sayRun    = regexp.MustCompile(`(?:现在|马上|立刻|立即|这就)[^，。,.]{0,6}(?:跑|运行|执行|来|查|更新)|再(?:跑|运行|执行|来|查|更新)一?[次遍期下回]|重跑|重新(?:跑|运行|执行)`)
	sayChange = regexp.MustCompile(`有(?:新)?(?:变化|变动|更新|新消息|新情况|新内容)[^，。,.]{0,4}(?:才|再|时|的时候)[^，。,.]{0,3}(?:推|通知|发|告诉|提醒)|没(?:有)?(?:变化|事|新消息|新内容|更新)[^，。,.]{0,6}(?:别|不要|不用|就不)[^，。,.]{0,2}(?:推|通知|发|打扰|提醒)`)
	sayEvery  = regexp.MustCompile(`每次(?:运行)?(?:后|完)?都?(?:要)?(?:给我)?(?:推|通知|发|告诉|提醒)`)
	sayNever  = regexp.MustCompile(`(?:不要|不用|别|停止|关闭|关掉|取消)(?:再)?(?:给我)?(?:发)?(?:微信)?(?:推送|通知|推)(?:了|我)*$|不推送|只(?:留|放|存)在(?:页面|这一页)`)

	sayFiller = regexp.MustCompile(`改成|改为|改到|改在|调到|调成|调整|换成|换到|设成|设为|设置|时间|运行|执行|推送|通知|微信|发送|给我|以后|这个|任务|一次|然后|并且|同时|现在|马上|立刻|立即|[把请帮我吧就都再跑发的点在到，。、,.；;！!\s]`)
)

func sayInt(v string) (int, bool) {
	if n, e := strconv.Atoi(v); e == nil {
		return n, true
	}
	digit := map[rune]int{'零': 0, '〇': 0, '一': 1, '二': 2, '两': 2, '三': 3, '四': 4, '五': 5, '六': 6, '七': 7, '八': 8, '九': 9}
	n, seen := 0, false
	rs := []rune(v)
	for i, r := range rs {
		switch {
		case r == '十':
			if n == 0 {
				n = 1
			}
			n *= 10
			seen = true
		case i == len(rs)-1 || rs[i+1] == '十':
			d, ok := digit[r]
			if !ok {
				return 0, false
			}
			n += d
			seen = true
		default:
			return 0, false
		}
	}
	return n, seen
}

func sayWeekday(v string) string {
	return map[string]string{"一": "1", "二": "2", "三": "3", "四": "4", "五": "5", "六": "6", "日": "0", "天": "0"}[v]
}

// sayRules reads text by the hub's own rules. A sentence they read nothing in
// comes back as a thing to keep in mind (Note), read false.
func sayRules(text string, spec schedule.Spec) (plan sayPlan, read bool) {
	text = strings.TrimSpace(text)
	rest := text
	cut := func(re *regexp.Regexp) { rest = re.ReplaceAllString(rest, " ") }
	short := utf8.RuneCountInString(text) <= 16

	// when it runs
	if sayCue.MatchString(text) && !sayOnce.MatchString(text) {
		f := strings.Fields(sayCronOf(spec))
		if len(f) == 5 {
			min, hour, dom, dow, got := f[0], f[1], f[2], f[4], false
			if m := sayHours.FindStringSubmatch(text); m != nil {
				n := 1
				if m[1] != "" {
					n, _ = sayInt(m[1])
				}
				if n >= 1 && n <= 12 {
					if _, e := strconv.Atoi(min); e != nil {
						min = "0"
					}
					hour, dom, dow, got = "*/"+strconv.Itoa(n), "*", "*", true
					if n == 1 {
						hour = "*"
					}
					cut(sayHours)
				}
			} else {
				days := ""
				switch {
				case sayRange.MatchString(text):
					m := sayRange.FindStringSubmatch(text)
					a, b := sayWeekday(m[1]), sayWeekday(m[2])
					if b == "0" {
						b = "7"
					}
					if a != "0" && a < b {
						days = a + "-" + b
						if b == "7" {
							days = a + "-6,0"
						}
					}
					cut(sayRange)
				case sayWork.MatchString(text):
					days = "1-5"
					cut(sayWork)
				case sayWeekE.MatchString(text):
					days = "6,0"
					cut(sayWeekE)
				case sayDay.MatchString(text):
					at := sayDay.FindStringSubmatchIndex(text)
					list := []string{sayWeekday(text[at[2]:at[3]])}
					tail := text[at[1]:]
					for {
						m := sayDays.FindStringSubmatchIndex(tail)
						if m == nil || m[0] != 0 {
							break
						}
						if d := sayWeekday(tail[m[2]:m[3]]); !hasString(list, d) {
							list = append(list, d)
						}
						tail = tail[m[1]:]
					}
					days = strings.Join(list, ",")
					rest = strings.Replace(rest, text[at[0]:len(text)-len(tail)], " ", 1)
				case sayDaily.MatchString(text):
					days = "*"
					cut(sayDaily)
				}
				clock := false
				if m := sayClock.FindStringSubmatch(text); m != nil {
					h, ok := sayInt(m[2])
					mm := 0
					switch {
					case m[3] == "半":
						mm = 30
					case m[3] == "一刻":
						mm = 15
					case m[3] == "三刻":
						mm = 45
					case m[4] != "":
						mm, _ = sayInt(m[4])
					}
					switch m[1] {
					case "下午", "傍晚", "晚上", "夜里":
						if h < 12 {
							h += 12
						}
					case "中午":
						if h < 11 {
							h += 12
						}
					case "凌晨", "半夜":
						if h == 12 {
							h = 0
						}
					}
					if ok && h >= 0 && h <= 23 && mm >= 0 && mm <= 59 {
						min, hour, clock = strconv.Itoa(mm), strconv.Itoa(h), true
						cut(sayClock)
					}
				}
				_, e1 := strconv.Atoi(min)
				_, e2 := strconv.Atoi(hour)
				if (clock || days != "") && e1 == nil && e2 == nil {
					if days != "" {
						dom, dow = "*", days
					}
					got = true
				}
			}
			if cron := strings.Join([]string{min, hour, dom, f[3], dow}, " "); got && cron != sayCronOf(spec) {
				if _, e := schedule.Validate(sayWithCron(spec, cron)); e == nil {
					plan.Cron = cron
				}
			}
		}
	}

	// when its card goes
	switch {
	case sayChange.MatchString(text):
		plan.Notify = "change"
		cut(sayChange)
	case sayEvery.MatchString(text):
		plan.Notify = "every"
		cut(sayEvery)
	case short && sayNever.MatchString(text):
		plan.Notify = "never"
		cut(sayNever)
	}
	if plan.Notify == sayNotifyOf(spec) {
		plan.Notify = ""
	}

	// paused or not, a run now
	switch {
	case plan.Notify == "" && plan.Cron == "" && short && sayPause.MatchString(text):
		off := false
		plan.Enabled = &off
		return plan, true
	case plan.Notify == "" && plan.Cron == "" && short && sayResume.MatchString(text):
		on := true
		plan.Enabled = &on
		return plan, true
	case sayRun.MatchString(text):
		plan.Run = true
		cut(sayRun)
	}
	if plan.empty() {
		return sayPlan{Note: true}, false
	}
	// what is left of the sentence is something to keep in mind
	if utf8.RuneCountInString(sayFiller.ReplaceAllString(rest, "")) >= 4 {
		plan.Note = true
	}
	return plan, true
}

// sayCronOf is when spec runs as a cron: its own, or its daily HH:MM.
func sayCronOf(spec schedule.Spec) string {
	if t, e := time.Parse("15:04", spec.At); spec.At != "" && e == nil {
		return strconv.Itoa(t.Minute()) + " " + strconv.Itoa(t.Hour()) + " * * *"
	}
	return spec.Cron
}

var sayDailyCron = regexp.MustCompile(`^([0-9]{1,2}) ([0-9]{1,2}) \* \* \*$`)

// sayWithCron is spec running at cron: a task kept as a daily HH:MM stays one
// when the new time is one too.
func sayWithCron(spec schedule.Spec, cron string) schedule.Spec {
	if m := sayDailyCron.FindStringSubmatch(cron); m != nil && spec.At != "" {
		mm, _ := strconv.Atoi(m[1])
		hh, _ := strconv.Atoi(m[2])
		spec.At, spec.Cron = clockWords(hh, mm), ""
		return spec
	}
	spec.At, spec.Cron = "", cron
	return spec
}

// sayNotifyOf is spec's push mode in the plan's words.
func sayNotifyOf(spec schedule.Spec) string {
	switch {
	case !spec.Delivery.WeChat:
		return "never"
	case spec.Notify == "change":
		return "change"
	}
	return "every"
}

var sayNotifyWords = map[string]string{"every": "每次运行后推送到微信", "change": "有变化才推送到微信", "never": "不推送，结果只在这一页"}

// sayWords is the plan as the person is shown it, a line a change.
func sayWords(p sayPlan, row store.Schedule, text string, onRunner bool) []string {
	var out []string
	if p.Cron != "" {
		out = append(out, "运行时间："+scheduleWhen(row.Spec)+" → "+scheduleWhen(sayWithCron(row.Spec, p.Cron)))
	}
	if p.Notify != "" {
		out = append(out, "推送："+sayNotifyWords[sayNotifyOf(row.Spec)]+" → "+sayNotifyWords[p.Notify])
	}
	if p.Enabled != nil {
		switch {
		case *p.Enabled && row.Spec.Enabled:
			out = append(out, "这个任务本来就在运行，不用恢复")
		case *p.Enabled:
			out = append(out, "恢复运行，按原来的时间继续（"+scheduleWhen(row.Spec)+"）")
		case !row.Spec.Enabled:
			out = append(out, "这个任务已经是暂停的")
		default:
			out = append(out, "暂停这个任务。结果页和往期都留着；到时间不会自动恢复，要用的时候回到这一页说「恢复」")
		}
	}
	if p.Prompt != "" {
		out = append(out, "任务说明改成：\n"+clipRunes(p.Prompt, 600))
	}
	if p.Note {
		if onRunner {
			out = append(out, "记下这句话，以后每次运行都按它来：「"+clipRunes(text, 120)+"」")
		} else {
			out = append(out, "这个任务在你自己的电脑上运行，补充的话带不过去（这一条不会生效）")
		}
	}
	if p.Run {
		out = append(out, "马上再跑一次，跑完后结果页会更新")
	}
	return out
}

// sayApply does a confirmed plan: the task's changes in one revision, then the
// sentence kept, then the run.
func (s *Server) sayApply(r *http.Request, pid string, row store.Schedule, p sayPlan, text string, onRunner bool, now time.Time) error {
	key := row.Spec.ID
	if p.changesTask() {
		expected := row.Spec.Revision
		if p.Cron != "" {
			row.Spec = sayWithCron(row.Spec, p.Cron)
		}
		if p.Enabled != nil {
			row.Spec.Enabled = *p.Enabled
		}
		switch p.Notify {
		case "every":
			row.Spec.Delivery.WeChat, row.Spec.Notify = true, ""
		case "change":
			row.Spec.Delivery.WeChat, row.Spec.Notify = true, "change"
		case "never":
			row.Spec.Delivery.WeChat = false
		}
		if p.Prompt != "" {
			row.Spec.Prompt = p.Prompt
			if row.Endpoint == taskRunnerEndpoint && row.Spec.Profile == "" {
				row.Spec.Engine = scheduleEngine(row.Spec)
			}
		}
		if _, e := schedule.Validate(row.Spec); e != nil {
			return e
		}
		row.Spec.Revision = expected + 1
		raw, _ := json.Marshal(map[string]any{"result_page": "say", "id": key, "revision": expected, "text": text})
		saved, e := s.Store.SaveScheduleWithin(s.scheduleLimitsFor(pid), pid, "result-page-say-"+key+"-"+strconv.FormatInt(expected, 10), string(raw), row, expected, now)
		if e != nil {
			return e
		}
		if saved.SyncState == "pending" {
			s.installSchedule(r.Context(), saved)
			if again, e := s.Store.Schedule(pid, key); e == nil {
				saved = again
			}
		}
		row = saved
	}
	if p.Note && onRunner && strings.TrimSpace(text) != "" && !s.scheduleNoteAdd(pid, key, text, now) {
		return errors.New("note not kept")
	}
	if p.Run {
		return s.scheduleRunNow(r.Context(), row, "result-page-"+key+"-"+strconv.FormatInt(now.Unix()/60, 10), now)
	}
	s.scheduleRepage(pid, key, "say", now) // no run to write the page: write it as the task now stands
	return nil
}

// scheduleRepage writes key's page again over its newest result, after the
// task itself changed (when it runs, paused, what was added): the page says
// what is true now without waiting for the next run. In the background; a
// page that cannot be written stays as it was.
func (s *Server) scheduleRepage(pid, key, why string, now time.Time) {
	if s.Store == nil || !s.scheduleArtifactOn(pid) {
		return
	}
	go func() {
		ctx, cancel := context.WithTimeout(context.Background(), 40*time.Second)
		defer cancel()
		row, e := s.Store.Schedule(pid, key)
		page, perr := s.Store.RuntimePage(pid, key)
		if e != nil || row.Spec.Deleted || perr != nil || page.State != "published" {
			return
		}
		runs, _ := s.Store.ScheduleRuns(pid, key)
		for i := range runs {
			if runs[i].State == "running" {
				return // its own write is coming
			}
			if runs[i].State == "succeeded" && strings.TrimSpace(runs[i].Summary) != "" {
				op := key + "/" + why + "-" + strconv.FormatInt(row.Spec.Revision, 10) + "-" + strconv.FormatInt(now.Unix(), 10) + "/1"
				_, state, err := s.scheduleArtifactWrite(ctx, runs[i], row, op, nil, now)
				_ = s.Store.HubAudit(notifyActor, "schedule.result_page.rewrite", pid, map[bool]string{true: "ok", false: "failed"}[err == nil && state == "published"], key+" · "+why, now)
				return
			}
		}
	}()
}

// scheduleSayBar turns the page's «add a sentence» link into the input itself:
// what is typed goes to do=say (a navigation — this side's sign-in comes with
// it), where it is read and confirmed.
func scheduleSayBar(doc, base, key string) string {
	esc := html.EscapeString
	at := base + resultPagePrefix + key
	link := `<a class="go" href="` + esc(at+"?do=follow") + `">补充一句，再跑一次…</a>`
	form := `<form class="go" method="get" action="` + esc(at) + `" style="display:flex;gap:6px;padding:0;background:none;overflow:visible"><input type="hidden" name="do" value="say">` +
		`<input name="text" maxlength="` + strconv.Itoa(taskNoteMax) + `" required enterkeyhint="send" autocomplete="off" placeholder="跟它说一句…" aria-label="跟它说一句：改时间、补充要求、再跑一次" style="flex:1;min-width:0;font:inherit;font-size:16px;border:0;border-radius:999px;padding:6px 14px;background:#f2f3f5;color:#1f2329;outline:0">` +
		`<button type="submit" style="background:#1f2329;color:#fff">发送</button></form>`
	return strings.Replace(doc, link, form, 1)
}

// sayAgentPrompt is the turn an agent is given to read a sentence the rules
// did not: the task as it stands, the sentence, and the one JSON it answers.
func sayAgentPrompt(row store.Schedule, text string) string {
	sp := row.Spec
	var b strings.Builder
	b.WriteString("你在帮 Tokenman 的用户修改他的一个定时任务。不需要联网、不需要运行任何命令、不要创建文件，直接回答。\n\n【任务现在的样子】\n")
	b.WriteString("名称：" + sp.Name + "\n运行时间：" + scheduleWhen(sp) + "（cron：" + sayCronOf(sp) + "，时区 " + sp.Timezone + "）\n")
	b.WriteString("状态：" + map[bool]string{true: "运行中", false: "已暂停"}[sp.Enabled] + "\n推送：" + sayNotifyWords[sayNotifyOf(sp)] + "\n")
	b.WriteString("任务说明：\n<<<\n" + clipRunes(sp.Prompt, 3000) + "\n>>>\n\n【用户在结果页上说的话】\n<<<\n" + clipRunes(text, taskNoteMax) + "\n>>>\n\n")
	b.WriteString("判断用户想怎么改，只输出一个 JSON 对象（不要别的文字），字段：\n")
	b.WriteString(`{"cron":"新的 5 段 cron（分 时 日 月 周，按任务时区），不改时间就留空","enabled":true 恢复 / false 暂停 / null 不变,"notify":"every 每次都推 / change 有变化才推 / never 不推，不改就留空","prompt":"只有用户明确要改变任务做的事时，给出整份改写后的任务说明（保留原文里没让改的部分）；只是偏好、口味、补充要求就留空","note":true 表示把用户这句话记下来、以后每次运行都参考（偏好和补充要求用这个）,"run":true 表示用户要现在马上再跑一次}`)
	b.WriteString("\n拿不准的字段一律按「不改」。一小时内最多运行一次，不要给出更密的 cron。")
	return b.String()
}

var sayJSON = regexp.MustCompile(`(?s)\{.*\}`)

// sayAgentPlan reads an agent's answer into a plan the task can take.
func sayAgentPlan(final string, row store.Schedule) (sayPlan, bool) {
	var a struct {
		Cron    string `json:"cron"`
		Enabled *bool  `json:"enabled"`
		Notify  string `json:"notify"`
		Prompt  string `json:"prompt"`
		Note    bool   `json:"note"`
		Run     bool   `json:"run"`
	}
	raw := sayJSON.FindString(final)
	if raw == "" || json.Unmarshal([]byte(raw), &a) != nil {
		return sayPlan{}, false
	}
	p := sayPlan{Note: a.Note, Run: a.Run}
	if c := strings.Join(strings.Fields(a.Cron), " "); c != "" && c != sayCronOf(row.Spec) {
		if _, e := schedule.Validate(sayWithCron(row.Spec, c)); e == nil {
			p.Cron = c
		}
	}
	if a.Enabled != nil && *a.Enabled != row.Spec.Enabled {
		p.Enabled = a.Enabled
	}
	if (a.Notify == "every" || a.Notify == "change" || a.Notify == "never") && a.Notify != sayNotifyOf(row.Spec) {
		p.Notify = a.Notify
	}
	if t := strings.TrimSpace(a.Prompt); t != "" && t != strings.TrimSpace(row.Spec.Prompt) {
		p.Prompt = clipRunes(t, 8000)
	}
	return p, !p.empty()
}

// sayAgentStart hands a sentence to an agent: one short turn on the shared
// task runner, on pid's own budget. The turn is not shown among the person's
// conversations (runnerRows).
func (s *Server) sayAgentStart(pid string, row store.Schedule, text string, now time.Time) (int64, error) {
	if !s.taskRunnerFor(pid) {
		return 0, errors.New("no runner")
	}
	if st, e := s.personBudgetState(pid, now); e != nil || st.Over {
		return 0, errors.New("over budget")
	}
	agent := row.Spec.Agent
	if agent == "" && row.Spec.Model == "" && s.runnerEngineFor(pid) == store.RunnerEngineLight {
		agent = "codex"
	}
	if agent != "codex" {
		agent = "claude"
	}
	prompt := sayAgentPrompt(row, text)
	placed, engine, _, _ := s.runnerPlaceTurn(pid, agent, runnerSiteAuto, store.RunnerEngineLight, prompt, now)
	t, _, err := s.Store.CreateRunnerTask(store.RunnerTask{Principal: pid, Agent: agent, Title: "改任务：" + runnerTitle(text),
		IdemKey: sayIdemPrefix + scheduleHash(pid, row.Spec.ID+"|"+text+"|"+strconv.FormatInt(now.Unix()/300, 10)), Prompt: prompt,
		Site: runnerSiteAuto, Placed: placed, Engine: engine}, now)
	if err != nil {
		return 0, err
	}
	s.taskRunnerNudge()
	return t.ID, nil
}

const (
	sayWaitEvery = 3  // seconds between looks
	sayWaitLooks = 30 // then the sentence is kept as it is
)

// serveResultSay is «say a sentence» for key's owner pid.
func (s *Server) serveResultSay(w http.ResponseWriter, r *http.Request, pid string, row store.Schedule) {
	key := row.Spec.ID
	page := resultPagePrefix + url.PathEscape(key)
	onRunner := row.Endpoint == taskRunnerEndpoint && row.Spec.Profile == ""
	esc := html.EscapeString
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("Referrer-Policy", "same-origin") // the sentence is in this address
	var b strings.Builder
	open := func(sub, head string) {
		b.WriteString(`<!doctype html><html lang="zh"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><meta name="robots" content="noindex">` + head + `<title>`)
		b.WriteString(esc(row.Spec.Name))
		b.WriteString(`</title><style>` + resultFollowCSS + `.plan{margin:0 0 6px;padding:0 0 0 1.2em}.plan li{padding:3px 0;white-space:pre-wrap;overflow-wrap:anywhere}.said{background:#f7f8fa;border-radius:12px;padding:10px 12px;margin:0 0 16px;color:#51565d;font-size:14px;overflow-wrap:anywhere}</style></head><body><main><h1>`)
		b.WriteString(esc(row.Spec.Name))
		b.WriteString(`</h1><p class="sub">`)
		b.WriteString(sub)
		b.WriteString(`</p>`)
	}
	shut := func(status int) {
		b.WriteString(`<a class="btn ghost" href="` + esc(page) + `">回到结果</a><footer>Tokenman</footer></main></body></html>`)
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		w.WriteHeader(status)
		_, _ = w.Write([]byte(b.String()))
	}
	post := func(label, class string, fields map[string]string) {
		b.WriteString(`<form method="post" action="` + esc(page+"?do=say") + `">`)
		for k, v := range fields {
			b.WriteString(`<input type="hidden" name="` + esc(k) + `" value="` + esc(v) + `">`)
		}
		b.WriteString(`<button type="submit"` + class + `>` + label + `</button></form>`)
	}
	planFields := func(p sayPlan, text string) map[string]string {
		f := map[string]string{"step": "apply", "text": text}
		if p.Cron != "" {
			f["cron"] = p.Cron
		}
		if p.Enabled != nil {
			f["enabled"] = map[bool]string{true: "1", false: "0"}[*p.Enabled]
		}
		if p.Notify != "" {
			f["notify"] = p.Notify
		}
		if p.Prompt != "" {
			f["prompt"] = p.Prompt
		}
		if p.Note {
			f["note"] = "1"
		}
		if p.Run {
			f["run"] = "1"
		}
		return f
	}
	agentOffer := func(text, label string) {
		if !onRunner || !s.taskRunnerFor(pid) {
			return
		}
		if st, e := s.personBudgetState(pid, time.Now()); e != nil || st.Over {
			return
		}
		post(label, ` class="ghost"`, map[string]string{"step": "agent", "text": text})
	}
	// confirm shows a plan and takes the person's yes
	confirm := func(p sayPlan, text string, byAgent bool) {
		said := `<p class="said">你说：` + esc(clipRunes(text, 200)) + `</p>`
		if p.Enabled != nil && *p.Enabled == row.Spec.Enabled {
			if p.Enabled = nil; p.empty() {
				open(map[bool]string{true: "这个任务本来就在运行，不用恢复。", false: "这个任务已经是暂停的。"}[row.Spec.Enabled], "")
				b.WriteString(said)
				shut(http.StatusOK)
				return
			}
		}
		if !p.changesTask() && !p.Run {
			// a thing to keep in mind: the one question is whether to run on it now
			if !onRunner {
				open("这个任务在你自己的电脑上运行，补充的话带不过去。可以马上再跑一次，或者去改任务说明。", "")
				b.WriteString(said)
				post("马上再跑一次", "", planFields(sayPlan{Run: true}, text))
				b.WriteString(`<a class="btn ghost" href="` + esc(AppPrefix+"/schedules?id="+url.QueryEscape(key)) + `">改任务说明</a>`)
				shut(http.StatusOK)
				return
			}
			open("我会把这句话记到任务里，以后每次运行都按它来。要现在就按它再跑一次吗？", "")
			b.WriteString(said)
			post("记下，马上再跑一次", "", planFields(sayPlan{Note: true, Run: true}, text))
			post("只记下，下次运行时生效", ` class="ghost"`, planFields(sayPlan{Note: true}, text))
			if !byAgent {
				agentOffer(text, "想改的是时间、推送或任务说明？让 Agent 来改")
			}
			shut(http.StatusOK)
			return
		}
		open("我打算这样改，确认后生效：", "")
		b.WriteString(said + `<ul class="plan">`)
		for _, line := range sayWords(p, row, text, onRunner) {
			b.WriteString(`<li>` + esc(line) + `</li>`)
		}
		b.WriteString(`</ul>`)
		post("确认", "", planFields(p, text))
		if !byAgent {
			agentOffer(text, "不对，让 Agent 再理解一次")
		}
		b.WriteString(`<a class="btn ghost" href="` + esc(AppPrefix+"/schedules?id="+url.QueryEscape(key)) + `">自己逐项改（高级）</a>`)
		shut(http.StatusOK)
	}

	q := r.URL.Query()
	if r.Method != http.MethodPost {
		text := clipRunes(strings.TrimSpace(q.Get("text")), taskNoteMax)
		if text == "" {
			http.Redirect(w, r, page+"?do=follow", http.StatusSeeOther)
			return
		}
		if id, _ := strconv.ParseInt(q.Get("wait"), 10, 64); id > 0 {
			// an agent is reading it
			t, err := s.Store.RunnerTask(id)
			n, _ := strconv.Atoi(q.Get("n"))
			switch {
			case err != nil || t.Principal != pid || !strings.HasPrefix(t.IdemKey, sayIdemPrefix):
				http.Redirect(w, r, page, http.StatusSeeOther)
			case t.State == store.RunnerIdle && t.Final != "":
				p, ok := sayAgentPlan(t.Final, row)
				if !ok {
					p = sayPlan{Note: true}
				}
				confirm(p, text, true)
			case t.State == store.RunnerFailed || t.State == store.RunnerCancelled || t.State == store.RunnerIdle || n >= sayWaitLooks:
				confirm(sayPlan{Note: true}, text, true)
			default:
				next := page + "?do=say&wait=" + strconv.FormatInt(id, 10) + "&n=" + strconv.Itoa(n+1) + "&text=" + url.QueryEscape(text)
				open("Agent 正在理解这句话，一般半分钟内好。这一页会自己更新。", `<meta http-equiv="refresh" content="`+strconv.Itoa(sayWaitEvery)+`;url=`+esc(next)+`">`)
				b.WriteString(`<p class="said">你说：` + esc(clipRunes(text, 200)) + `</p>`)
				shut(http.StatusOK)
			}
			return
		}
		p, _ := sayRules(text, row.Spec)
		confirm(p, text, false)
		return
	}

	if !sameOrigin(r) || viewAsOf(r.Context()) != nil {
		httpError(w, http.StatusForbidden, "cross-site request refused")
		return
	}
	r.Body = http.MaxBytesReader(w, r.Body, 64<<10)
	now := time.Now()
	text := clipRunes(strings.TrimSpace(r.FormValue("text")), taskNoteMax)
	if r.FormValue("step") == "agent" {
		id, err := s.sayAgentStart(pid, row, text, now)
		_ = s.Store.HubAudit(pid, "schedule.result_page.action", pid, map[bool]string{true: "ok", false: "failed"}[err == nil], key+" · say-agent", now)
		if err != nil {
			confirm(sayPlan{Note: true}, text, true)
			return
		}
		http.Redirect(w, r, page+"?do=say&wait="+strconv.FormatInt(id, 10)+"&text="+url.QueryEscape(text), http.StatusSeeOther)
		return
	}
	p := sayPlan{Cron: strings.Join(strings.Fields(r.FormValue("cron")), " "), Prompt: clipRunes(strings.TrimSpace(r.FormValue("prompt")), 8000),
		Note: r.FormValue("note") == "1", Run: r.FormValue("run") == "1"}
	switch r.FormValue("enabled") {
	case "1":
		on := true
		p.Enabled = &on
	case "0":
		off := false
		p.Enabled = &off
	}
	if n := r.FormValue("notify"); n == "every" || n == "change" || n == "never" {
		p.Notify = n
	}
	if p.Enabled != nil && *p.Enabled == row.Spec.Enabled {
		p.Enabled = nil
	}
	var failed error
	if p.empty() {
		failed = errors.New("nothing to do")
	} else {
		failed = s.sayApply(r, pid, row, p, text, onRunner, now)
	}
	what := []string{}
	for k, on := range map[string]bool{"when": p.Cron != "", "pause": p.Enabled != nil && !*p.Enabled, "resume": p.Enabled != nil && *p.Enabled,
		"push": p.Notify != "", "prompt": p.Prompt != "", "note": p.Note, "run": p.Run} {
		if on {
			what = append(what, k)
		}
	}
	sort.Strings(what)
	_ = s.Store.HubAudit(pid, "schedule.result_page.action", pid, map[bool]string{true: "ok", false: "failed"}[failed == nil], key+" · say:"+strings.Join(what, "+"), now)
	if failed != nil {
		open(esc(resultActionWhy(failed)), "")
		shut(http.StatusConflict)
		return
	}
	done := "改好了。"
	switch {
	case p.Run:
		done = "好了，已经开始再跑一次。一般几分钟内跑完，跑完后结果页会更新。"
	case p.Note && !p.changesTask():
		done = "记下了，下次运行时生效。"
	case p.changesTask():
		done = "改好了。结果页上的任务信息会在下次运行后更新。"
	}
	open(done, `<meta http-equiv="refresh" content="3;url=`+esc(page)+`">`)
	shut(http.StatusOK)
}
