package api

import (
	"net/http"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/control"
)

// fleet.auto_assign.<principal>=off (written by `ccquota db move-principals`
// for the people it moves): a sign-in opens nothing for that person, whatever
// fleet.auto_assign says — and the next person is still placed as before.
func TestAutoAssignPersonOffOpensNothing(t *testing.T) {
	h := newFleetHarness(t)
	const pOff, pOn = "gh:2001", "gh:2002"
	enablePeople(t, h, pOff, pOn)
	h.srv.FleetAdmins = []string{"ivan"}
	setHubSetting(t, h.srv, AutoAssignKey, "mac-c")
	if err := h.srv.Store.SetFleetSetting(AutoAssignPersonPrefix+pOff, "off", time.Now()); err != nil {
		t.Fatal(err)
	}
	admin := connectNode(t, h, "mac-c-op", "mac-c", "ivan", true)
	h.srv.onPrincipalSignIn(pOff, "zhangsan")
	if got, ok := readMsg(admin.tnode, 300*time.Millisecond); ok && got.Type == control.TypeAccountOp {
		t.Fatalf("a person with fleet.auto_assign.<principal>=off got a login opened: %+v", got)
	}
	if a, _ := h.srv.Store.FleetAccounts(pOff); len(a) > 0 {
		t.Fatalf("a login was queued for a person whose auto-assign is off: %+v", a)
	}
	h.srv.onPrincipalSignIn(pOn, "lisi")
	if _, op := expectAccountOp(t, admin.tnode); op.Op != control.AccountCreate {
		t.Fatalf("the other person: op = %+v", op)
	}
}

// The settings door takes the key: off, or "" to remove it; nothing else.
func TestAutoAssignPersonSetting(t *testing.T) {
	h, _, _ := newVaultHarness(t)
	k := AutoAssignPersonPrefix + "gh:2001"
	if code, out := h.post(t, "/v1/fleet/settings", map[string]string{"key": k, "value": "OFF"}); code != http.StatusOK {
		t.Fatalf("off: %d %s", code, out)
	}
	if v, _ := h.srv.Store.FleetSettings(); v[k] != "off" {
		t.Fatalf("stored %q", v[k])
	}
	if code, _ := h.post(t, "/v1/fleet/settings", map[string]string{"key": k, "value": "mac-c"}); code != http.StatusBadRequest {
		t.Fatalf("a machine list per person = %d; want 400", code)
	}
	if code, _ := h.post(t, "/v1/fleet/settings", map[string]string{"key": k, "value": ""}); code != http.StatusOK {
		t.Fatal("remove")
	}
	if v, _ := h.srv.Store.FleetSettings(); v[k] != "" {
		t.Fatalf("not removed: %q", v[k])
	}
	// the move writes the same keys the hub reads
	if store.HubMoveMaintenancePrefix != NodeMaintenancePrefix || store.HubMoveAutoAssignPrefix != AutoAssignPersonPrefix {
		t.Fatal("the move's setting keys drifted from the hub's")
	}
}
