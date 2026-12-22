package api

import "testing"

func TestBudgetWords(t *testing.T) {
	trial := "engine_error: Claude Code returned an error result: Failed to authenticate. API Error: 403 " + Brand + " 试用额度已用完（已用 101.7673 万 / 上限 100 万 tokens）。开通基础套餐（¥49/月，每月 400 万 token）后任务自动恢复：https://tokenman.io/app/me/plan（person_budget_exceeded）"
	if got := budgetWords(trial); got != "试用额度已用完" {
		t.Fatalf("budgetWords = %q", got)
	}
	want := Brand + " 试用额度已用完（已用 101.7673 万 / 上限 100 万 tokens）。开通基础套餐（¥49/月，每月 400 万 token）后任务自动恢复：https://tokenman.io/app/me/plan"
	if got := scheduleErrorWords(trial, false); got != want {
		t.Fatalf("scheduleErrorWords = %q", got)
	}
	if got := scheduleErrorWords(trial, true); got != trial {
		t.Fatalf("an English notice keeps the error: %q", got)
	}
	admin := "试用额度已用完：已用 120 万 / 上限 100 万 tokens，请联系管理员转正或加额度（person_budget_exceeded）"
	if got := budgetWords(admin); got != "试用额度已用完" {
		t.Fatalf("admin wording = %q", got)
	}
	window := "engine_error: … API Error: 403 已达个人额度：近 5 小时已用 2.1M / 上限 2.0M token，约 40 分钟后恢复（person_budget_exceeded；额度由管理员设置：fleet config budget）"
	if got := budgetWords(window); got != "" {
		t.Fatalf("a rolling window is not «used up»: %q", got)
	}
	if got := scheduleErrorWords(window, false); got != "已达个人额度：近 5 小时已用 2.1M / 上限 2.0M token，约 40 分钟后恢复" {
		t.Fatalf("window words = %q", got)
	}
	for _, other := range []string{"", "no final answer", "engine_error: Claude Code returned an error result: Failed to authenticate. API Error: 401 bad key"} {
		if got := budgetWords(other); got != "" {
			t.Fatalf("budgetWords(%q) = %q", other, got)
		}
	}
	// the card's one line: what ran out, not the task's name cut short
	if got := clipAtBreak(oneLine(budgetWords(trial)+"，任务已暂停 · 每日投研晨报（持仓+热点）\n…"), 20); got != "试用额度已用完，任务已暂停" {
		t.Fatalf("card line = %q", got)
	}
}
