package credgate

import (
	"strings"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// PolicySource is where the core reads source policies — who may use which
// sources (docs/dev/CRED-GATEWAY.md §3.2) — by opaque key.
//
// Two implementations, two key spaces:
//
//   - SettingsPolicies (embedded, the default): the hub's fleet_settings, read
//     exactly as today; the keys are the settings keys themselves
//     (PolicyKeyPrefixes), the bodies their values.
//   - TablePolicies (a remote core, P1 ③): the core's credgate_policies, the
//     keys the hub pushes ("p:<pid>", "m:<machine>", "mode").
//
// Translating the first into the second is the hub's push (③); in this step
// nothing in the hub reads through a PolicySource yet (CRED-GATEWAY.md §7 ②).
type PolicySource interface {
	// Policy is one policy body; ok false when none is set.
	Policy(key string) (body string, ok bool, err error)
	// Policies is every policy whose key starts with prefix ("" = all).
	Policies(prefix string) (map[string]string, error)
}

// SettingsReader is the one hub/store read the embedded sources need.
type SettingsReader interface {
	FleetSettings() (map[string]string, error)
}

var _ SettingsReader = (*store.Store)(nil)

// PolicyKeyPrefixes are the fleet_settings keys (or key prefixes) that are
// source policy today (CRED-GATEWAY.md §1.5, «不是环境变量»): the allowlists
// and their mode, the pod / trial / spare overlays, pausing, the Bedrock
// fallback, a service's tenants and share.
var PolicyKeyPrefixes = []string{
	"fleet.cred_allow.node.",
	"fleet.cred_allow.user.",
	"fleet.cred_policy.mode",
	"fleet.cred_pod_providers",
	"fleet.trial.cred_allow",
	"fleet.trial.sources",
	"fleet.spare.cred_allow",
	"pool.paused.",
	"own.paused.",
	"fleet.fallback.bedrock",
}

// policySvcKey says whether k is a service's tenants or share
// (fleet.svc.<name>.tenants · .yield_pct).
func policySvcKey(k string) bool {
	return strings.HasPrefix(k, "fleet.svc.") && (strings.HasSuffix(k, ".tenants") || strings.HasSuffix(k, ".yield_pct"))
}

// IsPolicyKey says whether a fleet_settings key is source policy.
func IsPolicyKey(k string) bool { return hasAnyPrefix(k, PolicyKeyPrefixes) || policySvcKey(k) }

// SettingsPolicies is the embedded PolicySource: fleet_settings through the
// store's settings cache, as every policy read does today.
func SettingsPolicies(st SettingsReader) PolicySource { return settingsDocs{st: st, is: IsPolicyKey} }

// TablePolicies is a remote core's PolicySource: its own credgate_policies.
func TablePolicies(st Store) PolicySource {
	return tableDocs{one: st.CredgatePolicy, all: st.CredgatePolicies}
}

// settingsDocs answers from fleet_settings, keeping only the keys is accepts.
type settingsDocs struct {
	st SettingsReader
	is func(string) bool
}

func (d settingsDocs) Policy(key string) (string, bool, error) { return d.one(key) }
func (d settingsDocs) Budget(key string) (string, bool, error) { return d.one(key) }
func (d settingsDocs) Policies(prefix string) (map[string]string, error) {
	return d.all(prefix)
}
func (d settingsDocs) Budgets(prefix string) (map[string]string, error) { return d.all(prefix) }

func (d settingsDocs) one(key string) (string, bool, error) {
	if !d.is(key) {
		return "", false, nil
	}
	m, err := d.st.FleetSettings()
	if err != nil {
		return "", false, err
	}
	v, ok := m[key]
	return v, ok, nil
}

func (d settingsDocs) all(prefix string) (map[string]string, error) {
	m, err := d.st.FleetSettings()
	if err != nil {
		return nil, err
	}
	out := map[string]string{}
	for k, v := range m {
		if strings.HasPrefix(k, prefix) && d.is(k) {
			out[k] = v
		}
	}
	return out, nil
}

// tableDocs answers from one of the core's document tables.
type tableDocs struct {
	one func(string) (*Doc, error)
	all func(string) ([]Doc, error)
}

func (d tableDocs) Policy(key string) (string, bool, error) { return d.get(key) }
func (d tableDocs) Budget(key string) (string, bool, error) { return d.get(key) }
func (d tableDocs) Policies(prefix string) (map[string]string, error) {
	return d.list(prefix)
}
func (d tableDocs) Budgets(prefix string) (map[string]string, error) { return d.list(prefix) }

func (d tableDocs) get(key string) (string, bool, error) {
	doc, err := d.one(key)
	if err != nil || doc == nil {
		return "", false, err
	}
	return doc.Body, true, nil
}

func (d tableDocs) list(prefix string) (map[string]string, error) {
	docs, err := d.all(prefix)
	if err != nil {
		return nil, err
	}
	out := make(map[string]string, len(docs))
	for _, doc := range docs {
		out[doc.Key] = doc.Body
	}
	return out, nil
}

func hasAnyPrefix(k string, prefixes []string) bool {
	for _, p := range prefixes {
		if strings.HasPrefix(k, p) {
			return true
		}
	}
	return false
}
