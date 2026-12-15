package pricing

import (
	"github.com/verkyyi/claude-fleet/tokenledger/shared/model"
	"strings"
	"time"
)

// OpenAIRatesAsOf is when the whole table was last checked against
// OpenAIPriceSource. Each rate period keeps the date it was read on (asOf), which
// is what an event's PriceVersion names.
const OpenAIRatesAsOf = "2026-12-15"
const OpenAIPriceSource = "https://developers.openai.com/api/docs/pricing"
const OpenAIPriceNote = "Codex: API equivalent at the published rate in effect on each event's date (table checked " + OpenAIRatesAsOf + "; a price change applies from the day it was read, so earlier usage keeps the earlier rate; a newly added model is priced back to its first use). Missing service tier uses Standard. Subscription bills and credits are separate; unknown provider/model/cache-write breakdown remains unpriced."

// openAIPeriod is one stretch of a model's published rates. from is the first
// UTC day the rates apply ("" = since the model's first use: nothing was priced
// for it before); asOf is the day they were read from OpenAIPriceSource.
type openAIPeriod struct {
	from, asOf string
	r          Rates
}

// openAIPeriods lists each model's periods, oldest first. A published price
// change is a NEW period starting on the day it was read — never an edit of an
// old one — so repricing stored events (store.Reprice) cannot restate usage
// that happened under the earlier rate.
var openAIPeriods = map[string][]openAIPeriod{
	"gpt-6-astra": {{"", "2026-09-07", Rates{Input: 10, CacheRead: 1, CacheWrite5m: 12.5, Output: 50}}},
	"gpt-5.6-sol": {
		{"", "2026-09-07", Rates{Input: 4, CacheRead: .4, CacheWrite5m: 5, Output: 20}},
		{"2026-12-15", "2026-12-15", Rates{Input: 5, CacheRead: .5, CacheWrite5m: 6.25, Output: 30}},
	},
	"gpt-5.6-terra": {{"", "2026-09-07", Rates{Input: 2, CacheRead: .2, CacheWrite5m: 2.5, Output: 12}}},
	"gpt-5.6-luna":  {{"", "2026-09-07", Rates{Input: .2, CacheRead: .02, CacheWrite5m: .25, Output: 1.2}}},
	"gpt-5.2-codex": {{"", "2026-09-07", Rates{Input: 1.75, CacheRead: .175, Output: 14}}},
	"gpt-5.4":       {{"", "2026-09-07", Rates{Input: 2.5, CacheRead: .25, Output: 15}}},
	"gpt-5.5":       {{"", "2026-09-07", Rates{Input: 5, CacheRead: .5, Output: 30}}},
	"gpt-5.3-codex": {{"", "2026-09-07", Rates{Input: 1.75, CacheRead: .175, Output: 14}}},
	"gpt-6.3-astra": {{"", "2026-12-14", Rates{Input: 8, CacheRead: .4, CacheWrite5m: 10, Output: 40}}},
	"gpt-6.2-astra": {{"", "2026-12-14", Rates{Input: 8, CacheRead: .4, CacheWrite5m: 10, Output: 40}}},
	"gpt-6.2-sol":   {{"", "2026-12-14", Rates{Input: 2, CacheRead: .1, CacheWrite5m: 2.5, Output: 10}}},
	"gpt-6.1-sol":   {{"", "2026-12-14", Rates{Input: 2, CacheRead: .1, CacheWrite5m: 2.5, Output: 10}}},
	"gpt-6.1-terra": {{"", "2026-12-14", Rates{Input: 1, CacheRead: .05, CacheWrite5m: 1.25, Output: 5}}},
	"gpt-6-sol":     {{"", "2026-12-15", Rates{Input: 2, CacheRead: .2, CacheWrite5m: 2.5, Output: 10}}},
	"gpt-6-luna":    {{"", "2026-12-15", Rates{Input: .1, CacheRead: .01, CacheWrite5m: .125, Output: .5}}},
}

