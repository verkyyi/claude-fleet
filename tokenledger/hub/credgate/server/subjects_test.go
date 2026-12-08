package server

import (
	"encoding/json"
	"go/ast"
	"go/parser"
	"go/token"
	"net/http"
	"reflect"
	"sort"
	"strings"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
)

// narrowAllowed is the routes a caller short of the full range may call,
// written out HERE and not read from the server: a route added to the
// server's list without this test changing reds below.
var narrowAllowed = []string{
	"/v1/gw/leases/account", "/v1/gw/leases/identified", "/v1/gw/leases/probe",
	"/v1/gw/passes", "/v1/gw/passes/on", "/v1/gw/passes/parse", "/v1/gw/passes/pub",
	"/v1/gw/passes/pub-prev", "/v1/gw/passes/verify", "/v1/gw/state/locked",
	// ⑤a: a service's own budget standing (ownBudgetDocs — TestNarrowEvalBudgets)
	"/v1/gw/budgets/state",
	// ⑤a: the central proxy's four callbacks (scope proxy, signed; what the
	// pass in the body names — TestProxyKeyAndOnePass)
	"/v1/fleet/credproxy/fallback", "/v1/fleet/credproxy/rebind",
	"/v1/fleet/credproxy/resolve", "/v1/fleet/credproxy/usage",
}

// TestNarrowCallerRefused (③c security review, round 2): every path the
// server registers — every /v1/gw/ route and the proxy's callbacks — refuses a
// key that holds every scope but not the full range, unless the path is on
// narrowAllowed; the full range passes the same gate.
func TestNarrowCallerRefused(t *testing.T) {
	r := newRig(t)
	narrow := r.caller(t, "narrow", credgate.AllScopes, []string{"p:gh:1", "m:gh:1", "org:gh:1", "svc:narrow"}, nil)
	full := r.caller(t, "full", credgate.AllScopes, credgate.FullRangeSubjects, nil)
	allowed := map[string]bool{}
	for _, p := range narrowAllowed {
		allowed[p] = true
	}
	var listed []string
	for name := range narrowRoutes {
		rt, ok := credgate.RouteOf(name)
		if !ok {
			t.Fatalf("narrowRoutes names %s, which no route carries", name)
		}
		listed = append(listed, rt.Path)
	}
	listed = append(listed, ProxyCallbacks...)
	sort.Strings(listed)
	if want := append([]string(nil), narrowAllowed...); strings.Join(listed, " ") != strings.Join(sortStrings(want), " ") {
		t.Fatalf("the server lets a narrow caller onto %v; this test allows %v", listed, want)
	}
	cl := credgate.Claims{Sub: "gh:1"}
	seen := 0
	for _, p := range r.srv.Patterns() {
		switch {
		case p == "/healthz" || p == "/version":
			continue
		case strings.HasPrefix(p, "/v1/gw/"):
			seen++
			st, m := r.do(t, narrow, req{path: p, cl: cl})
			if allowed[p] {
				if m["code"] == FullRangeOnly {
					t.Errorf("%s is on the narrow list and was refused as full-range only", p)
				}
				continue
			}
			if st != http.StatusForbidden || m["code"] != FullRangeOnly {
				t.Errorf("%s from a narrow key: %d %v; want 403 %s", p, st, m, FullRangeOnly)
			}
			if st, m := r.do(t, full, req{path: p, cl: cl}); st == http.StatusForbidden && m["code"] == FullRangeOnly {
				t.Errorf("%s refused the full range", p)
			}
		default:
			// a proxy callback (⑤a): open to a narrow key holding the proxy
			// scope, signed — it must be on narrowAllowed — and to the full
			// range the same way; unsigned, to neither
			if !allowed[p] {
				t.Errorf("%s is served and not on narrowAllowed", p)
			}
			for name, w := range map[string]who{"narrow": narrow, "full": full} {
				// signed, through every gate to the handler: an empty body is
				// its own 400, never a gate's refusal
				if st, m := r.proxyPost(t, w, p, map[string]any{}, true); st != http.StatusBadRequest || m["code"] != nil {
					t.Errorf("%s from the %s key, signed: %d %v; want the handler's 400", p, name, st, m)
				}
				if st, m := r.proxyPost(t, w, p, map[string]any{}, false); st != http.StatusUnauthorized || m["code"] != "claims_missing" {
					t.Errorf("%s from the %s key, unsigned: %d %v; want 401 claims_missing", p, name, st, m)
				}
			}
		}
	}
	if seen != len(credgate.Routes()) {
		t.Fatalf("saw %d gw paths, the wire table has %d", seen, len(credgate.Routes()))
	}
}

func sortStrings(s []string) []string { sort.Strings(s); return s }

// TestEmptySubjectClaims (round 2, item A): claims that name no person — even
// with policies:["c:<caller>"], which every caller may sign — are refused on
// the routes whose subject is the claims, by the full range too: an empty Sub
// on LeaseForMachine read every row.
func TestEmptySubjectClaims(t *testing.T) {
	r := newRig(t)
	full := r.caller(t, "hub", credgate.AllScopes, credgate.FullRangeSubjects, nil)
	for _, name := range []string{"LeaseForMachine", "MintPass", "Preflight"} {
		rt, _ := credgate.RouteOf(name)
		for _, cl := range []credgate.Claims{
			{},
			{Policies: []string{credgate.CallerSelf("hub")}, Trust: credgate.Trusted, Separated: true, Machine: "m1"},
		} {
			if st, m := r.do(t, full, req{path: rt.Path, cl: cl}); st != http.StatusForbidden || m["code"] != credgate.ClaimsSubject {
				t.Errorf("%s with claims %+v: %d %v; want 403 %s", name, cl, st, m, credgate.ClaimsSubject)
			}
		}
	}
}

