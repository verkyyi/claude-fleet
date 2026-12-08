package api

import (
	"fmt"
	"go/ast"
	"go/parser"
	"go/token"
	"os"
	"path/filepath"
	"reflect"
	"sort"
	"strconv"
	"strings"
	"testing"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// TestCredCoreSeam holds the boundary of the credential gateway core
// (docs/dev/CRED-GATEWAY.md, P1 ①). Hub code reaches the core through
// Server.cred() (cred_core.go) and the hub/credgate package. Three ways still
// go around it, and every place that does is listed below with its count:
//
//	vault  — reads the Server.Vault field (outside cred_core.go)
//	imp    — imports hub/credvault itself
//	store  — calls a *store.Store method defined in a core store file
//	         (coreStoreFiles) as <x>.Store.<Method>
//	cstore — calls the core's storage interface, s.credStore() (P1 ②): the
//	         core's own logic, through the core's own store, but still
//	         living in hub/api — moved into the core in ③
//
// A file not on the list, or a count above or below the list's, fails: a new
// bypass is refused, and a removed one must be struck off so the list only
// ever shrinks. Steps ②–④ of P1 empty it. Regenerate the table after a
// deliberate change with
//
//	CRED_CORE_GUARD_PRINT=1 go test ./api -run TestCredCoreSeam
//
// Limits (documented in CRED-GATEWAY.md «守卫»): a *store.Store held in a local
// variable and called as st.<Method> is not seen; the check is syntactic.
func TestCredCoreSeam(t *testing.T) {
	core := coreStoreMethods(t)
	got := map[string]credBypass{}
	files, err := filepath.Glob("*.go")
	if err != nil {
		t.Fatal(err)
	}
	fset := token.NewFileSet()
	for _, f := range files {
		if strings.HasSuffix(f, "_test.go") || f == "cred_core.go" {
			continue
		}
		af, err := parser.ParseFile(fset, f, nil, parser.SkipObjectResolution)
		if err != nil {
			t.Fatal(err)
		}
		var b credBypass
		for _, im := range af.Imports {
			if p, _ := strconv.Unquote(im.Path.Value); strings.HasSuffix(p, "/tokenledger/hub/credvault") {
				b.Imp++
			}
		}
		ast.Inspect(af, func(n ast.Node) bool {
			sel, ok := n.(*ast.SelectorExpr)
			if !ok {
				return true
			}
			if sel.Sel.Name == "Vault" {
				b.Vault++
			}
			if inner, ok := sel.X.(*ast.SelectorExpr); ok && inner.Sel.Name == "Store" && core[sel.Sel.Name] {
				b.Store++
			}
			if sel.Sel.Name == "credStore" {
				b.CStore++
			}
			return true
		})
		if b != (credBypass{}) {
			got[f] = b
		}
	}
	if os.Getenv("CRED_CORE_GUARD_PRINT") != "" {
		names := make([]string, 0, len(got))
		for f := range got {
			names = append(names, f)
		}
		sort.Strings(names)
		var sb strings.Builder
		for _, f := range names {
			b := got[f]
			var parts []string
			for _, c := range []struct {
				n string
				v int
			}{{"Vault", b.Vault}, {"Imp", b.Imp}, {"Store", b.Store}, {"CStore", b.CStore}} {
				if c.v != 0 {
					parts = append(parts, fmt.Sprintf("%s: %d", c.n, c.v))
				}
			}
			fmt.Fprintf(&sb, "\t%-36s {%s},\n", strconv.Quote(f)+":", strings.Join(parts, ", "))
		}
		t.Logf("current bypasses:\n%s", sb.String())
	}
	for f, b := range got {
		want, listed := credCoreExempt[f]
		switch {
		case !listed:
			t.Errorf("%s reaches the credential core around the seam (%+v): go through s.cred() / hub/credgate (docs/dev/CRED-GATEWAY.md)", f, b)
		case b != want:
			t.Errorf("%s: bypasses %+v, the exemption list says %+v — a new one goes through s.cred(); a removed one is struck off the list", f, b, want)
		}
	}
	for f := range credCoreExempt {
		if _, ok := got[f]; !ok {
			t.Errorf("%s no longer bypasses the core: strike it off credCoreExempt", f)
		}
	}
}

type credBypass struct{ Vault, Imp, Store, CStore int }

// coreStoreFiles are the hub/store files whose tables the credential gateway
// core owns (docs/dev/CRED-GATEWAY.md «边界·表»). Every exported *Store method
// defined in one of them counts as the core's.
var coreStoreFiles = []string{
	"credential_quota.go",     // fleet_credential_quota
	"fleet_codex_affinity.go", // fleet_codex_affinity
	"fleet_cred_key.go",       // fleet_cred_key
	"fleet_creds.go",          // fleet_credentials · fleet_cred_audit · fleet_cred_revocations · fleet_pool_login_used
	"fleet_person_usage.go",   // fleet_person_usage
	"fleet_session_binds.go",  // fleet_session_binds
	"fleet_session_creds.go",  // fleet_session_creds
	"plans_capacity.go",       // subscription_capacity_head · _revisions
	"pool_usage.go",           // pool_usage
	"svc_usage.go",            // pool_usage read per service / tenant
	// usage_silent.go left the list in P1 ②: its one method, LastUsageAt,
	// reads usage_hourly — the hub's session-record ledger, not the core's.
}

// notCoreStoreMethods live in a core store file but read a hub table, so
// they are not in the core's Store interface (CRED-GATEWAY.md §7 ②):
//
//	LeaseForWorker          fleet_leases — the ledger stamps a work lease's
//	                        repo/issue; «声明» replaces it with the task claim
//	PrincipalForLogin,      fleet_accounts — who a node login is; the hub
//	PrincipalForNodeLogin   answers it and puts it in the claims (sub)
//	SvcRunByKey,            svc_runs — a service's runs, the hub's runner
//	SvcRunsEnded
var notCoreStoreMethods = map[string]bool{
	"LeaseForWorker":        true,
	"PrincipalForLogin":     true,
	"PrincipalForNodeLogin": true,
	"SvcRunByKey":           true,
	"SvcRunsEnded":          true,
}

// TestCredCoreStoreCovers holds the core's Store interface to the list: every
// core store method the seam counts is a method of credgate.Store, with the
// same signature as *store.Store's (P1 ②) — so a call moved from s.Store to
// s.credStore() runs the very same method.
func TestCredCoreStoreCovers(t *testing.T) {
	iface := reflect.TypeOf((*credgate.Store)(nil)).Elem()
	impl := reflect.TypeOf((*store.Store)(nil))
	for m := range coreStoreMethods(t) {
		im, ok := iface.MethodByName(m)
		if !ok {
			t.Errorf("credgate.Store lacks %s, a method of a core store file: add it (or, if it reads a hub table, list it in notCoreStoreMethods)", m)
			continue
		}
		sm, _ := impl.MethodByName(m)
		// the struct method's type carries its receiver first
		in := make([]reflect.Type, 0, sm.Type.NumIn()-1)
		for i := 1; i < sm.Type.NumIn(); i++ {
			in = append(in, sm.Type.In(i))
		}
		out := make([]reflect.Type, 0, sm.Type.NumOut())
		for i := 0; i < sm.Type.NumOut(); i++ {
			out = append(out, sm.Type.Out(i))
		}
		if want := reflect.FuncOf(in, out, sm.Type.IsVariadic()); im.Type != want {
			t.Errorf("credgate.Store.%s is %v, *store.Store's is %v", m, im.Type, want)
		}
	}
}

func coreStoreMethods(t *testing.T) map[string]bool {
	t.Helper()
	out := map[string]bool{}
	fset := token.NewFileSet()
	for _, f := range coreStoreFiles {
		af, err := parser.ParseFile(fset, filepath.Join("..", "store", f), nil, parser.SkipObjectResolution)
		if err != nil {
			t.Fatalf("core store file %s: %v", f, err)
		}
		for _, d := range af.Decls {
			fn, ok := d.(*ast.FuncDecl)
			if !ok || fn.Recv == nil || len(fn.Recv.List) != 1 || !fn.Name.IsExported() {
				continue
			}
			if star, ok := fn.Recv.List[0].Type.(*ast.StarExpr); ok {
				if id, ok := star.X.(*ast.Ident); ok && id.Name == "Store" && !notCoreStoreMethods[fn.Name.Name] {
					out[fn.Name.Name] = true
				}
			}
		}
	}
	if len(out) == 0 {
		t.Fatal("no core store methods found: coreStoreFiles is stale")
	}
	return out
}

// credCoreExempt is every place that still bypasses the seam, in three
// groups (CRED-GATEWAY.md «豁免名单»). Steps ②–④ empty it; a file is struck off
// when its count reaches zero.
var credCoreExempt = map[string]credBypass{
	// (a) The core's own logic, still living in hub/api. ③a moved the
	//     session pick, the Codex chooser, affinity, resolve / rebind / bind,
	//     the pass codec and its mint / renew / revoke / list / inspect, the
	//     capacity catalog and the preflight into hub/credgate (Core); what is
	//     left each waits on something ③a does not build (CRED-GATEWAY.md §7
	//     ③b, «③a 留下的»). Its table reads go through the core's storage
	//     interface (CStore, s.credStore()); svc_usage.go's other two read
	//     svc_runs, a hub table (notCoreStoreMethods).
	"admin_subs.go":             {CStore: 4},  // login flows (§2.16) → ③b
	"fleet_bedrock_fallback.go": {CStore: 2},  // caller record (§8 #10); its budget fails closed
	"fleet_capacity_node.go":    {CStore: 2},  // node readings: the readings table's source column → ③b
	"fleet_credential_quota.go": {CStore: 1},  // the effective quota view joins hub readings
	"fleet_creds.go":            {CStore: 20}, // node lease / manifest: trust, compute, credsep gates (§2.9) → ③b
	"fleet_hub_quota.go":        {CStore: 3},  // hub-read upstream quota: readings source → ③b
	"fleet_node_pool.go":        {CStore: 1},  // node connection
	"fleet_node_pool_quota.go":  {CStore: 5},  // /v1/node/usage readings (REFRESH_VIA=node) → ③b
	"fleet_person_budget.go":    {CStore: 5},  // budget rules: pushed to the core in ③b
	"fleet_relay_cred.go":       {CStore: 2},  // relay pass (§2.17) → ③b
	"fleet_relay_frl2.go":       {CStore: 1},  // relay pass (§2.17) → ③b
	"me_subs.go":                {CStore: 8},  // login flows (§2.16) → ③b
	"pool_reauth.go":            {CStore: 8},  // login flows (§2.16) → ③b
	"svc_creds.go":              {CStore: 2},  // service passes, replaced (§6)
	"svc_pass.go":               {CStore: 3},  // service passes, replaced (§6)
	"svc_usage.go":              {CStore: 2},  // service usage: budget push → ③b

	// (b) Hub code that reaches into the core's tables: becomes a Core call
	//     (or a claim the hub sends) in ③/④ — never s.credStore(). server.go's
	//     one is the Vault field itself, which becomes a Core in ③.
	"admin_emergency.go":         {Store: 2},
	"admin_orgs.go":              {Store: 3},
	"admin_pages.go":             {Store: 1},
	"admin_people.go":            {Store: 2},
	"admin_usage.go":             {Store: 1},
	"admin_views.go":             {Store: 1},
	"console_ticket.go":          {Store: 1},
	"fleet.go":                   {Store: 1},
	"fleet_cred_policy.go":       {Store: 5},
	"fleet_member_limits.go":     {Store: 2},
	"fleet_node_agents.go":       {Store: 1},
	"fleet_node_revoke.go":       {Store: 1},
	"fleet_pool_usage_silent.go": {Store: 1},
	"fleet_recycle.go":           {Store: 2},
	"fleet_trial_cred.go":        {Store: 1},
	"fleet_trial_sources.go":     {Store: 2},
	"fleet_trial_spend.go":       {Store: 2},
	"me_quota.go":                {Store: 1},
	"me_usage.go":                {Store: 1},
	"server.go":                  {Vault: 1},
	"svc_runner.go":              {Store: 3},
	"task_runner.go":             {Store: 3},

	// (c) Not the core: the hub's own sealing (chat mirror, LivePage key,
	//     trial conversation) borrowing the vault's key through SealPerson /
	//     OpenPerson. Before ③ the hub gets a sealing key of its own and these
	//     stop reading Server.Vault.
	"chat_mirror.go":             {Vault: 6},
	"chat_view.go":               {Vault: 2},
	"fleet_schedule_delivery.go": {Vault: 3},
	"fleet_trial_livepage.go":    {Vault: 3},
	"fleet_try_slot.go":          {Vault: 6},
}
