package api

import (
	"encoding/json"
	"html"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/schedule"
)

// The result page, template v2 (2026-12-19, the founder's direction): the page
// is this run's result and little else. One line of small type says when; the
// body is the result; everything about the task — the runs before, when it
// runs, how its card goes, pause, run again, add a word, edit — sits in a
// bottom bar and the sheet it opens. A run that found nothing new shows what
// it last found and when. The actions are links back to the hub
// (/app/r/<task>?do=…): the page itself is a static private page. Every run
// publishes the whole page again as a new version, so what a reader sees is
// always one reviewed version — and the page carries the task's state across
// runs in its head (fleet_schedule_state.go). Credit: Tokenman only.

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

func clockWords(h, m int) string {
	return strconv.Itoa(100 + h)[1:] + ":" + strconv.Itoa(100 + m)[1:]
}

// scheduleWhen says when spec runs, in words — never the cron itself.
func scheduleWhen(spec schedule.Spec) string {
	const plain = "按计划运行"
	if spec.At != "" {
		return "每天 " + spec.At
	}
	f := strings.Fields(spec.Cron)
	if len(f) != 5 || f[3] != "*" {
		return plain
	}
	days := ""
	switch {
	case f[2] == "*" && f[4] == "*":
		days = "每天"
	case f[2] == "*" && f[4] == "1-5":
		days = "工作日"
	case f[2] == "*":
		names := []string{}
		for _, d := range strings.Split(f[4], ",") {
			n, e := strconv.Atoi(d)
			if e != nil || n < 0 || n > 7 {
				return plain
			}
			names = append(names, weekdayZH[n])
		}
		days = "每周" + strings.Join(names, "、")
	case f[4] == "*":
		for _, d := range strings.Split(f[2], ",") {
			if n, e := strconv.Atoi(d); e != nil || n < 1 || n > 31 {
				return plain
			}
		}
		days = "每月 " + strings.ReplaceAll(f[2], ",", "、") + " 日"
	default:
		return plain
	}
	if n, ok := cronStep(f[0], 30); ok && f[1] == "*" {
		return days + "每 " + strconv.Itoa(n) + " 分钟"
	}
	m, e := strconv.Atoi(f[0])
	if e != nil || m < 0 || m > 59 {
		return plain
	}
	if f[1] == "*" {
		return days + "每小时"
	}
	if n, ok := cronStep(f[1], 12); ok {
		return days + "每 " + strconv.Itoa(n) + " 小时"
	}
	// 9-21/3 · 9-21: a window of the day
	if span, step, ok := strings.Cut(f[1], "/"); strings.Contains(span, "-") {
		lo, hi, _ := strings.Cut(span, "-")
		a, e1 := strconv.Atoi(lo)
		z, e2 := strconv.Atoi(hi)
		n := 1
		if ok {
			n, e = strconv.Atoi(step)
		}
		if e1 != nil || e2 != nil || e != nil || a < 0 || z > 23 || a >= z || n < 1 {
			return plain
		}
		z -= (z - a) % n
		every := "每小时"
		if n > 1 {
			every = "每 " + strconv.Itoa(n) + " 小时"
		}
		return days + " " + clockWords(a, m) + "–" + clockWords(z, m) + " " + every
	}
	at := []string{}
	for _, h := range strings.Split(f[1], ",") {
		n, e := strconv.Atoi(h)
		if e != nil || n < 0 || n > 23 || len(at) == 6 {
			return plain
		}
		at = append(at, clockWords(n, m))
	}
	return days + " " + strings.Join(at, "、")
}

