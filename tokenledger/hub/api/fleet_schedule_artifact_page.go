package api

import (
	"html"
	"strconv"
	"strings"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/schedule"
)

// The result page, template v1 (2026-12-19): the four zones of a standing
// task's page — 本期成果 (this run), 任务定义 (what runs when), 上下文 (how it
// runs), 执行记录 (the runs before, from the hub's own run history: the last
// 30 days, as the hub keeps them). Every run publishes the whole page again as
// a new version, so what a reader sees is always one reviewed version, and
// older versions stay in the page's history. Credit: Tokenman only.

// scheduleHistoryBudget bounds the bodies of past runs the page carries; past
// it, a run shows its headline only (the page itself is capped at 256 KB).
const scheduleHistoryBudget = 120 << 10

// scheduleHistory is key's finished runs before run, newest first.
func (s *Server) scheduleHistory(pid, key string, run store.ScheduleRun) []store.ScheduleRun {
	runs, e := s.Store.ScheduleRuns(pid, key)
	if e != nil {
		return nil
	}
	out := runs[:0]
	for _, r := range runs {
		if r.ID != run.ID && r.State != "running" && r.Started <= run.Started {
			out = append(out, r)
		}
	}
	return out
}

var weekdayZH = []string{"日", "一", "二", "三", "四", "五", "六", "日"}

// scheduleWhen says when spec runs, in words.
func scheduleWhen(spec schedule.Spec) string {
	if spec.At != "" {
		return "每天 " + spec.At
	}
	f := strings.Fields(spec.Cron)
	if len(f) != 5 {
		return "按计划运行"
	}
	m, e1 := strconv.Atoi(f[0])
	h, e2 := strconv.Atoi(f[1])
	if e1 != nil || e2 != nil || f[3] != "*" {
		return "按计划运行（" + spec.Cron + "）"
	}
	at := strconv.Itoa(h) + ":" + strconv.Itoa(100 + m)[1:]
	if h < 10 {
		at = "0" + at
	}
	switch {
	case f[2] == "*" && f[4] == "*":
		return "每天 " + at
	case f[2] == "*" && f[4] == "1-5":
		return "工作日 " + at
	case f[2] == "*":
		days := []string{}
		for _, d := range strings.Split(f[4], ",") {
			n, e := strconv.Atoi(d)
			if e != nil || n < 0 || n > 7 {
				return "按计划运行（" + spec.Cron + "）"
			}
			days = append(days, weekdayZH[n])
		}
		return "每周" + strings.Join(days, "、") + " " + at
	case f[4] == "*":
		return "每月 " + strings.ReplaceAll(f[2], ",", "、") + " 日 " + at
	}
	return "按计划运行（" + spec.Cron + "）"
}

func scheduleAgentWords(spec schedule.Spec) string {
	agent := "Claude"
	if spec.Agent == "codex" {
		agent = "Codex"
	}
	if spec.Engine == "light" {
		return agent + " · 联网搜索与整理"
	}
	return agent + " · 完整环境（可运行代码）"
}

