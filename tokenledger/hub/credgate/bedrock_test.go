package credgate

import (
	"errors"
	"strings"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// P1 ③b's Bedrock fallback decision, directly on the embedded core.

func TestEmbedBedrockFallback(t *testing.T) {
	if UsageSourceBedrock != store.UsageSourceBedrock {
		t.Fatal("the Bedrock usage source differs between the core and the store")
	}
	f := newFixture(t)
	now := time.Date(2026, 12, 15, 12, 0, 0, 0, time.UTC)
	c := &PassClaims{Principal: alice, WorkerID: "fleet/w1"}
	ok := func() (bool, error) { return false, nil }
	cr := BedrockCaller{On: true, CapUSD: 1, Profile: "global", Budget: ok}
	ask := func(cr BedrockCaller) string {
		t.Helper()
		a, err := f.core.BedrockFallback(cr, c, "claude-opus-4-5", now)
		if err != nil {
			t.Fatal(err)
		}
		if a.OK {
			return "ok:" + a.Account + ":" + a.Profile + ":" + a.Principal + ":" + a.WorkerID
		}
		return a.Reason
	}
	// every rule, in order
	off := cr
	off.On = false
	trial := cr
	trial.Trial = true
	asked := false
	trial.Budget = func() (bool, error) { asked = true; return false, nil }
	if got := ask(off); got != "off" {
		t.Fatal(got)
	}
	if got := ask(trial); got != "trial" || asked {
		t.Fatal(got, "budget asked for a trial person:", asked)
	}
	over := cr
	over.Budget = func() (bool, error) { return true, nil }
	unread := cr
	unread.Budget = func() (bool, error) { return false, errors.New("unreadable") }
	none := cr
	none.Budget = nil
	for _, b := range []BedrockCaller{over, unread, none} { // fails closed
		if got := ask(b); got != "budget" {
			t.Fatal(got)
		}
	}
	if got := ask(cr); got != "no_key" {
		t.Fatal(got)
	}
	if err := f.core.Put(PoolPrincipal, Claude, "aws", Secret{AWSAccessKeyID: "AKIATEST", AWSSecretAccessKey: "s"}); err != nil {
		t.Fatal(err)
	}
	if got := ask(cr); got != "ok:aws:global:"+alice+":fleet/w1" {
		t.Fatal(got)
	}
	// this month's Bedrock spend against the cap; last month's does not count
	for _, at := range []time.Time{now.Add(-time.Hour), MonthStart(now).Add(-time.Hour)} {
		if err := f.core.RecordUsage(PoolUsage{Principal: alice, Provider: Claude, Model: "claude-opus-4-5", Source: UsageSourceBedrock,
			In: 1_000_000, Requests: 1, At: at}); err != nil {
			t.Fatal(err)
		}
	}
	spent, err := f.core.BedrockSpendUSD(now)
	if err != nil || spent <= 0 {
		t.Fatal(spent, err)
	}
	capped := cr
	capped.CapUSD = spent
	if got := ask(capped); !strings.HasPrefix(got, "cap: $") {
		t.Fatal(got)
	}
	capped.CapUSD = spent + 0.01
	if got := ask(capped); !strings.HasPrefix(got, "ok:") {
		t.Fatal(got)
	}
	// from last month on, both rows count: this month's counted one
	if both, _ := f.core.BedrockSpendUSD(MonthStart(now).Add(-time.Minute)); both != 2*spent {
		t.Fatal("last month's row counted this month", both, spent)
	}
}