// cronStep reads */n (2 ≤ n ≤ max).
func cronStep(field string, max int) (int, bool) {
	if !strings.HasPrefix(field, "*/") {
		return 0, false
	}
	n, e := strconv.Atoi(field[2:])
	return n, e == nil && n >= 2 && n <= max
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

// runNote is what a run's delivery record says about its result: the one line
// its agent gave for the card, and whether it found anything new.
type runNote struct {
	Brief   string `json:"brief"`
	Changed *bool  `json:"changed"`
}

var runQuietWords = []string{"无变化", "没有变化", "暂无变化", "无新增", "没有新增", "暂无更新", "没有更新", "无更新", "建立基线"}

func runNoteOf(r store.ScheduleRun) runNote {
	var n runNote
	_ = json.Unmarshal(r.Delivery, &n)
	return n
}

// runQuiet says whether a run found nothing new: its own verdict, or — with no
// verdict — a result of a few words saying so.
func runQuiet(r store.ScheduleRun) bool {
	if n := runNoteOf(r); n.Changed != nil {
		return !*n.Changed
	}
	text := strings.TrimSpace(r.Summary)
	if utf8.RuneCountInString(text) > 40 {
		return false
	}
	for _, w := range runQuietWords {
		if strings.Contains(text, w) {
			return true
		}
	}
	return false
}

// scheduleRunLine is a run in one line: its agent's own, else its first line.
func scheduleRunLine(r store.ScheduleRun) string {
	if r.State != "succeeded" {
		return "这次没有跑完"
	}
	line := strings.TrimSpace(runNoteOf(r).Brief)
	if line == "" {
		line = scheduleHeadline(r.Summary)
	}
	if line == "" {
		line = "本期无变化" // (a silent run: fleet_schedule_push.go runSilent)
	}
	return clipRunes(line, 80)
}

const scheduleArtifactCSS = `
*{box-sizing:border-box}
html,body{height:100%}
body{margin:0;background:#fff;color:#1f2329;font:16px/1.75 -apple-system,BlinkMacSystemFont,"PingFang SC","Helvetica Neue",sans-serif;overflow:hidden;overflow-x:hidden;display:flex;flex-direction:column}
main{flex:1;min-height:0;overflow-y:auto;-webkit-overflow-scrolling:touch;padding:18px 18px 28px}
.in{max-width:44rem;margin:0 auto;min-width:0}
h1{font-size:21px;line-height:1.35;margin:0 0 2px;overflow-wrap:anywhere}
.meta{color:#8f959e;font-size:13px;margin:0 0 14px;display:flex;gap:8px;align-items:center;flex-wrap:wrap}
.meta button{border:0;background:#eef3ff;color:#1f6feb;border-radius:999px;font-size:12px;padding:2px 10px}
.doc{overflow-wrap:anywhere;min-width:0}
.doc h2{font-size:18px;margin:18px 0 8px}.doc h3{font-size:16px;margin:14px 0 6px}
.doc>:first-child{margin-top:0}
.doc ul,.doc ol{padding-left:1.3em}.doc li{margin:4px 0}
.doc code{background:#f2f3f5;border-radius:4px;padding:1px 4px;font-size:14px}
.doc pre{background:#f2f3f5;border-radius:8px;padding:10px;overflow-x:auto;font-size:13px;max-width:100%}
.doc table{border-collapse:collapse;display:block;overflow-x:auto;max-width:100%;font-size:14px;margin:10px 0}
.doc th,.doc td{border:1px solid #e5e6eb;padding:6px 8px;text-align:left;white-space:nowrap}
.doc a{color:#1f6feb}
.lead{font-size:19px;font-weight:600;line-height:1.45;margin:0 0 14px;padding:10px 12px;background:#f5f8ff;border-left:3px solid #1f6feb;border-radius:0 8px 8px 0;overflow-wrap:anywhere}
.doc .up{color:#cf1322;font-weight:600}.doc .dn{color:#237804;font-weight:600}
.doc .ask{display:inline-block;background:#fff7e6;color:#ad4e00;border-radius:6px;padding:2px 10px}
.quiet{background:#f6f7f9;border-radius:10px;padding:10px 12px;margin:0 0 16px;font-size:15px}
.quiet b{display:block;font-weight:600}
.quiet .doc{font-size:14px;color:#51565d;margin-top:4px}
.lab{color:#8f959e;font-size:13px;margin:0 0 8px}
footer{color:#c0c4cc;font-size:12px;text-align:center;margin-top:32px}
.bar{flex:none;display:flex;gap:8px;align-items:center;padding:8px 12px calc(8px + env(safe-area-inset-bottom));border-top:1px solid #f0f1f3;background:#fff}
.bar a,.bar button{font:inherit;font-size:14px;border:0;border-radius:999px;padding:7px 14px;background:#f2f3f5;color:#1f2329;text-decoration:none;white-space:nowrap}
.bar .go{flex:1;min-width:0;text-align:left;color:#8f959e;overflow:hidden;text-overflow:ellipsis}
.sheet{position:fixed;inset:0;z-index:9;background:rgba(0,0,0,.35);display:flex;align-items:flex-end}
.sheet[hidden]{display:none}
.card{background:#fff;width:100%;max-height:82%;overflow-y:auto;border-radius:16px 16px 0 0;padding:14px 16px calc(18px + env(safe-area-inset-bottom));max-width:44rem;margin:0 auto}
.card h2{font-size:13px;font-weight:600;color:#8f959e;margin:14px 0 6px}
.card h2:first-child{margin-top:0}
.runs{list-style:none;margin:0;padding:0}
.runs button{display:flex;gap:10px;align-items:baseline;width:100%;border:0;background:none;font:inherit;font-size:15px;text-align:left;padding:8px 0;border-top:1px solid #f4f5f6;color:inherit;min-width:0}
.runs li:first-child button{border-top:0}
.runs time{color:#8f959e;font-size:13px;flex:none;width:5.6em}
.runs span{overflow:hidden;text-overflow:ellipsis;white-space:nowrap;min-width:0}
.runs .on span{font-weight:600}.runs .off{color:#b0b4bb}
dl{margin:0;display:grid;grid-template-columns:5em 1fr;gap:4px 10px;font-size:15px}
dt{color:#8f959e}dd{margin:0;min-width:0;overflow-wrap:anywhere}
.notes{list-style:none;margin:0;padding:0;font-size:15px}.notes li{padding:3px 0;overflow-wrap:anywhere}.notes time{color:#8f959e;font-size:13px;margin-right:8px}
.acts{display:flex;flex-wrap:wrap;gap:8px;margin-top:4px}
.acts a{font-size:14px;border-radius:999px;padding:7px 14px;background:#f2f3f5;color:#1f2329;text-decoration:none}
.acts a.pri{background:#1f2329;color:#fff}
`

// scheduleArtifactJS turns the sheet and the runs before: a page without it
// still reads — the latest result is plain HTML.
const scheduleArtifactJS = `(function(){var d=document,$=function(s){return d.querySelector(s)},sheet=$('#sheet'),when=$('#when'),back=$('#back'),main=$('main');
function show(i){d.querySelectorAll('.view').forEach(function(v){v.hidden=v.id!=='v'+i});d.querySelectorAll('.runs li').forEach(function(l){l.className=l.getAttribute('data-i')===String(i)?'on':(l.className==='off'?'off':'')});
var v=$('#v'+i);when.textContent=v.getAttribute('data-when');back.hidden=i===0;sheet.hidden=true;main.scrollTop=0}
d.addEventListener('click',function(e){var t=e.target.closest('[data-i],[data-sheet],#back');if(!t){if(e.target===sheet)sheet.hidden=true;return}
if(t.id==='back')show(0);else if(t.hasAttribute('data-sheet')){sheet.hidden=false;var a=$('#'+t.getAttribute('data-sheet'));if(a)a.scrollIntoView()}
else show(+t.getAttribute('data-i'))})})();`

// scheduleArtifactHTML is the task's page as of run. base is the hub's own
// address, where the page's actions go.
func scheduleArtifactHTML(spec schedule.Spec, run store.ScheduleRun, history []store.ScheduleRun, base string, now time.Time) string {
	loc := scheduleLoc(spec.Timezone)
	st, _ := runStateOf(run)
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
	esc := html.EscapeString
	act := func(do string) string {
		u := base + resultPagePrefix + spec.ID
		if do != "" {
			u += "?do=" + do
		}
		return esc(u)
	}
	var b strings.Builder
	b.WriteString(`<!doctype html><html lang="zh"><head><meta charset="utf-8"><script type="application/json" id="` + taskStateID + `">`)
	b.WriteString(taskStateJSON(spec.ID, st, append([]store.ScheduleRun{run}, history...)))
	b.WriteString(`</script><meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover"><title>`)
	b.WriteString(esc(spec.Name))
	b.WriteString(`</title><style>`)
	b.WriteString(scheduleArtifactCSS)
	b.WriteString(`</style></head><body><main><div class="in"><h1>`)
	b.WriteString(esc(spec.Name))
	b.WriteString(`</h1><div class="meta"><span id="when">`)
	b.WriteString(esc(stamp(run)))
	b.WriteString(` 更新</span><button id="back" type="button" hidden>回到最新</button></div>`)

	// this run: the result — or, when it found nothing new, what it last found
	b.WriteString(`<article class="view" id="v0" data-when="`)
	b.WriteString(esc(stamp(run)))
	b.WriteString(` 更新">`)
	if runQuiet(run) {
		b.WriteString(`<div class="quiet"><b>`)
		b.WriteString(esc(stamp(run)))
		b.WriteString(` 检查过，没有新变化</b>`)
		if body := strings.TrimSpace(run.Summary); utf8.RuneCountInString(body) > 12 {
			b.WriteString(`<div class="doc">`)
			b.WriteString(renderLightMarkdown(body))
			b.WriteString(`</div>`)
		}
		b.WriteString(`</div>`)
		last := -1
		for i, r := range history {
			if r.State == "succeeded" && !runQuiet(r) && strings.TrimSpace(r.Summary) != "" {
				last = i
				break
			}
		}
		if last >= 0 {
			b.WriteString(`<p class="lab">上次变化 · `)
			b.WriteString(esc(stamp(history[last])))
			b.WriteString(`</p><div class="doc">`)
			b.WriteString(renderLightMarkdown(history[last].Summary))
			b.WriteString(`</div>`)
		} else {
			b.WriteString(`<p class="lab">在盯的事</p><div class="doc"><p>`)
			b.WriteString(esc(clipRunes(strings.Join(strings.Fields(spec.Prompt), " "), 200)))
			b.WriteString(`</p><p>还没有发现过变化；一有变化，这一页就会更新。</p></div>`)
		}
	} else {
		// the run's own one line (the card's) leads the page: the reader who
		// tapped the card meets what the card said, then the rest
		if lead := strings.TrimSpace(runNoteOf(run).Brief); lead != "" && utf8.RuneCountInString(strings.TrimSpace(run.Summary)) > 60 {
			b.WriteString(`<p class="lead">`)
			b.WriteString(esc(clipRunes(lead, 80)))
			b.WriteString(`</p>`)
		}
		b.WriteString(`<div class="doc">`)
		b.WriteString(renderLightMarkdown(run.Summary))
		b.WriteString(`</div>`)
	}
	b.WriteString(`</article>`)

	// the runs before: each its own view, turned from the sheet
	var list strings.Builder
	list.WriteString(`<li data-i="0" class="on"><button type="button"><time>`)
	list.WriteString(esc(stamp(run)))
	list.WriteString(`</time><span>`)
	list.WriteString(esc(scheduleRunLine(run)))
	list.WriteString(`</span></button></li>`)
	used := len(run.Summary)
	for i, r := range history {
		body := ""
		if r.State == "succeeded" && used < scheduleHistoryBudget {
			body = renderLightMarkdown(r.Summary)
			used += len(body)
		}
		if body == "" {
			list.WriteString(`<li class="off"><button type="button" disabled><time>`)
		} else {
			n := strconv.Itoa(i + 1)
			b.WriteString(`<article class="view" id="v` + n + `" data-when="往期 · `)
			b.WriteString(esc(stamp(r)))
			b.WriteString(`" hidden><div class="doc">`)
			b.WriteString(body)
			b.WriteString(`</div></article>`)
			list.WriteString(`<li data-i="` + n + `"><button type="button"><time>`)
		}
		list.WriteString(esc(stamp(r)))
		list.WriteString(`</time><span>`)
		list.WriteString(esc(scheduleRunLine(r)))
		list.WriteString(`</span></button></li>`)
	}
	b.WriteString(`<footer>Tokenman</footer></div></main>`)

	b.WriteString(`<nav class="bar"><a class="go" href="`)
	b.WriteString(act("follow"))
	b.WriteString(`">补充一句，再跑一次…</a><button type="button" data-sheet="runs">往期</button><button type="button" data-sheet="task" aria-label="任务">⋯</button></nav>`)

	state, toggle, toggleDo := "运行中", "暂停", "pause"
	if !spec.Enabled {
		state, toggle, toggleDo = "已暂停", "恢复运行", "resume"
	}
	push := "每次运行后推送到微信"
	switch {
	case !spec.Delivery.WeChat:
		push = "不推送，结果只在这一页"
	case spec.Notify == "change":
		push = "有变化才推送到微信"
	}
	b.WriteString(`<div class="sheet" id="sheet" hidden><div class="card"><h2 id="runs">往期</h2>`)
	if len(history) == 0 {
		b.WriteString(`<p class="lab">这是第一次运行。之后每次的结果都能在这里翻到。</p>`)
	} else {
		b.WriteString(`<ol class="runs">`)
		b.WriteString(list.String())
		b.WriteString(`</ol>`)
	}
	b.WriteString(`<h2 id="task">这个任务</h2><dl><dt>运行时间</dt><dd>`)
	b.WriteString(esc(scheduleWhen(spec)))
	b.WriteString(`</dd><dt>下次运行</dt><dd>`)
	if next != "" {
		b.WriteString(esc(next))
	} else {
		b.WriteString("—")
	}
	b.WriteString(`</dd><dt>推送</dt><dd>`)
	b.WriteString(push)
	b.WriteString(`</dd><dt>状态</dt><dd>`)
	b.WriteString(state)
	b.WriteString(`</dd><dt>执行</dt><dd>`)
	b.WriteString(esc(scheduleAgentWords(spec)))
	b.WriteString(`</dd></dl>`)
	if len(st.Notes) > 0 {
		b.WriteString(`<h2>你补充过的话</h2><ul class="notes">`)
		for i := len(st.Notes) - 1; i >= 0; i-- {
			b.WriteString(`<li><time>`)
			b.WriteString(esc(time.Unix(st.Notes[i].At, 0).In(loc).Format("01-02 15:04")))
			b.WriteString(`</time>`)
			b.WriteString(esc(st.Notes[i].Text))
			b.WriteString(`</li>`)
		}
		b.WriteString(`</ul>`)
	}
	b.WriteString(`<h2>操作</h2><div class="acts"><a class="pri" href="`)
	b.WriteString(act("follow"))
	b.WriteString(`">补充一句，再跑一次</a><a href="`)
	b.WriteString(act("run"))
	b.WriteString(`">马上跑一次</a><a href="`)
	b.WriteString(act(toggleDo))
	b.WriteString(`">`)
	b.WriteString(toggle)
	b.WriteString(`</a><a href="`)
	b.WriteString(act("edit"))
	b.WriteString(`">改任务</a><a href="`)
	b.WriteString(act("all"))
	b.WriteString(`">全部任务</a></div></div></div><script>`)
	b.WriteString(scheduleArtifactJS)
	b.WriteString(`</script></body></html>`)
	return b.String()
}
