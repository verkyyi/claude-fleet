package credgate

import (
	"slices"
	"strings"
	"testing"
)

// A standing pass's providers setting reads codex / claude / deepseek; the
// default stays Codex alone, and DeepSeek is never added to a mint that did
// not ask for it while a subscription provider is open.
func TestSvcStandingProvidersDeepSeek(t *testing.T) {
	for body, want := range map[string][]string{
		"":                           {Codex},
		"gemini":                     {Codex},
		"deepseek":                   {DeepSeek},
		" DeepSeek , codex,deepseek": {DeepSeek, Codex},
		"codex,claude,deepseek":      {Codex, Claude, DeepSeek},
		"claude,gemini":              {Claude},
	} {
		if got := SvcStandingProviders(body); !slices.Equal(got, want) {
			t.Errorf("SvcStandingProviders(%q) = %v, want %v", body, got, want)
		}
	}
	for _, p := range SvcStandingProvidersAll {
		if !slices.Contains(PassProviders, p) {
			t.Errorf("%s can be opened on a standing pass but no pass covers it", p)
		}
	}
}

func TestSvcStandingAskDeepSeek(t *testing.T) {
	cases := []struct {
		open, asked, want []string
		refused           bool
	}{
		{open: []string{Codex, DeepSeek}, want: []string{Codex}},
		{open: []string{DeepSeek, Codex}, want: []string{Codex}},
		{open: []string{Claude, DeepSeek}, want: []string{Claude}},
		{open: []string{DeepSeek}, want: []string{DeepSeek}},
		{open: []string{Codex, DeepSeek}, asked: []string{DeepSeek}, want: []string{DeepSeek}},
		{open: []string{Codex, DeepSeek}, asked: []string{Codex, DeepSeek, DeepSeek}, want: []string{Codex, DeepSeek}},
		{open: []string{Codex}, asked: []string{DeepSeek}, refused: true},
		{open: []string{DeepSeek}, asked: []string{Codex}, refused: true},
	}
	for _, c := range cases {
		got, why := SvcStandingAsk(c.asked, c.open)
		if c.refused {
			if why == "" || !strings.Contains(why, DeepSeek) {
				t.Errorf("SvcStandingAsk(%v, %v) = %v %q; want a refusal naming deepseek", c.asked, c.open, got, why)
			}
			continue
		}
		if why != "" || !slices.Equal(got, c.want) {
			t.Errorf("SvcStandingAsk(%v, %v) = %v %q; want %v", c.asked, c.open, got, why, c.want)
		}
	}
	if !slices.Equal(SvcStandingNarrow([]string{Codex, DeepSeek}, []string{Codex}), []string{Codex}) {
		t.Error("a renewal kept deepseek after the service was closed to it")
	}
}