// openAIRates is each model's current (latest) rates: what Known and RatesFor
// answer, and what an event with no timestamp is priced at.
var openAIRates = func() map[string]Rates {
	m := make(map[string]Rates, len(openAIPeriods))
	for name, ps := range openAIPeriods {
		m[name] = ps[len(ps)-1].r
	}
	return m
}()

// openAIPeriodAt is the period in effect on ts (UTC day). A zero ts has no
// date to look up, so it gets the current period.
func openAIPeriodAt(name string, ts time.Time) (openAIPeriod, bool) {
	ps, ok := openAIPeriods[name]
	if !ok || len(ps) == 0 {
		return openAIPeriod{}, false
	}
	if ts.IsZero() {
		return ps[len(ps)-1], true
	}
	day := ts.UTC().Format("2006-01-02")
	p := ps[0]
	for _, q := range ps[1:] {
		if q.from <= day {
			p = q
		}
	}
	return p, true
}

// openAINoFlex lists models with a Batch rate but no published Flex rate.
var openAINoFlex = map[string]bool{"gpt-6.3-astra": true, "gpt-6.2-astra": true, "gpt-6.2-sol": true}

func codexCost(e *model.UsageEvent) *float64 {
	d := e.Details
	if d == nil {
		return nil
	}
	d.PriceVersion = "openai-" + OpenAIRatesAsOf
	d.PriceSource = OpenAIPriceSource
	d.PriceBasis = "unpriced: unknown provider or model"
	name := Normalize(e.Model)
	p, ok := openAIPeriodAt(name, e.TS)
	if !ok || d.Provider != "openai" {
		return nil
	}
	r, asOf := p.r, p.asOf
	d.PriceVersion = "openai-" + asOf
	var write int64
	if r.CacheWrite5m > 0 && d.CacheWrite == nil {
		d.PriceBasis = "unpriced: cache-write breakdown unavailable"
		return nil
	}
	if d.CacheWrite != nil {
		write = *d.CacheWrite
	}
	if write < 0 || write > e.InputTokens || (write > 0 && r.CacheWrite5m == 0) {
		d.PriceBasis = "unpriced: unsupported cache-write breakdown"
		return nil
	}
	tier := strings.ToLower(d.ServiceTier)
	factor := 1.0
	switch tier {
	case "", "default", "standard":
	case "priority", "fast":
		if name == "gpt-5.4" || name == "gpt-5.5" || name == "gpt-5.2-codex" {
			d.PriceBasis = "unpriced: legacy Fast rate not verified"
			return nil
		}
		factor = 2
	case "flex", "batch":
		if r.CacheWrite5m == 0 || (tier == "flex" && openAINoFlex[name]) {
			d.PriceBasis = "unpriced: unsupported service tier"
			return nil
		}
		factor = .5
	default:
		d.PriceBasis = "unpriced: unknown service tier"
		return nil
	}
	d.PriceBasis = "API equivalent at " + asOf + " rates; "
	if tier == "" {
		d.PriceBasis += "Standard assumed (tier absent)"
	} else {
		d.PriceBasis += tier
	}
	// The threshold uses the complete prompt, including cached input.
	if (r.CacheWrite5m > 0 || name == "gpt-5.4" || name == "gpt-5.5") && e.InputTokens+e.CacheRead > 272000 {
		r.Input *= 2
		r.CacheRead *= 2
		r.CacheWrite5m *= 2
		r.Output *= 1.5
		d.PriceBasis += "; >272K input tier"
	}
	if name == "gpt-5.4" || name == "gpt-5.5" {
		d.PriceBasis += "; per-request equivalent (session-wide adjustments unavailable)"
	}
	c := (float64(e.InputTokens-write)*r.Input + float64(write)*r.CacheWrite5m + float64(e.CacheRead)*r.CacheRead + float64(e.OutputTokens)*r.Output) / 1e6 * factor
	return &c
}
