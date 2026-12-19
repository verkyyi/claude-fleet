package api

import (
	"encoding/json"
	"regexp"
	"strings"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// Push mode (2026-12-19, task result page P1): a task's WeChat card goes every
// run, only when the result changed, or never. «Only when changed» is the
// default for monitoring, price and alert tasks, read from the prompt at
// create. On the hub's task runner the run's agent is shown the last result
// and ends its answer with a verdict line, which the hub takes off the result
// and keeps on the run (delivery.changed). No verdict — a run on a person's
// own machine, an agent that forgot — is a change: a card too many beats a
// result nobody hears about. The result page is written every run either way.

const (
	pushChanged   = "[[TOKENMAN:CHANGED]]"
	pushUnchanged = "[[TOKENMAN:UNCHANGED]]"
)

var (
	pushVerdictLine = regexp.MustCompile(`(?m)^[ \t>*_` + "`" + `]*\[\[TOKENMAN:(UN)?CHANGED\]\][ \t*_` + "`" + `]*\n?`)
	pushWatchWords  = regexp.MustCompile(`监控|监测|盯|价格|金价|股价|币价|油价|汇率|涨|跌|突破|高于|低于|到价|变化|变动|有更新|上新|库存|降价|提醒|预警|告警|报警|通知我|一旦|有没有新`)
)

// scheduleWatchesChange says whether a task's words read as watching for a
// change (monitoring, prices, alerts) — its card then defaults to on change.
func scheduleWatchesChange(prompt string) bool {
	return pushWatchWords.MatchString(prompt)
}

// pushJudgePrompt is what a run of an on-change task is told after its own
// instructions: the last result, and the verdict line it ends with.
func pushJudgePrompt(previous string) string {
	previous = strings.TrimSpace(previous)
	if previous == "" {
		previous = "（这是第一次运行，没有上一次的结果）"
	}
	return "\n\n---\n（Tokenman 推送判断，用户看不到这一段）这个任务设为「有变化才推送到微信」。上一次的结果是：\n<<<\n" +
		clipRunes(previous, 4000) + "\n>>>\n照常完成任务、写出本期完整结果。最后单独一行只写 " + pushChanged + " 或 " + pushUnchanged + "：" +
		"本期结果和上一次相比有值得告诉用户的新内容（价格或状态越过了任务里说的条件、有新消息、到了该提醒的时候）写 " + pushChanged +
		"；内容实质上没变、没有触发任务里说的条件写 " + pushUnchanged + "。任务本身就是每次都要提醒用户的（例如定时提醒做某事），或者拿不准，一律写 " + pushChanged + "。"
}

// pushVerdict takes the verdict line off a result: the result as shown, and
// whether it changed (no verdict ⇒ changed).
func pushVerdict(text string) (string, bool) {
	all := pushVerdictLine.FindAllStringSubmatch(text, -1)
	if len(all) == 0 {
		return text, true
	}
	changed := all[len(all)-1][1] == ""
	return strings.TrimRight(pushVerdictLine.ReplaceAllString(text, ""), " \t\n"), changed
}

// pushLastResult is the last succeeded result of key before run, for the judge.
func (s *Server) pushLastResult(owner, key, runID string) string {
	runs, e := s.Store.ScheduleRuns(owner, key)
	if e != nil {
		return ""
	}
	for _, r := range runs {
		if r.ID != runID && r.State == "succeeded" {
			return r.Summary
		}
	}
	return ""
}

// pushHeld says whether run's card is held back: its task pushes on change
// and the run said nothing changed.
func pushHeld(run store.ScheduleRun, notify string) bool {
	if notify != "change" {
		return false
	}
	var d struct {
		Changed *bool `json:"changed"`
	}
	_ = json.Unmarshal(run.Delivery, &d)
	return d.Changed != nil && !*d.Changed
}

// pushRecord keeps a run's verdict on its delivery record.
func (s *Server) pushRecord(run *store.ScheduleRun, changed bool) {
	d := map[string]any{}
	_ = json.Unmarshal(run.Delivery, &d)
	d["changed"] = changed
	b, _ := json.Marshal(d)
	if s.Store.ScheduleDelivery(run.Owner, run.ID, b) == nil {
		run.Delivery = b
	}
}
