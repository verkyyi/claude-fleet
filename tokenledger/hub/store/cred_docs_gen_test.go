package store

import (
	"go/ast"
	"go/parser"
	"go/token"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"testing"
)

// credDocsBumps are the calls that wake the pusher, move CredDocsGen and (a
// remote hub) the documents' version. settingsChanged is not one: it drops
// the settings cache only; settingWritten goes by the key (a quiet one moves
// nothing).
var credDocsBumps = map[string]bool{"settingWritten": true, "identityChanged": true,
	"credDocsChanged": true, "TouchCredDocs": true, "TouchIdentity": true, "TouchSettings": true}

// credDocsExempt are writes of those tables that need not wake the pusher,
// by "function table" ("function *" for a table named at run time), each with
// why. A function not listed must wake it at its top level — a bump inside a
// branch does not count — or be reached only from functions that do.
var credDocsExempt = map[string]string{
	// at open, before any hub pushes anything
	"ensureFleetAccounts fleet_accounts": "open (schema and the restart's own clean-up, before any push)",
	"EnsureNodes fleet_settings":         "open (schema and defaults, before any push)",
	// the repo owner's task selection (task-authority:owner:*): no pushed document reads it
	"saveOwnerAuthority fleet_settings": "task-authority:owner:<owner> is read by task placement only, never by CredPushDocs",
	"migrate *":                         "open", "backfillEnrolledUser endpoints": "open", "bootstrapOrgs hub_orgs": "open",
	"bootstrapOrgs hub_pools": "open", "memberLimitsTokens fleet_settings": "open (migration)",
	"removePoolMoveWhenFull fleet_settings": "open (migration)", "removeSpotNodes fleet_settings": "open (migration)",
	"removeCompanyBusiness fleet_settings": "open (migration)",
	// columns the documents do not read (endpoints: id, trust, enrolled_host/user via EndpointTrustOf)
	"RotateEndpointToken endpoints":     "endpoints.token_hash",
	"EndReissueGrace endpoints":         "endpoints' reissue grace",
	"RecordAttribution endpoints":       "endpoints' attribution",
	"RecordLimitsUnavailable endpoints": "endpoints' limits note",
	"SetEndpointTeam endpoints":         "endpoints.team",
	"MergeAccount endpoints":            "endpoints.account_uuid",
	"MergeAccount *":                    "account_uuid columns of usage tables (none the documents read)",
	"TouchHubUser hub_users":            "hub_users.login / last_seen (PersonOrg reads the org)",
	"TouchHubPrincipal hub_users":       "hub_users.login / last_seen (PersonOrg reads the org)",
	"TouchSvcToken svc_tokens":          "svc_tokens.last_used (a service's document reads the prefix, expiry and revocation)",
	// the stamp wakes it only when a row changed (identityChanged inside `if n > 0`): a beat that stamps nothing is no change
	"NodeHeartbeat endpoints": "identityChanged when the enrolled host / login stamp moved a row",
	// a trial's document reads its existence and whether it converted; these are its queue's bookkeeping
	"BeatTrial fleet_trials": "trial heartbeat", "TouchTrial fleet_trials": "trial last-seen",
	"CountTrialMsg fleet_trials": "trial message count", "UncountTrialMsg fleet_trials": "trial message count",
	"RecordTrialTiming fleet_trials": "trial timings", "SetTrialQueueReason fleet_trials": "trial queue note",
	// the core's own tables, named by a variable (credgate_policies / credgate_budgets): not the hub's documents
	"putCredgateDoc *": "the core's pushed-document tables", "deleteCredgateDoc *": "the core's pushed-document tables", "PruneCredgateTombstones *": "the core's pushed-document tables",
	"BumpCredgateDoc *": "the core's pushed-document tables (same text, version raised)",
	"CredgateRekey *":   "the core's tables (a rekey on the core)",
	// helpers whose table is the caller's (and whose callers are held instead)
	"updateIgnoreAccount *": "builds a statement, writes nothing",
	"hubSealedQuery *":      "builds a statement for the hub's own sealed blobs (store.HubSealedTables: chat copies, LivePage keys, trial conversations), none a document the core reads",
	"claimWrites *":         "the writer lock: DELETE … WHERE 0 deletes nothing",
	"MoveDatabase *":        "`ccquota db migrate`: an offline copy into another database, the hub stopped",
	"applyCredMove *":       "`ccquota credgate migrate`: the core's own tables only (store.CredMoveTables), none the documents read",
	// open-time migrations
	"migrate endpoints": "open", "removeCompanyBusiness endpoints": "open (migration)", "bootstrapOrgs hub_users": "open",
	// conditional, like NodeHeartbeat: stampPlan → identityChanged only when the first report stamps the enrolled host / login
	"TouchEndpoint endpoints":     "identityChanged (deferred) when stampPlan stamps the enrollment; the rest are columns the documents do not read",
	"touchFleetVersion endpoints": "endpoints.fleet_* (the login's claude-fleet reading)",
}

var writeRE = regexp.MustCompile(`(?is)\b(?:INSERT\s+(?:OR\s+\w+\s+)?INTO|UPDATE|DELETE\s+FROM|REPLACE\s+INTO)\s+([a-z_][a-z0-9_]*)`)

