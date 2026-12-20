package api

import (
	"context"
	"encoding/json"
	"errors"
	"html"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// A result page's actions (2026-12-19). The page is a static private page in
// the person's own space, so what it can do is link back here:
// /app/r/<task>?do=follow|run|pause|resume|edit|all. This side knows who is
// asking (the same sign-in the page was opened with), shows one small form,
// and does the thing on its POST — same origin only. «follow» is the one the
// page leads with: a sentence in the person's own words, kept on the task's
// state (fleet_schedule_state.go), and a run at once that reads it; when that
// run ends the page is written again and the card goes as for any run.

const resultFollowCSS = `*{box-sizing:border-box}body{margin:0;background:#fff;color:#1f2329;font:16px/1.7 -apple-system,BlinkMacSystemFont,"PingFang SC","Helvetica Neue",sans-serif}
main{max-width:34rem;margin:0 auto;padding:22px 18px 40px}h1{font-size:20px;line-height:1.35;margin:0 0 4px;overflow-wrap:anywhere}
.sub{color:#646a73;font-size:14px;margin:0 0 16px}textarea{width:100%;min-height:7.5em;font:inherit;border:1px solid #dcdfe4;border-radius:12px;padding:10px 12px;resize:vertical}
button,.btn{display:block;width:100%;font:inherit;font-weight:600;text-align:center;border:0;border-radius:12px;padding:12px;margin-top:12px;background:#1f2329;color:#fff;text-decoration:none}
.btn.ghost,button.ghost{background:#f2f3f5;color:#1f2329;font-weight:400}.notes{list-style:none;margin:18px 0 0;padding:0;font-size:14px;color:#51565d}
.notes li{padding:3px 0;overflow-wrap:anywhere}.notes time{color:#8f959e;margin-right:8px}.lab{color:#8f959e;font-size:13px;margin:22px 0 4px}
footer{color:#c0c4cc;font-size:12px;text-align:center;margin-top:36px}`

// serveResultAction is one action of key's result page, for its owner pid.
func (s *Server) serveResultAction(w http.ResponseWriter, r *http.Request, pid, key, do string) {
	page := resultPagePrefix + url.PathEscape(key)
	task := AppPrefix + "/schedules?id=" + url.QueryEscape(key)
	row, err := s.Store.Schedule(pid, key)
	switch {
	case do == "all" || err != nil || row.Spec.Deleted:
		http.Redirect(w, r, AppPrefix+"/schedules", http.StatusSeeOther)
		return
	case do == "say" && s.resultSayOn(pid):
		s.serveResultSay(w, r, pid, row)
		return
	case do == "say":
		http.Redirect(w, r, page+"?do=follow", http.StatusSeeOther)
		return
	case do == "edit":
		http.Redirect(w, r, task, http.StatusSeeOther)
		return
	case do != "follow" && do != "run" && do != "pause" && do != "resume":
		http.Redirect(w, r, page, http.StatusSeeOther)
		return
	}
	w.Header().Set("Cache-Control", "no-store")
	onRunner := row.Endpoint == taskRunnerEndpoint && row.Spec.Profile == ""
	esc := html.EscapeString
	var b strings.Builder
	open := func(sub string) {
		b.WriteString(`<!doctype html><html lang="zh"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><meta name="robots" content="noindex"><title>`)
		b.WriteString(esc(row.Spec.Name))
		b.WriteString(`</title><style>` + resultFollowCSS + `</style></head><body><main><h1>`)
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
	form := func(label string) {
		b.WriteString(`<form method="post" action="` + esc(page+"?do="+do) + `">`)
		if do == "follow" && onRunner {
			b.WriteString(`<textarea name="text" maxlength="` + strconv.Itoa(taskNoteMax) + `" required autofocus placeholder="例如：以后只看 A 股，不要港股；每条控制在三句以内"></textarea>`)
		}
		b.WriteString(`<button type="submit">` + label + `</button></form>`)
	}
	if r.Method != http.MethodPost {
		switch do {
		case "follow":
			if !onRunner {
				// a run on the person's own machine is put together there: the
				// sentence would not reach it
				open("这个任务在你自己的电脑上运行，补充的话带不过去。可以马上再跑一次，或者去改任务说明。")
				do = "run"
				form("马上再跑一次")
				b.WriteString(`<a class="btn ghost" href="` + esc(task) + `">改任务说明</a>`)
				break
			}
			open("补充一句话：Tokenman 会一直记着，并马上按它再跑一次。跑完后结果页会更新。")
			form("提交，再跑一次")
			if st := s.scheduleState(pid, key); len(st.Notes) > 0 {
				b.WriteString(`<p class="lab">你补充过的话</p><ul class="notes">`)
				for i := len(st.Notes) - 1; i >= 0; i-- {
					b.WriteString(`<li><time>` + esc(time.Unix(st.Notes[i].At, 0).In(scheduleLoc(row.Spec.Timezone)).Format("01-02 15:04")) + `</time>` + esc(st.Notes[i].Text) + `</li>`)
				}
				b.WriteString(`</ul>`)
			}
		case "run":
			open("现在就按任务说明再跑一次。跑完后结果页会更新。")
			form("马上跑一次")
		case "pause":
			open("暂停后不再按时运行，结果页和往期都会留着；随时可以恢复。")
			form("暂停这个任务")
		case "resume":
			open("恢复后按原来的时间继续运行（" + esc(scheduleWhen(row.Spec)) + "）。")
			form("恢复运行")
		}
		shut(http.StatusOK)
		return
	}
	if !sameOrigin(r) || viewAsOf(r.Context()) != nil {
		httpError(w, http.StatusForbidden, "cross-site request refused")
		return
	}
	r.Body = http.MaxBytesReader(w, r.Body, 16<<10)
	now := time.Now()
	var failed error
	switch do {
	case "pause", "resume":
		if want := do == "resume"; row.Spec.Enabled != want {
			expected := row.Spec.Revision
			row.Spec.Enabled, row.Spec.Revision = want, expected+1
			raw, _ := json.Marshal(map[string]any{"result_page": do, "id": key, "revision": expected})
			saved, e := s.Store.SaveScheduleWithin(s.scheduleLimitsFor(pid), pid, "result-page-"+do+"-"+key+"-"+strconv.FormatInt(expected, 10), string(raw), row, expected, now)
			if failed = e; e == nil && saved.SyncState == "pending" {
				s.installSchedule(r.Context(), saved)
			}
		}
	default:
		text := strings.TrimSpace(r.FormValue("text"))
		if do == "follow" && onRunner && text != "" && !s.scheduleNoteAdd(pid, key, text, now) {
			failed = errors.New("note not kept")
			break
		}
		// one run a minute from the page: a second tap is the same run
		failed = s.scheduleRunNow(r.Context(), row, "result-page-"+key+"-"+strconv.FormatInt(now.Unix()/60, 10), now)
	}
	_ = s.Store.HubAudit(pid, "schedule.result_page.action", pid, map[bool]string{true: "ok", false: "failed"}[failed == nil], key+" · "+do, now)
	if failed != nil {
		open(esc(resultActionWhy(failed)))
		shut(http.StatusConflict)
		return
	}
	switch do {
	case "pause":
		open("已暂停。")
	case "resume":
		open("已恢复，按原来的时间继续运行。")
	case "follow":
		open("记下了，已经开始按它再跑一次。一般几分钟内跑完，跑完后结果页会更新。")
	default:
		open("已经开始运行。一般几分钟内跑完，跑完后结果页会更新。")
	}
	// done: back to the result by itself (one tap fewer)
	b.WriteString(`<meta http-equiv="refresh" content="3;url=` + esc(page) + `">`)
	if do == "pause" || do == "resume" {
		s.scheduleRepage(pid, key, do, now)
	}
	shut(http.StatusOK)
}

// scheduleRunNow starts a run of row now (as the schedule's own run-now does):
// on the task runner the hub starts it, elsewhere the machine holding it is told.
func (s *Server) scheduleRunNow(ctx context.Context, row store.Schedule, idem string, now time.Time) error {
	if row.Endpoint != "" && row.Endpoint != taskRunnerEndpoint && !s.scheduleOnline(ctx, row.Endpoint) {
		return errScheduleOffline
	}
	if row.Spec.Deleted || row.SyncState != "synced" {
		return errScheduleNotReady
	}
	run := "manual-" + scheduleHash(row.Owner, idem)
	if row.Endpoint == taskRunnerEndpoint {
		_, e := s.runnerScheduleRunNow(row, run, now)
		return e
	}
	if e := s.Store.ScheduleManual(row.Owner, row.Spec.ID, run, now); e != nil {
		return e
	}
	_, e := s.scheduleSend(ctx, row, "run-now", run)
	return e
}

var (
	errScheduleOffline  = errors.New("the machine that holds this schedule is offline")
	errScheduleNotReady = errors.New("schedule is not ready")
)

// resultActionWhy says, to the person, why an action did not happen.
func resultActionWhy(e error) string {
	var f *FleetFault
	switch {
	case errors.As(e, &f) && f.Code == "BUDGET" && f.Message != "":
		return f.Message
	case errors.Is(e, store.ErrScheduleLimit):
		switch store.ScheduleLimitReason(e) {
		case store.ScheduleLimitRunning:
			return "现在没法完成：这个任务正在运行。等它跑完再试。"
		case store.ScheduleLimitParallel:
			return "现在没法完成：同时运行的任务已经到了上限。稍后再试。"
		case store.ScheduleLimitDaily:
			return "现在没法完成：今天的启动次数已经用完。明天再试。"
		}
		return "现在没法完成：这个任务正在运行，或者已经到了今天的上限。稍后再试。"
	case errors.Is(e, errScheduleOffline):
		return "现在没法开始：运行这个任务的电脑不在线。它上线后再试。"
	case errors.Is(e, errScheduleNotReady):
		return "这个任务还没准备好，稍后再试。"
	}
	return "这次没有成功，稍后再试。"
}
