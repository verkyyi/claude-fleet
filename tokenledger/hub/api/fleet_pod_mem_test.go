package api

import (
	"encoding/json"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/control"
)

// claude-fleet#5789: a person's pod is placed by its fleet container's memory,
// not the k3s node's.

func TestPodMemFloor(t *testing.T) {
	if got := podMemFloor(3 << 30); got != 512<<20 {
		t.Errorf("3 GiB pod floor = %v, want 512 MiB", got)
	}
	if got := podMemFloor(16 << 30); got != 0.1*(16<<30) {
		t.Errorf("16 GiB pod floor = %v, want 1.6 GiB", got)
	}
	if !isUserPod("u-uhrd2v5y5s") || !isUserPod("U-UHRD2V5Y5S.pods.local") || isUserPod("mac-d") || isUserPod("macmini") {
		t.Error("isUserPod: wrong verdict")
	}
}

func TestPodMemCapsAnOldAgentsNodeReading(t *testing.T) {
	h := newFleetHarness(t)
	const pod = "u-uhrd2v5y5s"
	put := func(probe, totalMB string) {
		t.Helper()
		b, _ := json.Marshal(control.MachineReading{V: 1, TS: time.Now().UnixNano(), MemProbe: probe, MemTotalMB: totalMB, LoadPerCore: "0.10"})
		must(t, h.srv.Store.PutClusterReading(store.ClusterReading{Pod: pod, Cluster: "ack", Body: string(b), TS: time.Now().UnixNano()}, time.Now()))
	}
	node := func(gib float64) uint64 { return uint64(gib * (1 << 30)) }

	// no reading: the beat's own figures
	if tot, free := h.srv.podMem(pod, node(15), node(11.5)); tot != node(15) || free != node(11.5) {
		t.Fatalf("no reading: %d/%d", free, tot)
	}
	// an older agent reporting the node: capped by the pod's 3 GiB, 60 % free
	put("1 60 0 0", "3072")
	tot, free := h.srv.podMem(pod, node(15), node(11.5))
	if tot != 3<<30 || free != (3<<30)*60/100 {
		t.Fatalf("old agent: %d/%d, want the 3 GiB container", free, tot)
	}
	// an agent already reading its cgroup (total ≤ the limit): kept as is
	if tot, free := h.srv.podMem(pod, 3<<30, node(2.6)); tot != 3<<30 || free != node(2.6) {
		t.Fatalf("cgroup agent: %d/%d changed", free, tot)
	}
	// not a pod: never looked up
	if tot, _ := h.srv.podMem("mac-d", node(15), node(11.5)); tot != node(15) {
		t.Fatal("a machine was capped by a pod reading")
	}
}