// dynWriteRE is a write whose table is spliced in: the literal ends right
// where the table's name would be.
var dynWriteRE = regexp.MustCompile(`(?is)\b(?:INSERT\s+(?:OR\s+\w+\s+)?INTO|UPDATE|DELETE\s+FROM|REPLACE\s+INTO)\s*$`)

// TestCredDocsWritesWakeThePusher (BREAK-IT credgate-push-lag): every store
// function that writes a table the pushed documents are made from wakes a
// remote hub's pusher — at its top level, or every function in this package
// that calls it does — so a remote core hears of the write in milliseconds,
// not at the next reconcile (api RunCredPush). A write whose table is named at
// run time is held the same way ("function *"). A new writer that forgets is
// red here; an exemption names its function and table and says why.
func TestCredDocsWritesWakeThePusher(t *testing.T) {
	tables := map[string]bool{}
	for _, tb := range CredDocTables {
		tables[tb] = true
	}
	files, _ := filepath.Glob("*.go")
	fset := token.NewFileSet()
	type fn struct {
		writes []string // tables, "*" for one named at run time
		bumps  bool     // a bump among the body's own statements
		calls  map[string]bool
		pos    string
	}
	isBump := func(e ast.Expr) bool {
		c, ok := e.(*ast.CallExpr)
		if !ok {
			return false
		}
		switch f := c.Fun.(type) {
		case *ast.Ident:
			return credDocsBumps[f.Name]
		case *ast.SelectorExpr:
			return credDocsBumps[f.Sel.Name]
		}
		return false
	}
	fns := map[string]*fn{}
	for _, f := range files {
		if strings.HasSuffix(f, "_test.go") {
			continue
		}
		src, err := os.ReadFile(f)
		if err != nil {
			t.Fatal(err)
		}
		file, err := parser.ParseFile(fset, f, src, 0)
		if err != nil {
			t.Fatal(err)
		}
		for _, d := range file.Decls {
			fd, ok := d.(*ast.FuncDecl)
			if !ok || fd.Body == nil {
				continue
			}
			x := &fn{calls: map[string]bool{}, pos: fset.Position(fd.Pos()).String()}
			for _, st := range fd.Body.List { // the top level only
				switch v := st.(type) {
				case *ast.DeferStmt:
					x.bumps = x.bumps || isBump(v.Call)
				case *ast.ExprStmt:
					x.bumps = x.bumps || isBump(v.X)
				}
			}
			ast.Inspect(fd.Body, func(n ast.Node) bool {
				switch v := n.(type) {
				case *ast.BinaryExpr:
					if v.Op == token.ADD {
						if lit, ok := v.X.(*ast.BasicLit); ok && lit.Kind == token.STRING {
							if s, err := strconv.Unquote(lit.Value); err == nil && dynWriteRE.MatchString(s) {
								x.writes = append(x.writes, "*")
							}
						}
					}
				case *ast.BasicLit:
					if v.Kind == token.STRING {
						if s, err := strconv.Unquote(v.Value); err == nil {
							for _, m := range writeRE.FindAllStringSubmatch(s, -1) {
								if tables[strings.ToLower(m[1])] {
									x.writes = append(x.writes, strings.ToLower(m[1]))
								}
							}
						}
					}
				case *ast.CallExpr:
					name := ""
					switch f := v.Fun.(type) {
					case *ast.Ident:
						name = f.Name
					case *ast.SelectorExpr:
						name = f.Sel.Name
					}
					if name != "" {
						x.calls[name] = true
					}
				}
				return true
			})
			name := fd.Name.Name
			if prev, ok := fns[name]; ok { // same name on two receivers: be strict, keep both conditions
				x.writes = append(x.writes, prev.writes...)
				x.bumps = x.bumps && prev.bumps
				for c := range prev.calls {
					x.calls[c] = true
				}
			}
			fns[name] = x
		}
	}
	callers := map[string][]string{}
	for name, x := range fns {
		for c := range x.calls {
			if c != name {
				callers[c] = append(callers[c], name)
			}
		}
	}
	var covered func(name, table string, seen map[string]bool) bool
	covered = func(name, table string, seen map[string]bool) bool {
		x := fns[name]
		if x == nil {
			return false
		}
		if x.bumps || credDocsExempt[name+" "+table] != "" {
			return true
		}
		if seen[name] {
			return true // a cycle: decided by the rest of its callers
		}
		seen[name] = true
		cs := callers[name]
		if len(cs) == 0 || ast.IsExported(name) {
			return false // reached from outside this package: it must wake the pusher itself
		}
		for _, c := range cs {
			if !covered(c, table, seen) {
				return false
			}
		}
		return true
	}
	var bad []string
	for name, x := range fns {
		for _, tb := range uniq(x.writes) {
			if !covered(name, tb, map[string]bool{}) {
				what := tb
				if tb == "*" {
					what = "a table named at run time"
				}
				bad = append(bad, x.pos+" "+name+" writes "+what+" without waking the pusher")
			}
		}
	}
	sort.Strings(bad)
	for _, b := range bad {
		t.Error(b)
	}
	for k := range credDocsExempt {
		name, _, _ := strings.Cut(k, " ")
		if fns[name] == nil {
			t.Errorf("credDocsExempt names %q, which is no function here any more", k)
		}
	}
}

func uniq(in []string) []string {
	seen := map[string]bool{}
	var out []string
	for _, s := range in {
		if !seen[s] {
			seen[s] = true
			out = append(out, s)
		}
	}
	sort.Strings(out)
	return out
}
