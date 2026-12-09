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

// credDocsBumps are the calls that move CredDocsGen.
var credDocsBumps = map[string]bool{"settingsChanged": true, "identityChanged": true, "settingsIdentityChanged": true,
	"credDocsChanged": true, "TouchCredDocs": true, "TouchIdentity": true, "TouchSettings": true}

// credDocsExempt are writers of those tables that need not move it, each
// with why.
var credDocsExempt = map[string]string{
	// at open, before the hub pushes anything
	"migrate": "open", "backfillEnrolledUser": "open", "bootstrapOrgs": "open",
	"memberLimitsTokens": "open (migration)", "removePoolMoveWhenFull": "open (migration)",
	"removeSpotNodes": "open (migration)", "removeCompanyBusiness": "open (migration)",
	// columns the documents do not read (endpoints: id, trust, enrolled_host/user via EndpointTrustOf)
	"RotateEndpointToken":     "endpoints.token_hash",
	"EndReissueGrace":         "endpoints' reissue grace",
	"RecordAttribution":       "endpoints' attribution",
	"RecordLimitsUnavailable": "endpoints' limits note",
	"SetEndpointTeam":         "endpoints.team",
	"MergeAccount":            "endpoints.account_uuid",
	"TouchHubUser":            "hub_users.login / last_seen (PersonOrg reads the org)",
	"TouchHubPrincipal":       "hub_users.login / last_seen (PersonOrg reads the org)",
	// a trial's document reads its existence and whether it converted; these are its queue's bookkeeping
	"BeatTrial": "trial heartbeat", "TouchTrial": "trial last-seen", "CountTrialMsg": "trial message count",
	"UncountTrialMsg": "trial message count", "RecordTrialTiming": "trial timings", "SetTrialQueueReason": "trial queue note",
}

var writeRE = regexp.MustCompile(`(?is)\b(?:INSERT\s+(?:OR\s+\w+\s+)?INTO|UPDATE|DELETE\s+FROM|REPLACE\s+INTO)\s+([a-z_][a-z0-9_]*)`)

// TestCredDocsWritesMoveTheGen (BREAK-IT credgate-push-lag): every store
// function that writes a table the pushed documents are made from moves
// CredDocsGen — itself, or every function in this package that calls it —
// so a remote core is told before the write is answered (api credPushAnyWrite)
// or at once after (RunCredPush). A new writer that forgets is red here.
func TestCredDocsWritesMoveTheGen(t *testing.T) {
	tables := map[string]bool{}
	for _, tb := range CredDocTables {
		tables[tb] = true
	}
	files, _ := filepath.Glob("*.go")
	fset := token.NewFileSet()
	type fn struct {
		writes []string
		bumps  bool
		calls  map[string]bool
		pos    string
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
			ast.Inspect(fd.Body, func(n ast.Node) bool {
				switch v := n.(type) {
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
					if credDocsBumps[name] {
						x.bumps = true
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
	var covered func(name string, seen map[string]bool) bool
	covered = func(name string, seen map[string]bool) bool {
		x := fns[name]
		if x == nil {
			return false
		}
		if x.bumps || credDocsExempt[name] != "" {
			return true
		}
		if seen[name] {
			return true // a cycle: decided by the rest of its callers
		}
		seen[name] = true
		cs := callers[name]
		if len(cs) == 0 || ast.IsExported(name) {
			return false // reached from outside this package: it must move the gen itself
		}
		for _, c := range cs {
			if !covered(c, seen) {
				return false
			}
		}
		return true
	}
	var bad []string
	for name, x := range fns {
		if len(x.writes) == 0 {
			continue
		}
		if !covered(name, map[string]bool{}) {
			bad = append(bad, x.pos+" "+name+" writes "+strings.Join(uniq(x.writes), ",")+" without moving CredDocsGen")
		}
	}
	sort.Strings(bad)
	for _, b := range bad {
		t.Error(b)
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
