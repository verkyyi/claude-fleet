package credgate

import (
	"errors"
	"fmt"
	"strconv"
	"strings"
	"unicode"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate/corestore"
)

// A caller's own ceiling (docs/dev/CRED-GATEWAY.md §5.2 «自有预算», ⑤a):
// Caller.Budgets is a list of "<span>=<tokens>" (span 5h | 24h | 7d | 30d),
// each a rolling ceiling on the caller's service, svc:<id> — every tenant
// together — counted on the core's own svc ledger. It holds beside whatever
// svc:<id> document the hub pushed: both are evaluated and the first over
// refuses, so the stricter wins. A pass:self caller's key is minted only with
// a ceiling on its record or an explicit «no ceiling» (`ccquota credgate key
// mint --no-budget`).

// CallerBudgetRule is one entry's rule.
func CallerBudgetRule(entry, principal string) (BudgetRule, error) {
	span, n, ok := strings.Cut(strings.TrimSpace(entry), "=")
	if !ok {
		return BudgetRule{}, fmt.Errorf("budget %q: want <span>=<tokens>", entry)
	}
	span = strings.TrimSpace(span)
	if _, known := BudgetSpans[span]; !known {
		return BudgetRule{}, fmt.Errorf("budget %q: the span is one of 5h, 24h, 7d, 30d", entry)
	}
	tokens, err := strconv.ParseInt(strings.TrimSpace(n), 10, 64)
	if err != nil || tokens <= 0 {
		return BudgetRule{}, fmt.Errorf("budget %q: the tokens are a whole number above 0", entry)
	}
	return BudgetRule{Window: WindowRolling, Name: span, Span: span, LimitTokens: tokens, Code: SvcQuotaExceeded,
		Meter: Meter{Ledger: LedgerSvc, ID: principal},
		Words: "this service is over its own " + span + " ceiling on this core: {used} / {limit} tokens (" + SvcQuotaExceeded + "){reset_utc}"}, nil
}

// ParseCallerBudgets checks a caller's budget entries (`caller add --budgets`).
func ParseCallerBudgets(entries []string, principal string) ([]BudgetRule, error) {
	seen := map[string]bool{}
	var out []BudgetRule
	for _, e := range entries {
		r, err := CallerBudgetRule(e, principal)
		if err != nil {
			return nil, err
		}
		if seen[r.Span] {
			return nil, fmt.Errorf("budget %q: the span %s is given twice", e, r.Span)
		}
		seen[r.Span] = true
		out = append(out, r)
	}
	return out, nil
}

// CallerBudgetDoc is c's own ceiling as a budget document about its service;
// nil when its record names none.
func CallerBudgetDoc(c corestore.Caller) (*BudgetDoc, error) {
	if len(c.Budgets) == 0 {
		return nil, nil
	}
	principal := SelfPassPrincipal(c)
	rules, err := ParseCallerBudgets(c.Budgets, principal)
	if err != nil {
		return nil, fmt.Errorf("caller %s: %w", c.ID, err)
	}
	return &BudgetDoc{Subject: principal, Rules: rules}, nil
}

// ValidCallerID is the caller id charset (⑤a review): not empty, and no
// '/', '*', white space or control character — an id is a subject's tail
// (svc:<id>, svc:<id>/<tenant>) and a pattern's, so those would be read as
// another subject or a wildcard.
func ValidCallerID(id string) error {
	if id == "" {
		return errors.New("a caller id is not empty")
	}
	for _, r := range id {
		if r == '/' || r == '*' || unicode.IsSpace(r) || unicode.IsControl(r) {
			return fmt.Errorf("caller id %q: no '/', '*', white space or control characters", id)
		}
	}
	return nil
}