// TestNowArguments (round 2, item C): the core answers every route on its
// own clock — the argument it replaces is exactly the parameter credgate.go
// names "now", on every Core method, and none on a method without one.
func TestNowArguments(t *testing.T) {
	f, err := parser.ParseFile(token.NewFileSet(), "../credgate.go", nil, 0)
	if err != nil {
		t.Fatal(err)
	}
	core := reflect.TypeOf((*credgate.Core)(nil)).Elem()
	checked := 0
	ast.Inspect(f, func(n ast.Node) bool {
		ts, ok := n.(*ast.TypeSpec)
		if !ok || ts.Name.Name != "Core" {
			return true
		}
		for _, m := range ts.Type.(*ast.InterfaceType).Methods.List {
			ft, ok := m.Type.(*ast.FuncType)
			if !ok || len(m.Names) == 0 {
				continue
			}
			name := m.Names[0].Name
			want, i := -1, 0
			for _, field := range ft.Params.List {
				names := field.Names
				if len(names) == 0 {
					i++
					continue
				}
				for _, id := range names {
					if id.Name == "now" {
						want = i
					}
					i++
				}
			}
			mm, ok := core.MethodByName(name)
			if !ok {
				t.Fatalf("Core.%s not found", name)
			}
			if got := nowIndex(name, mm.Type); got != want {
				t.Errorf("Core.%s: the core replaces argument %d with its clock; credgate.go's now is %d", name, got, want)
			}
			checked++
		}
		return false
	})
	if checked < 80 {
		t.Fatalf("only %d Core methods read", checked)
	}
}

// TestPushScope (③c security review, item 2, round 2): a pushed document is
// the full range's — a narrower caller, a service included, is refused before
// the key is read; a version past the core's clock by more than
// MaxVersionAhead is refused, so no push can lock a key for good.
func TestPushScope(t *testing.T) {
	r := newRig(t)
	writes := []string{credgate.ScopePolicyWrite, credgate.ScopeBudgetWrite}
	narrow := r.caller(t, "narrow", writes, []string{"p:gh:1"}, nil)
	space := r.caller(t, "space", append(writes, credgate.ScopePassSelf), []string{"svc:space", "svc:space/*"}, nil)
	full := r.caller(t, "full", writes, credgate.FullRangeSubjects, nil)
	put := func(w who, path, key string, version int64) (int, map[string]any) {
		b, _ := json.Marshal(credgate.WireRequest{Args: []json.RawMessage{mustJSON(t, PushDoc{Key: key, Body: "{}", Version: version})}})
		var cl credgate.Claims
		if w.id == "space" {
			cl.Sub = "svc:space" // a pass:self caller speaks as itself
		}
		return r.do(t, w, req{path: path, body: b, cl: cl})
	}
	pol, _ := credgate.RouteOf(credgate.GWPutPolicy)
	bud, _ := credgate.RouteOf(credgate.GWPutBudget)
	v := r.clk.now().UnixMicro()
	for _, c := range []struct {
		name   string
		w      who
		path   string
		key    string
		status int
		code   string
	}{
		{"its own person's policy from a narrow pusher", narrow, pol.Path, "p:gh:1", 403, FullRangeOnly},
		{"the mode from a narrow pusher", narrow, pol.Path, "mode", 403, FullRangeOnly},
		{"another person's budget", narrow, bud.Path, "p:gh:2", 403, FullRangeOnly},
		{"its own allowance", space, pol.Path, "p:svc:space", 403, FullRangeOnly},
		{"its own budget", space, bud.Path, "svc:space", 403, FullRangeOnly},
		{"the mode from the full range", full, pol.Path, "mode", 200, ""},
		{"a service's allowance from the full range", full, pol.Path, "p:svc:space", 200, ""},
	} {
		st, m := put(c.w, c.path, c.key, v)
		if st != c.status || (c.code != "" && m["code"] != c.code) || (c.code == "" && m["error"] != nil) {
			t.Errorf("%s: %d %v; want %d %s", c.name, st, m, c.status, c.code)
		}
	}
	ahead := r.clk.now().Add(MaxVersionAhead + time.Minute).UnixMicro()
	if st, m := put(full, pol.Path, "p:gh:3", ahead); st != 400 {
		t.Fatalf("a version past the core's clock: %d %v", st, m)
	}
	if st, m := put(full, pol.Path, "p:gh:3", r.clk.now().UnixMicro()); st != 200 || m["error"] != nil {
		t.Fatalf("the key is still writable: %d %v", st, m)
	}
}

func mustJSON(t *testing.T, v any) json.RawMessage {
	t.Helper()
	b, err := json.Marshal(v)
	if err != nil {
		t.Fatal(err)
	}
	return b
}
