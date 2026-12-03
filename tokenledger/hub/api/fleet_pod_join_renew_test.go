package api

import (
	"strings"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/control"
)

// claude-fleet#5808: on 2026-12-03 eight people's pods waited Pending for a
// place longer than their join code's hour, then crash-looped forever on
// «入口不认这个加入码»; and an API server answering 503 for a minute left 10–13
// failed pod rows per person, a new pod per attempt.

// podJoinCode is the join code row minted for pod.
func podJoinCode(t *testing.T, h *harness, pod string) store.JoinCode {
	t.Helper()
	codes, err := h.srv.Store.JoinCodes(500)
	if err != nil {
		t.Fatal(err)
	}
	for _, c := range codes {
		if c.Label == podJoinLabel(pod) {
			return c
		}
	}
	t.Fatalf("no join code for %s in %+v", pod, codes)
	return store.JoinCode{}
}

// ownPodRig is podRig with no spares kept: a newcomer gets a pod of their own.
func ownPodRig(t *testing.T) (*harness, *fakeOps) {
	t.Helper()
	h, ops := podRig(t)
	setHubSetting(t, h.srv, SpareMaxPrefix+testCluster, "0")
	setHubSetting(t, h.srv, AutoAssignKey, testCluster)
	return h, ops
}

// A pod that has not joined keeps a live join code however long it waits;
// once it is failed the code is not revived.
func TestPodJoinCodeRenewedWhileWaiting(t *testing.T) {
	h, ops := ownPodRig(t)
	h.srv.placePrincipal("gh:5808", "Ka", "gh:5808")
	tk := ops.expect(control.ClusterCreateUserPod)
	ops.expect(control.ClusterBindUserPod)
	waitPodState(t, h, tk.Pod, store.PodLive)

	// two hours Pending: past the code's own hour
	later := time.Now().Add(2 * time.Hour)
	if c := podJoinCode(t, h, tk.Pod); !c.ExpiresAt.Before(later) {
		t.Fatalf("code expires %s; the test wants it dead by %s", c.ExpiresAt, later)
	}
	h.srv.replenishSpares(later, true)
	if c := podJoinCode(t, h, tk.Pod); !c.ExpiresAt.After(later.Add(ManagedJoinCodeTTL / 2)) {
		t.Fatalf("code expires %s after the pass at %s; want renewed", c.ExpiresAt, later)
	}
	// the pod, scheduled at last, joins with the code it was given
	if err := h.srv.Store.RedeemJoinCode(HashToken(tk.Join), later.Add(time.Minute), "ep-"+tk.Pod, tk.Pod, HashToken("tok"), tk.Pod, "root"); err != nil {
		t.Fatalf("redeem after two hours waiting: %v", err)
	}

	// a failed pod's code stays dead
	h.srv.placePrincipal("gh:5809", "Kb", "gh:5809")
	tk2 := ops.expect(control.ClusterCreateUserPod)
	ops.expect(control.ClusterBindUserPod)
	waitPodState(t, h, tk2.Pod, store.PodLive)
	if err := h.srv.Store.SetClusterPodState(tk2.Pod, store.PodFailed, "test", time.Now()); err != nil {
		t.Fatal(err)
	}
	h.srv.endPodJoinCodes(tk2.Pod, time.Now())
	h.srv.replenishSpares(later, true)
	if c := podJoinCode(t, h, tk2.Pod); c.ExpiresAt.After(later) {
		t.Fatalf("a failed pod's code was revived: expires %s", c.ExpiresAt)
	}
}

// A create that fails on the way is sent again for the SAME pod with the
// same code; the person's placements meanwhile start no second pod.
func TestPodCreateRetriesSamePod(t *testing.T) {
	old := clusterPodCreateRetry
	clusterPodCreateRetry = []time.Duration{400 * time.Millisecond, 400 * time.Millisecond}
	t.Cleanup(func() { clusterPodCreateRetry = old })
	h, ops := ownPodRig(t)
	ops.mu.Lock()
	ops.rc = 1
	ops.mu.Unlock()
	h.srv.placePrincipal("gh:5810", "Kc", "gh:5810")
	first := ops.expect(control.ClusterCreateUserPod)
	waitFor(t, 3*time.Second, "the retry noted", func() bool {
		p, err := h.srv.Store.ClusterPodOf(first.Pod)
		return err == nil && p.State == store.PodProvisioning && strings.Contains(p.Detail, "try 1/3")
	})
	// the person comes back while it retries: no new pod
	h.srv.placePrincipal("gh:5810", "Kc", "gh:5810")
	ops.mu.Lock()
	ops.rc = 0
	ops.mu.Unlock()
	again := ops.expect(control.ClusterCreateUserPod)
	if again.Pod != first.Pod || again.Join != first.Join || again.Nonce == first.Nonce {
		t.Fatalf("retry = %+v; want %s again with its code, a fresh ticket", again, first.Pod)
	}
	ops.expect(control.ClusterBindUserPod)
	waitPodState(t, h, first.Pod, store.PodLive)
	ops.quiet(300 * time.Millisecond)
	pods, err := h.srv.Store.ClusterPods(testCluster)
	if err != nil {
		t.Fatal(err)
	}
	if len(pods) != 1 {
		t.Fatalf("pods = %+v; want the one", pods)
	}
}

// Every try failing ends the pod as before: failed, cleaned up, its code ended.
func TestPodCreateGivesUpAfterRetries(t *testing.T) {
	old := clusterPodCreateRetry
	clusterPodCreateRetry = []time.Duration{20 * time.Millisecond}
	t.Cleanup(func() { clusterPodCreateRetry = old })
	h, ops := ownPodRig(t)
	ops.mu.Lock()
	ops.rc = 1
	ops.mu.Unlock()
	h.srv.placePrincipal("gh:5811", "Kd", "gh:5811")
	tk := ops.expect(control.ClusterCreateUserPod)
	if again := ops.expect(control.ClusterCreateUserPod); again.Pod != tk.Pod {
		t.Fatalf("retry = %+v; want %s", again, tk.Pod)
	}
	if d := ops.expect(control.ClusterDestroyUserPod); d.Pod != tk.Pod {
		t.Fatalf("clean-up = %+v; want %s", d, tk.Pod)
	}
	waitPodState(t, h, tk.Pod, store.PodFailed)
	if c := podJoinCode(t, h, tk.Pod); c.ExpiresAt.After(time.Now()) {
		t.Fatalf("a failed pod's code is live until %s", c.ExpiresAt)
	}
}

// A person's own pod whose create was lost (a hub restart mid-create) is
// failed after clusterPodStuckAfter, so a placement can start one again.
func TestPodLostCreateIsFailed(t *testing.T) {
	h, _ := ownPodRig(t)
	p, err := h.srv.Store.EnsurePrincipalAs("gh:5812", "Ke", "", control.MaxLoginLen, control.ValidLogin, time.Now())
	if err != nil {
		t.Fatal(err)
	}
	a, err := h.srv.Store.CreateClusterPodFor(testCluster, p, time.Now())
	if err != nil {
		t.Fatal(err)
	}
	h.srv.replenishSpares(time.Now(), true)
	if got, _ := h.srv.Store.ClusterPodOf(a.Hostname); got == nil || got.State != store.PodProvisioning {
		t.Fatalf("a fresh create was failed: %+v", got)
	}
	h.srv.replenishSpares(time.Now().Add(clusterPodStuckAfter+time.Minute), true)
	waitPodState(t, h, a.Hostname, store.PodFailed)
	if h.srv.holdsClusterPod("gh:5812", testCluster) {
		t.Fatal("the lost pod still counts as held")
	}
}
