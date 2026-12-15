package pricing

import (
	"github.com/verkyyi/claude-fleet/tokenledger/shared/model"
	"math"
	"strings"
	"testing"
	"time"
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
	if old.Details.PriceVersion != "openai-2026-09-07" {
		t.Fatalf("older row restated: %s", old.Details.PriceVersion)
	}
}

// A published price change is a new period from the day it was read: usage
// before it keeps the old rate, so repricing stored events never restates it.
func TestCodexPriceDatedPeriods(t *testing.T) {
	write := int64(20000)
	e := model.UsageEvent{Source: "codex", Model: "gpt-5.6-sol", InputTokens: 100000, CacheRead: 100000, OutputTokens: 10000, Details: &model.UsageDetails{Provider: "openai", CacheWrite: &write}}
	check := func(ts time.Time, want float64, version string) {
		t.Helper()
		e.TS = ts
		v := Default().Cost(&e)
		if v == nil || math.Abs(*v-want) > 1e-8 {
			t.Fatalf("%s @%s price=%v want=%v basis=%s", e.Model, ts, v, want, e.Details.PriceBasis)
		}
		if e.Details.PriceVersion != version || !strings.Contains(e.Details.PriceBasis, strings.TrimPrefix(version, "openai-")) {
			t.Fatalf("%s @%s version=%s basis=%s want %s", e.Model, ts, e.Details.PriceVersion, e.Details.PriceBasis, version)
		}
	}
	// 80K×4 + 20K×5 + 100K×0.4 + 10K×20 per 1M (rates read 2026-09-07)
	check(time.Date(2026, 10, 1, 0, 0, 0, 0, time.UTC), .66, "openai-2026-09-07")
	check(time.Date(2026, 12, 14, 23, 59, 59, 0, time.UTC), .66, "openai-2026-09-07")
	// The boundary is the UTC day: 2026-12-14 19:00 in UTC-8 is already the 15th.
	check(time.Date(2026, 12, 14, 19, 0, 0, 0, time.FixedZone("PST", -8*3600)), .875, "openai-2026-12-15")
	// 80K×5 + 20K×6.25 + 100K×0.5 + 10K×30 per 1M (rates read 2026-12-15)
	check(time.Date(2026, 12, 15, 0, 0, 0, 0, time.UTC), .875, "openai-2026-12-15")
	check(time.Time{}, .875, "openai-2026-12-15") // no date: current rates
	jan := time.Date(2027, 1, 5, 0, 0, 0, 0, time.UTC)
	e.Details.ServiceTier = "fast"
	check(jan, 1.75, "openai-2026-12-15")
	e.Details.ServiceTier = "flex"
	check(jan, .4375, "openai-2026-12-15")
	e.Details.ServiceTier = ""
	e.CacheRead = 200000
	// >272K: 80K×10 + 20K×12.5 + 200K×1 + 10K×45 — the page's long-context row.
	check(jan, 1.7, "openai-2026-12-15")

	if r, _ := RatesFor("gpt-5.6-sol"); r.Input != 5 || r.Output != 30 {
		t.Fatalf("RatesFor is not the current period: %+v", r)
	}
	// An unchanged row keeps the date it was read on, so its stored details
	// do not churn on reprice.
	e.Model, e.CacheRead = "gpt-6-astra", 100000
	check(jan, 1.65, "openai-2026-09-07")
}

func TestCodexPriceGPT6SolLuna(t *testing.T) {
	write := int64(20000)
	e := model.UsageEvent{Source: "codex", Model: "gpt-6-sol", TS: time.Date(2026, 11, 1, 0, 0, 0, 0, time.UTC), InputTokens: 100000, CacheRead: 100000, OutputTokens: 10000, Details: &model.UsageDetails{Provider: "openai", CacheWrite: &write}}
	check := func(want float64) {
		t.Helper()
		v := Default().Cost(&e)
		if v == nil || math.Abs(*v-want) > 1e-8 {
			t.Fatalf("%s/%s price=%v want=%v basis=%s", e.Model, e.Details.ServiceTier, v, want, e.Details.PriceBasis)
		}
		if e.Details.PriceVersion != "openai-2026-12-15" {
			t.Fatalf("%s version=%s", e.Model, e.Details.PriceVersion)
		}
	}
	// A new model's first period covers its earlier (unpriced) usage too.
	check(.33) // 80K×2 + 20K×2.5 + 100K×0.2 + 10K×10
	e.Details.ServiceTier = "fast"
	check(.66)
	e.Details.ServiceTier = "flex"
	check(.165)
	e.Details.ServiceTier = "batch"
	check(.165)
	e.Details.ServiceTier = ""
	e.CacheRead = 200000
	check(.65) // >272K: 80K×4 + 20K×5 + 200K×0.4 + 10K×15
	e.CacheRead = 100000
	e.Model = "gpt-6-luna"
	check(.0165) // 80K×0.1 + 20K×0.125 + 100K×0.01 + 10K×0.5
	e.Details.ServiceTier = "fast"
	check(.033)
	e.Details.ServiceTier = "flex"
	check(.00825)
	e.Details.ServiceTier = ""
	e.CacheRead = 200000
	check(.0325) // >272K: 80K×0.2 + 20K×0.25 + 200K×0.02 + 10K×0.75
	if !Default().Known("gpt-6-sol-2026-12-01") || !Default().Known("gpt-6-luna") {
		t.Fatal("gpt-6-sol/luna not known")
	}
}

// The period table's shape is what keeps history fixed: oldest first, the
// first open-ended, each later one dated, strictly increasing.
func TestCodexPeriodsWellFormed(t *testing.T) {
	for name, ps := range openAIPeriods {
		if len(ps) == 0 || ps[0].from != "" {
			t.Errorf("%s: first period must start open-ended", name)
			continue
		}
		prev := ""
		for i, p := range ps {
			if p.asOf == "" {
				t.Errorf("%s[%d]: no asOf", name, i)
			}
			if i == 0 {
				continue
			}
			if _, err := time.Parse("2006-01-02", p.from); err != nil || p.from <= prev {
				t.Errorf("%s[%d]: from %q not a date after %q", name, i, p.from, prev)
			}
			if p.asOf > OpenAIRatesAsOf {
				t.Errorf("%s[%d]: read %s, after the table check %s", name, i, p.asOf, OpenAIRatesAsOf)
			}
			prev = p.from
		}
	}
}
