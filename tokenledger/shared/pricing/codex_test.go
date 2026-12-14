package pricing

import (
	"github.com/verkyyi/claude-fleet/tokenledger/shared/model"
	"math"
	"strings"
	"testing"
)

func TestCodexPriceCacheSubsetsAndTiers(t *testing.T) {
	write := int64(20000)
	e := model.UsageEvent{Source: "codex", Model: "gpt-6-astra", InputTokens: 100000, CacheRead: 100000, OutputTokens: 10000, Thinking: 9000, Details: &model.UsageDetails{Provider: "openai", CacheWrite: &write}}
	check := func(want float64) {
		t.Helper()
		v := Default().Cost(&e)
		if v == nil || math.Abs(*v-want) > 1e-8 {
			t.Fatalf("price=%v want=%v basis=%s", v, want, e.Details.PriceBasis)
		}
	}
	check(1.65) // 80K new + 20K writes + 100K cached + 10K output
	if e.TotalTokens() != 210000 {
		t.Fatal("write/reasoning subsets were added twice")
	}
	e.Details.ServiceTier = "priority"
	check(3.3)
	e.Details.ServiceTier = "flex"
	check(.825)
	e.Details.ServiceTier = "standard"
	e.CacheRead = 200000
	check(3.25)
	e.Details.CacheWrite = nil
	if Default().Cost(&e) != nil {
		t.Fatal("missing writes priced as zero")
	}
	e.Details.CacheWrite = &write
	e.Details.Provider = "bedrock"
	if Default().Cost(&e) != nil {
		t.Fatal("third-party provider given OpenAI pricing")
	}
	e.Details.Provider = "openai"
	e.Details.ServiceTier = "unknown"
	if Default().Cost(&e) != nil {
		t.Fatal("unknown tier priced")
	}
	if !strings.Contains(e.Details.PriceBasis, "unpriced") {
		t.Fatal("missing price explanation")
	}
}

func TestCodexPriceGPT6LaterRows(t *testing.T) {
	write := int64(20000)
	e := model.UsageEvent{Source: "codex", Model: "gpt-6.3-astra", InputTokens: 100000, CacheRead: 100000, OutputTokens: 10000, Thinking: 9000, Details: &model.UsageDetails{Provider: "openai", CacheWrite: &write}}
	check := func(want float64) {
		t.Helper()
		v := Default().Cost(&e)
		if v == nil || math.Abs(*v-want) > 1e-8 {
			t.Fatalf("%s price=%v want=%v basis=%s", e.Model, v, want, e.Details.PriceBasis)
		}
	}
	check(1.28) // 80K×8 + 20K×10 + 100K×0.4 + 10K×40 per 1M
	if e.Details.PriceVersion != "openai-2026-12-14" || !strings.Contains(e.Details.PriceBasis, "2026-12-14") {
		t.Fatalf("later row kept the old date: %s / %s", e.Details.PriceVersion, e.Details.PriceBasis)
	}
	e.Model = "gpt-6.3-astra-2026-12-01"
	check(1.28)
	e.Model = "gpt-6.3-astra"
	e.Details.ServiceTier = "fast"
	check(2.56)
	e.Details.ServiceTier = "batch"
	check(.64)
	e.Details.ServiceTier = "flex"
	if Default().Cost(&e) != nil {
		t.Fatal("flex priced without a published Flex rate")
	}
	e.Details.ServiceTier = ""
	e.CacheRead = 200000
	check(2.44) // >272K: 80K×16 + 20K×20 + 200K×0.8 + 10K×60
	e.CacheRead = 100000
	for m, want := range map[string]float64{
		"gpt-6.2-astra": 1.28,
		"gpt-6.2-sol":   .32, // 80K×2 + 20K×2.5 + 100K×0.1 + 10K×10
		"gpt-6.1-sol":   .32,
		"gpt-6.1-terra": .16, // 80K×1 + 20K×1.25 + 100K×0.05 + 10K×5
	} {
		e.Model = m
		check(want)
	}
	e.Model = "gpt-6.1-sol"
	e.Details.ServiceTier = "flex"
	check(.16)

	old := model.UsageEvent{Source: "codex", Model: "gpt-6-astra", InputTokens: 100, CacheRead: 0, OutputTokens: 1, Details: &model.UsageDetails{Provider: "openai", CacheWrite: new(int64)}}
	Default().Cost(&old)
	if old.Details.PriceVersion != "openai-"+OpenAIRatesAsOf {
		t.Fatalf("older row restated: %s", old.Details.PriceVersion)
	}
}
