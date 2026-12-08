package credgate

import (
	"errors"
	"reflect"
	"strings"
	"testing"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate/corestore"
)

// TestEveryCoreMethodHasARoute: a Core method is on the wire or named
// local-only; a route names a Core method or a server-only GW* name; paths
// are unique and every route has a scope and an action.
func TestEveryCoreMethodHasARoute(t *testing.T) {
	ct := reflect.TypeOf((*Core)(nil)).Elem()
	methods := map[string]bool{}
	for i := 0; i < ct.NumMethod(); i++ {
		m := ct.Method(i).Name
		methods[m] = true
		_, routed := RouteOf(m)
		if routed == LocalOnly[m] {
			t.Errorf("%s: routed %v, local-only %v — exactly one", m, routed, LocalOnly[m])
		}
	}
	paths := map[string]bool{}
	for _, r := range Routes() {
		if !methods[r.Name] && !strings.HasPrefix(r.Name, "gw.") {
			t.Errorf("route %s carries %s, no Core method", r.Path, r.Name)
		}
		if paths[r.Path] {
			t.Errorf("two routes on %s", r.Path)
		}
		paths[r.Path] = true
		if len(r.Scopes) == 0 || r.Act == "" || !KnownRoute(r.Path) {
			t.Errorf("route %s: scopes %v act %q", r.Path, r.Scopes, r.Act)
		}
		for _, s := range r.Scopes {
			if !ValidScope(s) {
				t.Errorf("route %s: scope %q", r.Path, s)
			}
		}
	}
}

// TestWireErrors: a verdict crosses as the same error value.
func TestWireErrors(t *testing.T) {
	for _, err := range []error{ErrLocked, ErrNoCredential, ErrReauthRequired, corestore.ErrStaleDoc, ErrNoSessionBind} {
		got := EncodeError(err, nil).Err()
		if !errors.Is(got, err) || got.Error() != err.Error() {
			t.Fatalf("%v crossed as %v", err, got)
		}
	}
	rf := &Refusal{Status: 429, Code: "quota_exceeded", Message: "over"}
	var back *Refusal
	if !errors.As(EncodeError(rf, nil).Err(), &back) || *back != *rf {
		t.Fatalf("refusal crossed as %+v", back)
	}
	u := &Unavailable{Why: "down"}
	if !errors.Is(u, ErrUnavailable) || !errors.Is(u, ErrRefreshUnavailable) || errors.Is(u, ErrLocked) || errors.Is(u, ErrNoCredential) {
		t.Fatal("unavailable reads as something else")
	}
	if !errors.As(u, &back) || back.Status != 503 || back.Code != "credgate_unavailable" {
		t.Fatalf("unavailable as a refusal %+v", back)
	}
}