func scheduleArtifactHTML(spec schedule.Spec, run store.ScheduleRun, history []store.ScheduleRun, now time.Time) string {
	loc, err := time.LoadLocation(spec.Timezone)
	if err != nil || spec.Timezone == "" {
		loc = chinaTZ
	}
	stamp := func(r store.ScheduleRun) string {
		at := time.Unix(r.Ended, 0)
		if r.Ended == 0 {
			at = time.Unix(r.Started, 0)
		}
		if r.Ended == 0 && r.Started == 0 {
			at = now
		}
		return at.In(loc).Format("01-02 15:04")
	}
	next := ""
	if spec.Enabled && spec.Cron+spec.At != "" {
		if t, e := schedule.Preview(spec, now); e == nil && !t.IsZero() {
			next = t.In(loc).Format("01-02 15:04")
		}
	}
	meta := "本期 · " + stamp(run)
	if next != "" {
		meta += "　下次 · " + next
	}
	esc := html.EscapeString
	var b strings.Builder
	b.WriteString(`<!doctype html><html lang="zh"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>`)
	b.WriteString(esc(spec.Name))
	b.WriteString(`</title><style>
*{box-sizing:border-box}
body{margin:0;background:#f6f7f9;color:#1f2329;font:16px/1.75 -apple-system,BlinkMacSystemFont,"PingFang SC","Helvetica Neue",sans-serif;overflow-x:hidden}
main{max-width:46rem;margin:0 auto;padding:20px 14px 40px}
header{padding:6px 4px 14px}
header h1{font-size:22px;line-height:1.35;margin:0 0 6px;overflow-wrap:anywhere}
.meta{color:#646a73;font-size:13px}
section{background:#fff;border-radius:12px;padding:14px 16px;margin:0 0 14px;box-shadow:0 1px 2px rgba(0,0,0,.04);min-width:0}
.zt{font-size:13px;font-weight:600;color:#8f959e;letter-spacing:.05em;margin:0 0 8px}
.doc{overflow-wrap:anywhere;min-width:0}
.doc h2{font-size:18px;margin:16px 0 8px}.doc h3{font-size:16px;margin:14px 0 6px}
.doc>:first-child{margin-top:0}
.doc ul,.doc ol{padding-left:1.3em}.doc li{margin:4px 0}
.doc code{background:#f2f3f5;border-radius:4px;padding:1px 4px;font-size:14px}
.doc pre{background:#f2f3f5;border-radius:8px;padding:10px;overflow-x:auto;font-size:13px;max-width:100%}
.doc table{border-collapse:collapse;display:block;overflow-x:auto;max-width:100%;font-size:14px;margin:10px 0}
.doc th,.doc td{border:1px solid #e5e6eb;padding:6px 8px;text-align:left;white-space:nowrap}
.doc a{color:#1f6feb}
dl{margin:0;display:grid;grid-template-columns:5.5em 1fr;gap:6px 10px;font-size:15px}
dt{color:#8f959e}dd{margin:0;min-width:0;overflow-wrap:anywhere}
details.prompt{margin-top:10px;font-size:15px}
details.prompt summary{color:#1f6feb;cursor:pointer}
.ptext{white-space:pre-wrap;overflow-wrap:anywhere;background:#f6f7f9;border-radius:8px;padding:10px;margin-top:8px;font-size:14px}
.runs{list-style:none;margin:0;padding:0}
.runs li{border-top:1px solid #f0f1f3;padding:8px 0}.runs li:first-child{border-top:0;padding-top:0}
.runs summary{cursor:pointer;display:flex;gap:8px;align-items:baseline;min-width:0}
.runs time{color:#8f959e;font-size:13px;flex:none}
.st{font-size:12px;border-radius:4px;padding:0 5px;flex:none}.ok{background:#e8f7ee;color:#1a7f37}.bad{background:#fdecec;color:#c62828}
.hl{overflow:hidden;text-overflow:ellipsis;white-space:nowrap;min-width:0;font-size:15px}
.runs .doc{margin-top:8px;font-size:15px}
.empty{color:#8f959e;font-size:14px;margin:0}
footer{color:#8f959e;font-size:12px;text-align:center;margin-top:24px}
</style></head><body><main><header><h1>`)
	b.WriteString(esc(spec.Name))
	b.WriteString(`</h1><div class="meta">`)
	b.WriteString(esc(meta))
	b.WriteString(`</div></header>`)

	b.WriteString(`<section id="now"><h2 class="zt">本期成果</h2><div class="doc">`)
	b.WriteString(renderLightMarkdown(run.Summary))
	b.WriteString(`</div></section>`)

	state := "运行中"
	if !spec.Enabled {
		state = "已暂停"
	}
	b.WriteString(`<section id="task"><h2 class="zt">任务定义</h2><dl><dt>运行时间</dt><dd>`)
	b.WriteString(esc(scheduleWhen(spec)))
	b.WriteString(`</dd><dt>下次运行</dt><dd>`)
	if next != "" {
		b.WriteString(esc(next))
	} else {
		b.WriteString("—")
	}
	b.WriteString(`</dd><dt>状态</dt><dd>`)
	b.WriteString(state)
	b.WriteString(`</dd></dl><details class="prompt"><summary>任务指令</summary><div class="ptext">`)
	b.WriteString(esc(spec.Prompt))
	b.WriteString(`</div></details></section>`)

	push := "每次运行后推送到微信"
	if !spec.Delivery.WeChat {
		push = "不推送，结果只在这一页"
	}
	b.WriteString(`<section id="context"><h2 class="zt">上下文</h2><dl><dt>执行</dt><dd>`)
	b.WriteString(esc(scheduleAgentWords(spec)))
	b.WriteString(`</dd><dt>推送</dt><dd>`)
	b.WriteString(push)
	b.WriteString(`</dd><dt>时区</dt><dd>`)
	b.WriteString(esc(loc.String()))
	b.WriteString(`</dd><dt>记录保留</dt><dd>近 30 天</dd></dl></section>`)

	b.WriteString(`<section id="log"><h2 class="zt">执行记录</h2>`)
	if len(history) == 0 {
		b.WriteString(`<p class="empty">这是第一次运行。之后每次的结果都会记在这里。</p>`)
	} else {
		b.WriteString(`<ol class="runs">`)
		used := 0
		for _, r := range history {
			ok := r.State == "succeeded"
			line, cls, word := scheduleHeadline(r.Summary), "ok", "完成"
			if !ok {
				line, cls, word = "这次没有跑完", "bad", "未完成"
			} else if line == "" {
				line = "（没有内容）"
			}
			b.WriteString(`<li><details><summary><time>`)
			b.WriteString(esc(stamp(r)))
			b.WriteString(`</time><span class="st `)
			b.WriteString(cls)
			b.WriteString(`">`)
			b.WriteString(word)
			b.WriteString(`</span><span class="hl">`)
			b.WriteString(esc(clipRunes(line, 80)))
			b.WriteString(`</span></summary>`)
			if ok && used < scheduleHistoryBudget {
				body := renderLightMarkdown(r.Summary)
				used += len(body)
				b.WriteString(`<div class="doc">`)
				b.WriteString(body)
				b.WriteString(`</div>`)
			}
			b.WriteString(`</details></li>`)
		}
		b.WriteString(`</ol>`)
	}
	b.WriteString(`</section><footer>Tokenman</footer></main></body></html>`)
	return b.String()
}
