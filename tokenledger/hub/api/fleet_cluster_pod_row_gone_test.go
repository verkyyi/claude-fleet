package api

import (
	"errors"
	"net/http"
	"strings"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/control"
)

// A pod deleted from its cluster takes its hub row with it: the row goes gone
// whether the delete was the hub's own destroy or not — the forgotten-spare
// case, where a warm spare left the cluster, its row stayed live and its
// login active (the pool counted it ready, a newcomer could be handed it)
// until the operator set it gone by hand.

// readySpare is a spare pod row in cluster, live, its login active — the
// pool's «ready» — with no machine of it on the roster (never joined, or
// retired already).
func readySpare(t *testing.T, h *harness, cluster string, at time.Time) *store.FleetAccount {
	t.Helper()
	a, err := h.srv.Store.CreateClusterSpare(cluster, func(string) bool { return true }, at)
	must(t, err)
	must(t, h.srv.Store.SetClusterPodState(a.Hostname, store.PodLive, "created", at))
	op := control.NewOpID()
	sent, err := h.srv.Store.MarkAccountSent(a.PrincipalID, a.Hostname, store.AccountPending, store.AccountCreating, op, "ep_x", at)
	must(t, err)
	if !sent {
		t.Fatalf("%s: create not marked sent", a.Hostname)
	}
	if ok, err := h.srv.Store.FinishAccountOp(op, "ep_x", store.AccountActive, "", at); err != nil || !ok {
		t.Fatalf("%s: finish create: %v %v", a.Hostname, ok, err)
	}
	return a
}

func podRowState(t *testing.T, h *harness, pod string) *store.ClusterPod {
	t.Helper()
	p, err := h.srv.Store.ClusterPodOf(pod)
	must(t, err)
	return p
}

func isReady(t *testing.T, h *harness, cluster, pod string) bool {
	t.Helper()
	pic, err := h.srv.clusterPicture(cluster)
	must(t, err)
	for _, p := range pic.ready {
		if p.Pod == pod {
			return true
		}
	}
	return false
}

// The forgotten spare: missing from the list past the grace, nothing of it on
// the roster ⇒ its row gone, its login closed and the spare forgotten, one
// system audit, the operator told — once (idempotent). A pod still listed, a
// row still provisioning and a sleeping pod are left alone; gone is final.
func TestClusterPodGoneClosesForgottenSpareRow(t *testing.T) {
	f := newPodGoneFixture(t)
	h := f.h
	ghost := readySpare(t, h, "ack", f.t0)
	kept := readySpare(t, h, "ack", f.t0)
	coming, err := h.srv.Store.CreateClusterSpare("ack", func(string) bool { return true }, f.t0)
	must(t, err)
	asleep := readySpare(t, h, "ack", f.t0)
	if ok, err := h.srv.Store.SetPodAsleep(asleep.Hostname, f.t0); err != nil || !ok {
		t.Fatalf("setup: asleep: %v %v", ok, err)
	}

	if !isReady(t, h, "ack", ghost.Hostname) {
		t.Fatal("setup: the spare is not counted ready")
	}
	now := time.Now()
	present := []string{kept.Hostname}

	// Inside the grace: nothing moves.
	f.list("ack", present, now, now.Add(28*time.Minute))
	if st := podRowState(t, h, ghost.Hostname).State; st != store.PodLive {
		t.Fatalf("row %s inside the grace; want live", st)
	}

	got := f.list("ack", present, now.Add(32*time.Minute), now.Add(40*time.Minute))
	if len(got) != 1 || got[0].Pod != ghost.Hostname || got[0].Row != store.PodLive || len(got[0].Endpoints) != 0 {
		t.Fatalf("closed = %+v; want only %s's row (was live)", got, ghost.Hostname)
	}
	p := podRowState(t, h, ghost.Hostname)
	if p.State != store.PodGone || p.DestroyedAt == nil {
		t.Fatalf("row = %+v; want gone with destroyed_at", p)
	}
	if isReady(t, h, "ack", ghost.Hostname) {
		t.Fatal("the gone spare is still counted ready: a newcomer could be handed it")
	}
	if _, err := h.srv.Store.Principal(ghost.PrincipalID); !errors.Is(err, store.ErrNoPrincipal) {
		t.Fatalf("the gone spare's principal: %v; want forgotten", err)
	}
	if a := audits(t, h, clusterPodGoneAction); len(a) != 1 || a[0].Actor != "system" || a[0].Target != ghost.Hostname {
		t.Fatalf("audit = %+v; want one system %s for the pod", a, clusterPodGoneAction)
	}
	if len(f.notes) != 1 || !strings.Contains(f.notes[0], ghost.Hostname) {
		t.Fatalf("notes = %v; want one naming the pod", f.notes)
	}
	for pod, want := range map[string]string{kept.Hostname: store.PodLive, coming.Hostname: store.PodProvisioning, asleep.Hostname: store.PodLive} {
		if st := podRowState(t, h, pod).State; st != want {
			t.Fatalf("%s is %s; want %s", pod, st, want)
		}
	}
	if !isReady(t, h, "ack", kept.Hostname) {
		t.Fatal("the listed spare is no longer ready")
	}

	// Idempotent: more lists, no second close, audit or note.
	if more := f.list("ack", present, now.Add(44*time.Minute), now.Add(2*time.Hour)); len(more) != 0 {
		t.Fatalf("closed again: %+v", more)
	}
	if a := audits(t, h, clusterPodGoneAction); len(a) != 1 || len(f.notes) != 1 {
		t.Fatalf("audits %d / notes %d after more lists; want 1 / 1", len(a), len(f.notes))
	}
	if closed, _, err := h.srv.Store.CloseClusterPodGone(ghost.Hostname, "again", time.Now()); err != nil || closed {
		t.Fatalf("second close = %v, %v; want a no-op", closed, err)
	}

	// Gone is final: a late answer never revives the row.
	if err := h.srv.Store.SetClusterPodState(ghost.Hostname, store.PodLive, "late destroy failure", time.Now()); !errors.Is(err, store.ErrClusterPodGone) {
		t.Fatalf("live over gone: %v; want ErrClusterPodGone", err)
	}
	if st := podRowState(t, h, ghost.Hostname).State; st != store.PodGone {
		t.Fatalf("row revived to %s", st)
	}
}

