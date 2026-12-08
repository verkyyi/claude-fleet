package server

import (
	"encoding/json"
	"reflect"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
)

// TestArgSubjectsCoverRoutes: every route says what its arguments name — a
// route added to the wire table and not here is refused (args_subject) and
// reds here first.
func TestArgSubjectsCoverRoutes(t *testing.T) {
	names := map[string]bool{}
	for _, rt := range credgate.Routes() {
		names[rt.Name] = true
		if _, ok := routeSubjects[rt.Name]; !ok {
			t.Errorf("route %s (%s): its arguments are not read for subjects (routeSubjects)", rt.Path, rt.Name)
		}
	}
	for n := range routeSubjects {
		if !names[n] {
			t.Errorf("routeSubjects names %s, which no route carries", n)
		}
	}
}

// fillArg is a value of t whose every string is s: the person, the owner,
// the machine — whatever the argument names, it names s.
func fillArg(t reflect.Type, s string, depth int) reflect.Value {
	v := reflect.New(t).Elem()
	if depth > 4 {
		return v
	}
	switch t.Kind() {
	case reflect.String:
		v.SetString(s)
	case reflect.Int, reflect.Int8, reflect.Int16, reflect.Int32, reflect.Int64:
		v.SetInt(1)
	case reflect.Uint, reflect.Uint8, reflect.Uint16, reflect.Uint32, reflect.Uint64:
		v.SetUint(1)
	case reflect.Float32, reflect.Float64:
		v.SetFloat(1)
	case reflect.Pointer:
		v.Set(reflect.New(t.Elem()))
		v.Elem().Set(fillArg(t.Elem(), s, depth+1))
	case reflect.Slice:
		if t.Elem().Kind() == reflect.Uint8 {
			v.SetBytes([]byte(s))
			break
		}
		v.Set(reflect.MakeSlice(t, 1, 1))
		v.Index(0).Set(fillArg(t.Elem(), s, depth+1))
	case reflect.Struct:
		if t == reflect.TypeOf(time.Time{}) {
			v.Set(reflect.ValueOf(time.Unix(1_800_000_000, 0).UTC()))
			break
		}
		for i := 0; i < t.NumField(); i++ {
			if f := t.Field(i); f.IsExported() && f.Type.Kind() != reflect.Func && f.Type.Kind() != reflect.Chan {
				v.Field(i).Set(fillArg(f.Type, s, depth+1))
			}
		}
	}
	return v
}

// routeArgsNaming is a route's arguments, each naming s: a Core method's by
// its signature (the context and the claims are not arguments), a server
// route's by hand.
func routeArgsNaming(t *testing.T, rt credgate.Route, s string) []byte {
	t.Helper()
	var args []any
	switch rt.Name {
	case credgate.GWPutPolicy, credgate.GWPutBudget:
		args = []any{PushDoc{Key: "p:" + s, Body: "{}", Version: 1}}
	case credgate.GWDeletePolicy, credgate.GWDeleteBudget:
		args = []any{"p:" + s, int64(1)}
	case credgate.GWRekey:
		args = []any{s, s}
	case credgate.GWPolicyKeys, credgate.GWBudgetKeys:
	case credgate.GWEvents, credgate.GWLedger:
		args = []any{int64(0), 10}
	case credgate.GWRevokeEndpoint:
		args = []any{s, "t", "t"}
	default:
		m, ok := reflect.TypeOf((*credgate.Core)(nil)).Elem().MethodByName(rt.Name)
		if !ok {
			t.Fatalf("route %s: no Core method", rt.Name)
		}
		for i := 0; i < m.Type.NumIn(); i++ {
			pt := m.Type.In(i)
			if pt == ctxType || pt == claimsType {
				continue
			}
			if m.Type.IsVariadic() && i == m.Type.NumIn()-1 {
				continue
			}
			if pt.Kind() == reflect.Interface || pt.Kind() == reflect.Func {
				args = append(args, nil)
				continue
			}
			args = append(args, fillArg(pt, s, 0).Interface())
		}
	}
	raw := make([]json.RawMessage, 0, len(args))
	for _, a := range args {
		b, err := json.Marshal(a)
		if err != nil {
			t.Fatalf("route %s: %v", rt.Name, err)
		}
		raw = append(raw, b)
	}
	b, _ := json.Marshal(credgate.WireRequest{Args: raw})
	return b
}

