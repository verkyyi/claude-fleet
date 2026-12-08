package credgate

import (
	"fmt"
	"log"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/shared/credproxy"
)

// The Bedrock fallback's decision (task PNWW, §8 #10; P1 ③b): moved from
// hub/api (fleet_bedrock_fallback.go). The hub still answers the route — the
// proxy's token, the request's shape, the switch before any pass is read,
// the pass, the vault's state — and hands the core a caller record; the core
// decides, rule by rule in the order they always ran.

// UsageSourceBedrock is a pool_usage row the Bedrock fallback served.
const UsageSourceBedrock = "bedrock"

// BedrockCaller is the caller record of one fallback question (§8 #10): the
// switch and the monthly cap and profile, filled by the hub from
// fleet.fallback.bedrock*; whether the person is on a trial (the hub's
// fact); and the budget question.
//
// Budget is asked only when the earlier rules hold, and it fails CLOSED: an
// error refuses ("budget"), unlike resolve's budget check (Hub.BudgetVerdict),
// where a read that fails refuses nothing. The difference is deliberate and
// kept apart. ③c: the switch and cap a pushed caller document, the trial and
// budget the core's own evaluation of the pushed rules.
type BedrockCaller struct {
	On      bool
	CapUSD  float64
	Profile string
	Trial   bool
	Budget  func() (over bool, err error) `json:"-"` // the caller's own; a remote core asks its pushed budgets
	// Pass is the session pass the request rides on, as the proxy sent it
	// (④). The in-process core does not read it — the hub verified the pass
	// and hands its claims; a remote core verifies it itself (VerifyPass on
	// its own clock) and judges by what that answers, never by the claims a
	// caller sends.
	Pass string `json:",omitempty"`
}

// BedrockSpendUSD is the month's Bedrock spend (UTC month of now), priced at
// API rates as a member's dollar limit prices pool usage.
func (e embedded) BedrockSpendUSD(now time.Time) (float64, error) {
	rows, err := e.d.Store.SourceModelUsageSince(UsageSourceBedrock, MonthStart(now))
	if err != nil {
		return 0, err
	}
	return PriceUsage(rows), nil
}

// MonthStart is the first instant of now's UTC month.
func MonthStart(now time.Time) time.Time {
	u := now.UTC()
	return time.Date(u.Year(), u.Month(), 1, 0, 0, 0, 0, time.UTC)
}

// bedrockSource is the key a fallback uses: the pool's first readable
// Bedrock row by account.
func (e embedded) bedrockSource() (Credential, BedrockKey, error) {
	rows, err := e.d.Store.BedrockCredentials()
	if err != nil {
		return Credential{}, BedrockKey{}, err
	}
	for _, c := range rows {
		if c.PrincipalID != PoolPrincipal {
			continue
		}
		k, err := e.BedrockKey(c)
		if err == nil {
			return c, k, nil
		}
		log.Printf("bedrock fallback: key %s: %v", c.Account, err)
	}
	return Credential{}, BedrockKey{}, ErrNoCredential
}

// BedrockFallback is whether the verified pass c may replay a Claude
// request (model) on Bedrock. A refusal is an answer with one reason — off ·
// trial · budget · cap: … · no_key; an error is a spend read that failed (the
// route answers 500 with it).
func (e embedded) BedrockFallback(cr BedrockCaller, c *PassClaims, model string, now time.Time) (credproxy.Fallback, error) {
	no := func(reason string) (credproxy.Fallback, error) {
		return credproxy.Fallback{OK: false, Reason: reason}, nil
	}
	if !cr.On {
		return no("off")
	}
	if cr.Trial {
		return no("trial")
	}
	if cr.Budget == nil {
		return no("budget") // no budget question: closed, never open
	}
	if over, err := cr.Budget(); err != nil || over {
		return no("budget")
	}
	spent, err := e.BedrockSpendUSD(now)
	if err != nil {
		return credproxy.Fallback{}, err
	}
	if spent >= cr.CapUSD {
		log.Printf("bedrock fallback: cap reached ($%.2f of $%.2f this month) principal=%s", spent, cr.CapUSD, c.Principal)
		return no(fmt.Sprintf("cap: $%.2f of $%.2f this month", spent, cr.CapUSD))
	}
	row, key, err := e.bedrockSource()
	if err != nil {
		return no("no_key")
	}
	log.Printf("bedrock fallback: granted principal=%s worker_id=%s model=%s account=%s", c.Principal, c.WorkerID, model, row.Account)
	return credproxy.Fallback{OK: true, Principal: c.Principal, WorkerID: c.WorkerID,
		Account: row.Account, Region: key.Region, Profile: cr.Profile, AccessKeyID: key.AccessKeyID, SecretAccessKey: key.SecretAccessKey}, nil
}
