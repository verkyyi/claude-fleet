package api

import (
	"context"
	"net/http"
	"regexp"
	"strings"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// coreTold fails when the core does not hold what the hub would tell it now.
func coreTold(t *testing.T, h *harness, core *store.Store, what string) {
	t.Helper()
	docs, err := h.srv.CredPushDocs(time.Now())
	if err != nil {
		t.Fatal(err)
	}
	for k, v := range docs.Policies {
		if d, err := core.CredgatePolicy(k); err != nil || d == nil || d.Body != v {
			t.Fatalf("%s: the core's %s is not the hub's (%v)", what, k, err)
		}
	}
	for k, v := range docs.Budgets {
		if d, err := core.CredgateBudget(k); err != nil || d == nil || d.Body != v {
			t.Fatalf("%s: the core's budget %s is not the hub's (%v)", what, k, err)
		}
	}
}

// TestCredPushLag (BREAK-IT credgate-push-lag): with a remote core, a write
// that changes what the core judges by — on any route, not only the settings,
// the cred policy and the machine policy — reaches the core before it is
// answered: an organization's budget, a member's limits (as a trial's lifting
// writes them), a machine joining; a write outside any request (a sweeper)
// wakes the pusher at once. With the core gone a settings write is answered
// 503 and not made; a machine's join keeps its answer.
func TestCredPushLag(t *testing.T) {
	h, _, _ := policyRig(t)
	onList(t, h, pBob, "bob")
	if code, out := h.post(t, OrgsPath, map[string]any{"org_id": "acme"}); code != 200 {
		t.Fatal(code, out)
	}
	if code, out := h.post(t, OrgMembersPath, map[string]any{"principal": pBob, "org_id": "acme"}); code != 200 {
		t.Fatal(code, out)
	}
	core, srv := remoteCore(t, h)
	if err := h.srv.PushCredDocs(context.Background()); err != nil {
		t.Fatal(err)
	}

	// an organization's budget (not one of credPushPaths)
	if code, out := h.post(t, OrgBudgetPath, map[string]any{"org_id": "acme", "budget": "5h=1k"}); code != 200 {
		t.Fatal(code, out)
	}
	coreTold(t, h, core, "org budget")
	if d, _ := core.CredgateBudget("org:acme"); d == nil {
		t.Fatal("no org:acme budget on the core after the write")
	}

	// a machine joining: its m:<machine> document before the answer
	jc := mintJoinCode(t, h, "lag")
	if code, _ := joinWith(t, h, jc.Code, "mac-lag", "lagger"); code != 200 {
		t.Fatalf("join: %d", code)
	}
	coreTold(t, h, core, "join")
	if d, _ := core.CredgatePolicy(credgate.PolicyMachineNS + "mac-lag"); d == nil {
		t.Fatal("no m:mac-lag on the core after the join")
	}

	// outside any request: the pusher, woken by the store
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go h.srv.RunCredPush(ctx)
	if err := h.srv.Store.SetFleetSetting(MemberLimitsPrefix+pBob, "sessions=3", time.Now()); err != nil {
		t.Fatal(err)
	}
	deadline := time.Now().Add(3 * time.Second)
	for {
		docs, _ := h.srv.CredPushDocs(time.Now())
		d, _ := core.CredgateBudget("p:" + pBob)
		if d != nil && d.Body == docs.Budgets["p:"+pBob] {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("a write outside a request did not reach the core within 3 s")
		}
		time.Sleep(50 * time.Millisecond)
	}
	cancel()

	// the core gone: a settings write is refused and not made
	srv.Close()
	was, _ := h.srv.Store.FleetSettings()
	code, out := h.post(t, OrgBudgetPath, map[string]any{"org_id": "acme", "budget": "5h=2k"})
	if code != http.StatusServiceUnavailable || out["error"] != CredgatePushFailed {
		t.Fatalf("org budget with the core gone: %d %v", code, out)
	}
	if settings, _ := h.srv.Store.FleetSettings(); settings[OrgBudgetPrefix+"acme"] != was[OrgBudgetPrefix+"acme"] {
		t.Fatalf("the refused write stayed: %q", settings[OrgBudgetPrefix+"acme"])
	}
	// a machine's join keeps its answer (its code is spent; the pusher retries)
	jc = mintJoinCode(t, h, "lag2")
	if code, _ := joinWith(t, h, jc.Code, "mac-lag2", "lagger"); code != 200 {
		t.Fatalf("join with the core gone: %d", code)
	}
	if n, _ := h.srv.CredPushFailRun(); n < 2 {
		t.Fatalf("failed pushes in a row: %d; want counted", n)
	}
}

// TestCredPushEmbeddedNothing: embedded no write is held, nothing is pushed.
func TestCredPushEmbeddedNothing(t *testing.T) {
	h, _, _ := policyRig(t)
	if code, out := h.post(t, OrgsPath, map[string]any{"org_id": "acme"}); code != 200 {
		t.Fatal(code, out)
	}
	if code, out := h.post(t, OrgBudgetPath, map[string]any{"org_id": "acme", "budget": "5h=1k"}); code != 200 {
		t.Fatal(code, out)
	}
	if err := h.srv.credDocsSync(context.Background()); err != nil {
		t.Fatal(err)
	}
	if n, _ := h.srv.CredPushFailRun(); n != 0 {
		t.Fatal("embedded counted a push")
	}
}

// TestCredDocTablesPinned (BREAK-IT credgate-push-lag): every table the
// translation reads is on store.CredDocTables — the list whose writers the
// store holds to CredDocsGen — so a new input to the documents cannot slip
// past the push.
func TestCredDocTablesPinned(t *testing.T) {
	h, cnt := countedHarness(t)
	enrollAs(t, h, "mac-a-root", "mac-a", "root")
	if code, out := h.post(t, OrgsPath, map[string]any{"org_id": "acme"}); code != 200 {
		t.Fatal(code, out)
	}
	h.srv.Store.TouchSettings()
	h.srv.Store.TouchIdentity()
	push := func() {
		if _, err := h.srv.CredPushDocs(time.Now()); err != nil {
			t.Fatal(err)
		}
	}
	if cnt == nil {
		// the Postgres leg counts no statements (and skips no test): the
		// translation runs, the SQLite leg reads what it touched
		push()
		return
	}
	q := cnt.measure(push)
	pinned := map[string]bool{"sqlite_master": true}
	for _, tb := range store.CredDocTables {
		pinned[tb] = true
	}
	re := regexp.MustCompile(`(?i)\b(?:FROM|JOIN)\s+([a-z_][a-z0-9_]*)`)
	for _, s := range q {
		for _, m := range re.FindAllStringSubmatch(s, -1) {
			if !pinned[strings.ToLower(m[1])] {
				t.Errorf("the translation reads %s, which store.CredDocTables does not list: %s", m[1], s)
			}
		}
	}
	if len(q) == 0 {
		t.Fatal("no statement counted")
	}
}