// TestDenyArgSubject (③c security review, item 1): a caller allowed every
// scope but only the subject gh:1 sends claims for gh:1 and arguments naming
// gh:2 — every route that takes a subject in its arguments refuses it
// (args_subject); a route over everything refuses it whatever it names. The
// same arguments naming gh:1 pass the subject gate.
func TestDenyArgSubject(t *testing.T) {
	r := newRig(t)
	narrow := r.caller(t, "narrow", credgate.AllScopes,
		[]string{"p:gh:1", "p:gh:1/*", "m:gh:1", "org:gh:1", "svc:gh:1"}, nil)
	full := r.caller(t, "full", credgate.AllScopes, fullRangeSubjects, nil)
	checked := 0
	for _, rt := range credgate.Routes() {
		ra := routeSubjects[rt.Name]
		probe := &argScope{args: nil}
		if raw := routeArgsNaming(t, rt, "gh:1"); true {
			var w credgate.WireRequest
			_ = json.Unmarshal(raw, &w)
			probe.args = w.Args
		}
		ra.read(probe)
		if probe.err != nil {
			t.Fatalf("%s: the filled arguments do not read: %v", rt.Name, probe.err)
		}
		if !probe.global && len(probe.subs) == 0 {
			continue // its arguments name nobody (a token, nothing at all)
		}
		checked++
		cl := credgate.Claims{Sub: "gh:1"}
		st, m := r.do(t, narrow, req{path: rt.Path, body: routeArgsNaming(t, rt, "gh:2"), cl: cl})
		if st != 403 || m["code"] != ArgsSubject {
			t.Errorf("%s: arguments naming gh:2 from a caller for gh:1: %d %v; want 403 %s", rt.Path, st, m, ArgsSubject)
		}
		st, m = r.do(t, narrow, req{path: rt.Path, body: routeArgsNaming(t, rt, "gh:1"), cl: cl})
		switch {
		case probe.global && (st != 403 || m["code"] != ArgsSubject):
			t.Errorf("%s: a route over everything from a caller for gh:1: %d %v; want 403 %s", rt.Path, st, m, ArgsSubject)
		case !probe.global && (st == 401 || st == 403):
			t.Errorf("%s: arguments naming the caller's own subject were refused: %d %v", rt.Path, st, m)
		}
		if st, m := r.do(t, full, req{path: rt.Path, body: routeArgsNaming(t, rt, "gh:2"), cl: cl}); st == 401 || st == 403 {
			t.Errorf("%s: the full range was refused: %d %v", rt.Path, st, m)
		}
	}
	if checked < 50 {
		t.Fatalf("only %d routes take a subject in their arguments; the filler lost some", checked)
	}
	// a route whose subject is the claims alone needs claims that name one
	for _, name := range []string{"MintPass", "Preflight", "LeaseForMachine"} {
		rt, _ := credgate.RouteOf(name)
		if st, m := r.do(t, full, req{path: rt.Path, body: routeArgsNaming(t, rt, "gh:1")}); st != 403 || m["code"] != credgate.ClaimsSubject {
			t.Errorf("%s with empty claims: %d %v; want 403 %s", rt.Path, st, m, credgate.ClaimsSubject)
		}
	}
	// the review's case: pass:mint + lease, subject gh:1, empty claims, gh:2's account
	rt, _ := credgate.RouteOf("Lease")
	if st, m := r.do(t, narrow, req{path: rt.Path, body: []byte(`{"args":["gh:2","claude","acct"]}`)}); st != 403 || m["code"] != ArgsSubject {
		t.Fatalf("gh:2's lease from a caller for gh:1: %d %v", st, m)
	}
}
