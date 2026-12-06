package credgate

// BudgetSource is where the core reads budget rules (docs/dev/CRED-GATEWAY.md
// §4), by subject.
//
//   - SettingsBudgets (embedded, the default): the hub's fleet_settings, read
//     exactly as today; the keys are the settings keys (BudgetKeyPrefixes:
//     fleet.person_budget.<pid>, …), the bodies the hub's own rule syntax.
//   - TableBudgets (a remote core, P1 ③): the core's credgate_budgets, keyed
//     by the subject the hub pushed ("p:<pid>", "org:<id>", "svc:<name>"),
//     the bodies §4's generic rules.
//
// The hub translates one into the other when it pushes (③); in this step
// nothing in the hub reads through a BudgetSource yet (CRED-GATEWAY.md §7 ②).
type BudgetSource interface {
	// Budget is one subject's rules; ok false when none are set.
	Budget(subject string) (body string, ok bool, err error)
	// Budgets is every budget whose subject starts with prefix ("" = all).
	Budgets(prefix string) (map[string]string, error)
}

// BudgetKeyPrefixes are the fleet_settings key prefixes that are budget
// rules today (CRED-GATEWAY.md §1.5, §4): a person's limit and trial terms,
// an organization's, a service's and its tenants'.
var BudgetKeyPrefixes = []string{
	"fleet.person_budget.",
	"fleet.member_limits.",
	"fleet.org_budget.",
	"fleet.svc_budget.",
	"fleet.svc_tenant_budget.",
}

// IsBudgetKey says whether a fleet_settings key is a budget rule.
func IsBudgetKey(k string) bool { return hasAnyPrefix(k, BudgetKeyPrefixes) }

// SettingsBudgets is the embedded BudgetSource: fleet_settings through the
// store's settings cache, as every budget read does today.
func SettingsBudgets(st SettingsReader) BudgetSource { return settingsDocs{st: st, is: IsBudgetKey} }

// TableBudgets is a remote core's BudgetSource: its own credgate_budgets.
func TableBudgets(st Store) BudgetSource {
	return tableDocs{one: st.CredgateBudget, all: st.CredgateBudgets}
}
