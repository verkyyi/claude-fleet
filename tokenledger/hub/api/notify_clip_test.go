package api

import (
	"testing"
	"unicode/utf8"
)

func TestClipAtBreak(t *testing.T) {
	for _, c := range []struct{ in, want string }{
		{"今日无触发提醒 · 买入条件盯盘提醒（核心6只+科技观察5只）", "今日无触发提醒 · 买入条件盯盘提醒"},
		{"今日无触发提醒 · 买入条件盯盘提醒", "今日无触发提醒 · 买入条件盯盘提醒"},
		{"OpenAI称AI证明BSD猜想；Anthropic限制Claude协助预训练研究", "OpenAI称AI证明BSD猜想"},
		{"1688采集数据已满7天，需重跑；捏捏送检任务已逾期", "1688采集数据已满7天，需重跑"},
		{"短句", "短句"},
		{"刚好二十个字刚好二十个字刚好二十个字二十", "刚好二十个字刚好二十个字刚好二十个字二十"},
		{"没有任何标点的一长串文字没有任何标点的一长串文字", "没有任何标点的一长串文字没有任何标点的…"},
		{"前，面很早就有一个标点然后是一长串没有标点的文字", "前，面很早就有一个标点然后是一长串没有…"},
	} {
		got := clipAtBreak(c.in, 20)
		if got != c.want {
			t.Errorf("clipAtBreak(%q) = %q, want %q", c.in, got, c.want)
		}
		if utf8.RuneCountInString(got) > 20 {
			t.Errorf("clipAtBreak(%q) is %d runes", c.in, utf8.RuneCountInString(got))
		}
	}
}