// A spare pod with a machine on the roster: the machine is retired as before
// and the row closed with it, in one note.
func TestClusterPodGoneRetiresAndClosesRow(t *testing.T) {
	f := newPodGoneFixture(t)
	sp := readySpare(t, f.h, "ack", f.t0)
	ep := f.node(t, "sp", sp.Hostname, sp.Login, f.t0)
	now := time.Now()
	got := f.list("ack", nil, now, now.Add(36*time.Minute))
	if len(got) != 1 || got[0].Row != store.PodLive || len(got[0].Endpoints) != 1 {
		t.Fatalf("got %+v; want the machine retired and the row closed", got)
	}
	if f.onRoster(t, ep) {
		t.Fatal("the gone pod's endpoint is still on the roster")
	}
	if st := podRowState(t, f.h, sp.Hostname).State; st != store.PodGone {
		t.Fatalf("row %s; want gone", st)
	}
	if len(f.notes) != 1 {
		t.Fatalf("notes = %v; want one", f.notes)
	}
}

// The switch off ⇒ no row is closed either.
func TestClusterPodGoneRowOff(t *testing.T) {
	f := newPodGoneFixture(t)
	sp := readySpare(t, f.h, "ack", f.t0)
	must(t, f.h.srv.Store.SetFleetSetting(ClusterPodRetireKey, "off", time.Now()))
	now := time.Now()
	f.list("ack", nil, now, now.Add(2*time.Hour))
	if st := podRowState(t, f.h, sp.Hostname).State; st != store.PodLive {
		t.Fatalf("row %s with the switch off; want live", st)
	}
}

// The operator forgets a spare whose pod failed and whose destroy did not
// land: the destroy is sent again (idempotent) and the row goes gone, audited
// under the operator's name.
func TestForgetFailedSparePodGoesGone(t *testing.T) {
	h, ops := podRig(t)
	setHubSetting(t, h.srv, SpareMaxPrefix+testCluster, "1")
	h.srv.replenishSpares(time.Now(), true)
	tk := ops.expect(control.ClusterCreateUserPod)
	waitPodState(t, h, tk.Pod, store.PodLive)
	bootPod(t, h, tk, "unseparated")
	waitAccount(t, h, tk.Pod, store.AccountFailed)
	ops.mu.Lock()
	ops.rc = 1 // the destroy fails on the way
	ops.mu.Unlock()
	h.srv.replenishSpares(time.Now(), true)
	ops.expect(control.ClusterDestroyUserPod)
	waitPodState(t, h, tk.Pod, store.PodFailed)
	ops.mu.Lock()
	ops.rc = 0
	ops.mu.Unlock()

	a := podAccount(t, h, tk.Pod)
	if code := operatorPost(t, h, FleetAccountRequest{Action: "forget", PrincipalID: a.PrincipalID, Hostname: tk.Pod}); code != http.StatusOK {
		t.Fatalf("forget = %d", code)
	}
	if d := ops.expect(control.ClusterDestroyUserPod); d.Pod != tk.Pod {
		t.Fatalf("destroy = %+v; want %s", d, tk.Pod)
	}
	waitPodState(t, h, tk.Pod, store.PodGone)
	waitFor(t, 3*time.Second, "the forget audited", func() bool {
		return len(audits(t, h, clusterPodGoneAction)) == 1
	})
}
