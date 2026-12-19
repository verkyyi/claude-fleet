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
// and says in its closing block (fleet_schedule_state.go) whether it changed —
// a verdict line alone is read too — which the hub takes off the result and
// keeps on the run (delivery.changed). No verdict — a run on a person's
// own machine, an agent that forgot — is a change: a card too many beats a
// result nobody hears about. The result page is written every run either way.

var (
	pushVerdictLine = regexp.MustCompile(`(?m)^[ \t>*_` + "`" + `]*\[\[TOKENMAN:(UN)?CHANGED\]\][ \t*_` + "`" + `]*\n?`)
	pushWatchWords  = regexp.MustCompile(`监控|监测|盯|价格|金价|股价|币价|油价|汇率|涨|跌|突破|高于|低于|到价|变化|变动|有更新|上新|库存|降价|提醒|预警|告警|报警|通知我|一旦|有没有新`)
)

// scheduleWatchesChange says whether a task's words read as watching for a
// change (monitoring, prices, alerts) — its card then defaults to on change.
func scheduleWatchesChange(prompt string) bool {
	return pushWatchWords.MatchString(prompt)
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

// A silent run (2026-12-19): a watch whose condition did not trip often ends
// with nothing at all — its own words ask for that («未触发就输出空字符串») — or
// with only the line its closing note asks for then, «本期无变化：<当前值>».
// That is the task working, not failing: the run succeeds and is kept as
// unchanged, and no one is told — no card whatever the push mode, the result
// page left as it was. (Before, an empty answer failed, was tried twice more
// at once and then sent a «运行失败» card: three turns and a false alarm every
// hour for an hourly price watch.)
const silentWords = "本期无变化"

var quietLine = regexp.MustCompile(`^` + silentWords)

func runSilent(summary string) bool {
	s := strings.TrimSpace(summary)
	return s == "" || (!strings.Contains(s, "\n") && quietLine.MatchString(s))
}
