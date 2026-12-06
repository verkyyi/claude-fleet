package api

import (
	"fmt"
	"go/ast"
	"go/parser"
	"go/token"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"testing"
)

// TestCredCoreSeam holds the boundary of the credential gateway core
// (docs/dev/CRED-GATEWAY.md, P1 ①). Hub code reaches the core through
// Server.cred() (cred_core.go) and the hub/credgate package. Three ways still
// go around it, and every place that does is listed below with its count:
//
//	vault — reads the Server.Vault field (outside cred_core.go)
//	imp   — imports hub/credvault itself
//	store — calls a *store.Store method defined in a core store file
//	        (coreStoreFiles) as <x>.Store.<Method>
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
			fmt.Fprintf(&sb, "\t%-36s {Vault: %d, Imp: %d, Store: %d},\n", strconv.Quote(f)+":", b.Vault, b.Imp, b.Store)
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

type credBypass struct{ Vault, Imp, Store int }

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
	"usage_silent.go",         // pool_usage read for the silence alert
}

// notCoreStoreMethods live in a core store file but read a hub table: the
// ledger stamps a work lease's repo/issue (fleet_leases, hub-owned) onto a
// usage row. CRED-GATEWAY.md «声明» replaces it with the pass's task claim.
var notCoreStoreMethods = map[string]bool{"LeaseForWorker": true}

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
	// (a) The core's own logic, still living in hub/api: moves behind Core
	//     (into the core package) in ②/③ — its table reads become the core's
	//     store interface.
	"admin_subs.go":                {Vault: 0, Imp: 0, Store: 4},
	"fleet_bedrock_fallback.go":    {Vault: 0, Imp: 0, Store: 2},
	"fleet_capacity_admin.go":      {Vault: 0, Imp: 0, Store: 6},
	"fleet_capacity_node.go":       {Vault: 0, Imp: 0, Store: 2},
	"fleet_credential_quota.go":    {Vault: 0, Imp: 0, Store: 3},
	"fleet_credproxy.go":           {Vault: 0, Imp: 0, Store: 11},
	"fleet_credproxy_affinity.go":  {Vault: 0, Imp: 0, Store: 1},
	"fleet_credproxy_capacity.go":  {Vault: 0, Imp: 0, Store: 1},
	"fleet_credproxy_limits.go":    {Vault: 0, Imp: 0, Store: 4},
	"fleet_credproxy_selection.go": {Vault: 0, Imp: 0, Store: 4},
	"fleet_creds.go":               {Vault: 0, Imp: 0, Store: 20},
	"fleet_hub_quota.go":           {Vault: 0, Imp: 0, Store: 3},
	"fleet_node_pool.go":           {Vault: 0, Imp: 0, Store: 1},
	"fleet_node_pool_quota.go":     {Vault: 0, Imp: 0, Store: 5},
	"fleet_person_budget.go":       {Vault: 0, Imp: 0, Store: 5},
	"fleet_relay_cred.go":          {Vault: 0, Imp: 0, Store: 2},
	"fleet_relay_frl2.go":          {Vault: 0, Imp: 0, Store: 1},
	"fleet_session_cred.go":        {Vault: 0, Imp: 0, Store: 12},
	"fleet_session_cred_target.go": {Vault: 0, Imp: 0, Store: 1},
	"me_subs.go":                   {Vault: 0, Imp: 0, Store: 8},
	"pool_reauth.go":               {Vault: 0, Imp: 0, Store: 8},
	"svc_creds.go":                 {Vault: 0, Imp: 0, Store: 2},
	"svc_pass.go":                  {Vault: 0, Imp: 0, Store: 3},
	"svc_usage.go":                 {Vault: 0, Imp: 0, Store: 4},

	// (b) Hub code that reaches into the core's tables: becomes a Core call
	//     (or a claim the hub sends) in ②/③. server.go's one is the Vault
	//     field itself, which becomes a Core in ③.
	"admin_emergency.go":         {Vault: 0, Imp: 0, Store: 2},
	"admin_orgs.go":              {Vault: 0, Imp: 0, Store: 3},
	"admin_pages.go":             {Vault: 0, Imp: 0, Store: 1},
	"admin_people.go":            {Vault: 0, Imp: 0, Store: 2},
	"admin_usage.go":             {Vault: 0, Imp: 0, Store: 1},
	"admin_views.go":             {Vault: 0, Imp: 0, Store: 1},
	"console_ticket.go":          {Vault: 0, Imp: 0, Store: 1},
	"fleet.go":                   {Vault: 0, Imp: 0, Store: 1},
	"fleet_cred_policy.go":       {Vault: 0, Imp: 0, Store: 5},
	"fleet_join.go":              {Vault: 0, Imp: 0, Store: 1},
	"fleet_member_limits.go":     {Vault: 0, Imp: 0, Store: 3},
	"fleet_node_agents.go":       {Vault: 0, Imp: 0, Store: 1},
	"fleet_node_revoke.go":       {Vault: 0, Imp: 0, Store: 1},
	"fleet_pool_usage_silent.go": {Vault: 0, Imp: 0, Store: 1},
	"fleet_recycle.go":           {Vault: 0, Imp: 0, Store: 2},
	"fleet_trial_cred.go":        {Vault: 0, Imp: 0, Store: 1},
	"fleet_trial_sources.go":     {Vault: 0, Imp: 0, Store: 2},
	"fleet_trial_spend.go":       {Vault: 0, Imp: 0, Store: 2},
	"fleet_usage_silent.go":      {Vault: 0, Imp: 0, Store: 1},
	"fleet_working_limit.go":     {Vault: 0, Imp: 0, Store: 2},
	"me_quota.go":                {Vault: 0, Imp: 0, Store: 1},
	"me_usage.go":                {Vault: 0, Imp: 0, Store: 1},
	"node_identity.go":           {Vault: 0, Imp: 0, Store: 2},
	"server.go":                  {Vault: 1, Imp: 0, Store: 0},
	"svc_runner.go":              {Vault: 0, Imp: 0, Store: 3},
	"task_runner.go":             {Vault: 0, Imp: 0, Store: 3},

	// (c) Not the core: the hub's own sealing (chat mirror, LivePage key,
	//     trial conversation) borrowing the vault's key through SealPerson /
	//     OpenPerson. Before ③ the hub gets a sealing key of its own and these
	//     stop reading Server.Vault.
	"chat_mirror.go":             {Vault: 6, Imp: 0, Store: 0},
	"chat_view.go":               {Vault: 2, Imp: 0, Store: 0},
	"fleet_schedule_delivery.go": {Vault: 3, Imp: 0, Store: 0},
	"fleet_trial_livepage.go":    {Vault: 3, Imp: 0, Store: 0},
	"fleet_try_slot.go":          {Vault: 6, Imp: 0, Store: 0},
}
