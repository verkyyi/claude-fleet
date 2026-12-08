package credgate

import (
	"fmt"
	"strings"
	"sync"
	"testing"
)

// The trap (P1 ③b): every credgate test's core reads its policy and budget
// documents through a recording source. A key or prefix asked for that is not
// on PolicyKeyPrefixes / BudgetKeyPrefixes fails the test — the embedded
// sources filter by those lists, so a key off them silently reads nothing
// today and would read nothing from a remote core's pushed documents either.

type keyTrap struct {
	mu     sync.Mutex
	what   string
	ok     func(string) bool
	misses []string
}

func (k *keyTrap) ask(kind, key string) {
	if k.ok(key) {
		return
	}
	k.mu.Lock()
	defer k.mu.Unlock()
	k.misses = append(k.misses, fmt.Sprintf("%s(%q)", kind, key))
}

func (k *keyTrap) check(t testing.TB) {
	k.mu.Lock()
	defer k.mu.Unlock()
	if len(k.misses) > 0 {
		t.Errorf("the core asked for %s keys off the list (add them to the list, or read them elsewhere): %s",
			k.what, strings.Join(k.misses, ", "))
	}
}

// prefixAsked says whether a prefix read stays inside the list: the prefix
// itself starts with a listed one ("" = everything never does).
func prefixAsked(is func(string) bool) func(string) bool {
	return func(p string) bool { return p != "" && is(p) }
}

type policyTrap struct {
	PolicySource
	one, all *keyTrap
}

func (p policyTrap) Policy(key string) (string, bool, error) {
	p.one.ask("Policy", key)
	return p.PolicySource.Policy(key)
}

func (p policyTrap) Policies(prefix string) (map[string]string, error) {
	p.all.ask("Policies", prefix)
	return p.PolicySource.Policies(prefix)
}

type budgetTrap struct {
	BudgetSource
	one, all *keyTrap
}

func (b budgetTrap) Budget(subject string) (string, bool, error) {
	b.one.ask("Budget", subject)
	return b.BudgetSource.Budget(subject)
}

func (b budgetTrap) Budgets(prefix string) (map[string]string, error) {
	b.all.ask("Budgets", prefix)
	return b.BudgetSource.Budgets(prefix)
}

func trapPolicies(t testing.TB, src PolicySource) PolicySource {
	one := &keyTrap{what: "policy", ok: IsPolicyKey}
	all := &keyTrap{what: "policy", ok: prefixAsked(IsPolicyKey)}
	t.Cleanup(func() { one.check(t); all.check(t) })
	return policyTrap{src, one, all}
}

func trapBudgets(t testing.TB, src BudgetSource) BudgetSource {
	one := &keyTrap{what: "budget", ok: IsBudgetKey}
	all := &keyTrap{what: "budget", ok: prefixAsked(IsBudgetKey)}
	t.Cleanup(func() { one.check(t); all.check(t) })
	return budgetTrap{src, one, all}
}

// The trap itself: a key off the list is caught, a listed one passes.
func TestTrapCatchesKeysOffTheList(t *testing.T) {
	f := newFixture(t)
	pol := f.core.(embedded).d.Policies.(policyTrap)
	bud := f.core.(embedded).d.Budgets.(budgetTrap)
	_, _, _ = pol.Policy("pool.paused.a")
	_, _ = pol.Policies(OwnPausedPrefix)
	_, _, _ = pol.Policy("fleet.svc.space.tenants")
	_, _, _ = bud.Budget("fleet.person_budget.gh:1")
	if len(pol.one.misses)+len(pol.all.misses)+len(bud.one.misses) != 0 {
		t.Fatal("a listed key was caught")
	}
	_, _, _ = pol.Policy("fleet.hub_url")
	_, _ = pol.Policies("")
	_, _, _ = bud.Budget("fleet.trial.until")
	_, _ = bud.Budgets("fleet.")
	if len(pol.one.misses) != 1 || len(pol.all.misses) != 1 || len(bud.one.misses) != 1 || len(bud.all.misses) != 1 {
		t.Fatal("a key off the list got through", pol.one.misses, pol.all.misses, bud.one.misses, bud.all.misses)
	}
	// this test's own misses are deliberate: clear them before the cleanup check
	for _, k := range []*keyTrap{pol.one, pol.all, bud.one, bud.all} {
		k.misses = nil
	}
}
