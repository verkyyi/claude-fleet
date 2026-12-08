package api

import (
	"encoding/json"
	"strings"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credvault"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// mapDocs is pushed documents as a remote core holds them.
type mapDocs map[string]string

func (m mapDocs) one(k string) (string, bool, error) { v, ok := m[k]; return v, ok, nil }
func (m mapDocs) all(prefix string) (map[string]string, error) {
	out := map[string]string{}
	for k, v := range m {
		if strings.HasPrefix(k, prefix) {
			out[k] = v
		}
	}
	return out, nil
}
func (m mapDocs) Policy(k string) (string, bool, error)        { return m.one(k) }
func (m mapDocs) Policies(p string) (map[string]string, error) { return m.all(p) }
func (m mapDocs) Budget(k string) (string, bool, error)        { return m.one(k) }
func (m mapDocs) Budgets(p string) (map[string]string, error)  { return m.all(p) }

// pushedOf is the Hub a remote core would run with, over what this hub
// would push now (its ledger read through the hub's own core).
func pushedOf(t *testing.T, h *harness, cl *credgate.Claims) credgate.Hub {
	t.Helper()
	docs, err := h.srv.CredPushDocs(time.Now())
	if err != nil {
		t.Fatal(err)
	}
	for k, v := range docs.Policies {
		if strings.HasPrefix(k, credgate.PolicyPersonNS) || strings.HasPrefix(k, credgate.PolicyMachineNS) || k == credgate.PolicyModeKey {
			if !json.Valid([]byte(v)) {
				t.Fatalf("document %s is not JSON: %s", k, v)
			}
		}
	}
	return credgate.PushedHub(credgate.PushedHubDeps{Store: credgate.StoreOf(h.srv.Store), Policies: mapDocs(docs.Policies),
		Budgets: mapDocs(docs.Budgets), Limits: h.srv.Store, Claims: cl, Core: func() credgate.Core { return h.srv.cred() }})
}

func pushJSON(v any) string { b, _ := json.Marshal(v); return string(b) }

// TestPushedPolicyEquivalent (P1 ③c): for a matrix of settings — legacy and
// strict, machine and person lists (good, empty, broken, "*"), a trial's
// allowance and classes, a person's machine allowlist — the SourcePolicy and
// the machine verdict a remote core composes from the pushed documents are
// the hub's own, for every endpoint and person.
func TestPushedPolicyEquivalent(t *testing.T) {
	h, _, _ := policyRig(t)
	eps, err := h.srv.Store.ListEndpoints("")
	if err != nil || len(eps) == 0 {
		t.Fatal(eps, err)
	}
	set := func(k, v string) {
		t.Helper()
		if err := h.srv.Store.SetFleetSetting(k, v, time.Now()); err != nil {
			t.Fatal(err)
		}
	}
	const svc, trial = "svc:space", "p:trial-one"
	if _, err := h.srv.Store.CreateSvcPrincipal("space", []string{store.SvcPassIssue}, time.Now()); err != nil {
		t.Fatal(err)
	}
	principals := []string{"", pAlice, pBob, svc}
	scenarios := []map[string]string{
		{},
		{CredPolicyModeKey: "legacy"},
		{CredAllowNodePrefix + "mac-c": `["` + uuidGmail + `"]`},
		{CredAllowNodePrefix + "mac-c": `[]`, credUserKey(pAlice): `"*"`},
		{CredAllowNodePrefix + "mac-c": `"*"`, credUserKey(pBob): `["` + uuidCodex + `"]`},
		{credUserKey(pAlice): `not json`, CredPolicyModeKey: "legacy"},
		{credUserKey(svc): `["` + uuidCodex + `"]`},
		{MachineAllowUserPrefix + pAlice: `["mac-c"]`, MachineAllowUserPrefix + pBob: `["elsewhere"]`},
		{MachineAllowUserPrefix + pBob: `"*"`},
		{TrialCredAllowKey: `[]`, TrialSourcesKey: "byo"},
		{"own.paused." + pAlice + ".claude.own": "1"},
	}
	for i, sc := range scenarios {
		before, _ := h.srv.Store.FleetSettings()
		for k := range before {
			if strings.HasPrefix(k, "fleet.") || strings.HasPrefix(k, "own.") {
				set(k, "")
			}
		}
		for k, v := range sc {
			set(k, v)
		}
		ph := pushedOf(t, h, nil)
		for _, ep := range append([]string{"", taskRunnerEndpoint}, func() []string {
			var ids []string
			for _, e := range eps {
				ids = append(ids, e.ID)
			}
			return ids
		}()...) {
			for _, pid := range append(principals, trial) {
				want, err := h.srv.credPolicyFor(ep, pid)
				if err != nil {
					t.Fatal(err)
				}
				got, err := ph.SourcePolicy(ep, pid)
				if err != nil {
					t.Fatal(err)
				}
				if pushJSON(got) != pushJSON(want) {
					t.Fatalf("scenario %d, endpoint %q, %q:\npushed %s\nhub    %s", i, ep, pid, pushJSON(got), pushJSON(want))
				}
				for _, host := range []string{"mac-c", "elsewhere"} {
					wd, err := h.srv.machineDeniedFor(ep, host, pid)
					if err != nil {
						t.Fatal(err)
					}
					gd, err := ph.MachineDenied(ep, host, pid)
					if err != nil {
						t.Fatal(err)
					}
					if gd != wd {
						t.Fatalf("scenario %d, endpoint %q on %s, %q: machine pushed %q, hub %q", i, ep, host, pid, gd, wd)
					}
				}
			}
		}
	}
}

// TestPushedBudgetEquivalent: the budget verdict — over or not, the code,
// the line — a remote core gives from the pushed budget documents is the
// hub's own, for a person's windows, a trial's terms, an organization and a
// service with its tenants.
func TestPushedBudgetEquivalent(t *testing.T) {
	h, _, _ := policyRig(t)
	onList(t, h, pAlice, "alice")
	onList(t, h, pBob, "bob")
	if code, out := h.post(t, OrgsPath, map[string]any{"org_id": "acme"}); code != 200 {
		t.Fatal(code, out)
	}
	if code, out := h.post(t, OrgMembersPath, map[string]any{"principal": pBob, "org_id": "acme"}); code != 200 {
		t.Fatal(code, out)
	}
	const svc = "svc:space"
	if _, err := h.srv.Store.CreateSvcPrincipal("space", []string{store.SvcPassIssue}, time.Now()); err != nil {
		t.Fatal(err)
	}
	now := time.Now().UTC()
	// one now for both verdicts, the rows' own: a row at now−24h must not
	// cross a 10-minute window boundary between the hub's read and the core's
	h.srv.budgetNow = func() time.Time { return now }
	for i := 0; i < 20; i++ {
		at := now.Add(-time.Duration(i) * 3 * time.Hour)
		for _, u := range []store.PoolUsage{
			{Principal: pAlice, Provider: credvault.Claude, Account: "gmail", Model: "claude-opus-4-5", In: 400, Out: 40, Requests: 1, At: at},
			{Principal: pBob, Provider: credvault.Claude, Account: "gmail", Model: "claude-sonnet-4-5", In: 900, Out: 10, Requests: 1, At: at},
			{Principal: svc, Provider: credvault.Codex, Account: "default", Model: "gpt-5-codex", In: 300, Out: 3, Requests: 1,
				Tenant: []string{"", "t1", "t2"}[i%3], At: at},
		} {
			if err := h.srv.Store.AddPoolUsage(u); err != nil {
				t.Fatal(err)
			}
		}
	}
	rfc := func(t time.Time) string { return t.UTC().Format(time.RFC3339) }
	scenarios := []map[string]string{
		{},
		{PersonBudgetPrefix + pAlice: "5h=500"},
		{PersonBudgetPrefix + pAlice: "week=2k"},
		{PersonBudgetPrefix + pAlice: "5h=1M,week=1M"},
		{MemberLimitsPrefix + pAlice: "until=" + rfc(now.Add(-time.Hour))},
		{MemberLimitsPrefix + pAlice: "tokens=1000,since=" + rfc(now.Add(-48*time.Hour))},
		{MemberLimitsPrefix + pAlice: "usd=0.01,since=" + rfc(now.Add(-48*time.Hour))},
		{OrgBudgetPrefix + "acme": "5h=1k"},
		{OrgBudgetPrefix + "acme": "month=1M", PersonBudgetPrefix + pBob: "week=1k"},
		{SvcBudgetPrefix + "space": "day=1k"},
		{SvcTenantBudgetPrefix + "space": "day=500"},
		{SvcTenantBudgetPrefix + "space.t1": "week=100", SvcTenantBudgetPrefix + "space": "day=1M"},
	}
	for i, sc := range scenarios {
		before, _ := h.srv.Store.FleetSettings()
		for k := range before {
			if strings.HasPrefix(k, "fleet.") {
				_ = h.srv.Store.SetFleetSetting(k, "", time.Now())
			}
		}
		for k, v := range sc {
			if err := h.srv.Store.SetFleetSetting(k, v, time.Now()); err != nil {
				t.Fatal(err)
			}
		}
		ph := pushedOf(t, h, nil)
		for _, c := range []credgate.PassClaims{
			{Principal: pAlice}, {Principal: pBob}, {Principal: svc}, {Principal: svc, Tenant: "t1"}, {Principal: svc, Tenant: "t2"},
		} {
			wo, wc, wm := credHub{h.srv}.BudgetVerdict(&c)
			go_, gc, gm, err := credgate.PushedBudgetVerdict(ph, &c, now)
			if err != nil {
				t.Fatal(err)
			}
			if wo != go_ || wc != gc || wm != gm {
				t.Fatalf("scenario %d, %+v:\npushed %v %s %q\nhub    %v %s %q", i, c, go_, gc, gm, wo, wc, wm)
			}
		}
	}
}
