package api

import (
	"encoding/json"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/control"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/release"
)

// The pod channel (BREAK-IT pod-every-stable-at-once): people's pods are
// handed a release that follows stable at most every fleet.pod_channel_every
// hours, and switch onto it in waves — one canary, then
// fleet.pod_switch_slots per cluster node.

const shaD = "dddddddddddddddddddddddddddddddddddddddd"

type chanRig struct {
	h     *harness
	rs    *ReleaseStore
	pods  []string
	acts  map[string]podActivity
	notes *[]string
	mu    sync.Mutex
	rts   map[string]string
	nodes map[string]string
	set   map[string]podActivity // a pod's own reading, over heard's
}

// putRelease makes sha #seq a release the store has (manifest + signature).
func putRelease(t *testing.T, rs *ReleaseStore, sha string, seq int64) {
	t.Helper()
	id := "b2-" + sha[:12]
	must(t, os.MkdirAll(filepath.Join(rs.Dir, sha, id), 0o755))
	must(t, os.WriteFile(filepath.Join(rs.Dir, sha, releaseCurrent), []byte(id+"\n"), 0o644))
	mb, _ := json.Marshal(release.Manifest{Seq: seq})
	must(t, os.WriteFile(filepath.Join(rs.Dir, sha, id, release.ManifestName), mb, 0o644))
	must(t, os.WriteFile(filepath.Join(rs.Dir, sha, id, release.SigName), []byte("AAAA\n"), 0o644))
}

// newChanRig: n live pods, all quiet and on shaA; releases A #1, B #2, C #3;
// stable A long ago.
func newChanRig(t *testing.T, n int) *chanRig {
	t.Helper()
	h, _, pods, acts, notes := sleepRig(t, n)
	rs := &ReleaseStore{Dir: t.TempDir()}
	h.srv.Releases = rs
	putRelease(t, rs, shaA, 1)
	putRelease(t, rs, shaB, 2)
	putRelease(t, rs, shaC, 3)
	setStable(t, rs, shaA, 1)
	old := time.Now().Add(-time.Hour)
	must(t, os.Chtimes(filepath.Join(rs.Dir, releaseStable), old, old))
	// in the order the waves take equal pods: the sidecar's spread, soonest first
	sort.SliceStable(pods, func(i, j int) bool { return podSpreadShare(pods[i]) < podSpreadShare(pods[j]) })
	r := &chanRig{h: h, rs: rs, pods: pods, acts: acts, notes: notes, rts: map[string]string{}, nodes: map[string]string{}, set: map[string]podActivity{}}
	for _, p := range pods {
		r.rts[p] = shaA
	}
	h.srv.podRollRuntimes = func(now time.Time) map[string]podRuntime {
		r.mu.Lock()
		defer r.mu.Unlock()
		out := map[string]podRuntime{}
		for k, v := range r.rts {
			if v != "" {
				out[k] = podRuntime{SHA: v, At: now}
			}
		}
		return out
	}
	return r
}

func (r *chanRig) on(pod, sha string) {
	r.mu.Lock()
	r.rts[pod] = sha
	r.mu.Unlock()
}

// quiet marks every pod heard and idle at now (busy ones keep working).
func (r *chanRig) heard(now time.Time, working ...string) {
	for _, p := range r.pods {
		r.acts[p] = quietAt(now)
	}
	for _, p := range working {
		r.acts[p] = podActivity{Online: true, At: now, Working: ip(1), Idle: ip(0), Viewers: ip(0)}
	}
	for p, a := range r.set {
		a.At = now
		r.acts[p] = a
	}
}

func (r *chanRig) node(t *testing.T, pod, node string) {
	t.Helper()
	r.nodes[pod] = node
}

func (r *chanRig) tick(now time.Time, working ...string) []string {
	// fleet-ops reads each pod's node every 15 s
	for pod, node := range r.nodes {
		_ = r.h.srv.Store.PutClusterReading(store.ClusterReading{Pod: pod, Cluster: testCluster, Body: "{}", TS: now.Unix(), Node: node}, now)
	}
	r.heard(now, working...)
	return r.h.srv.PodChannelTick(now)
}

func (r *chanRig) rec(t *testing.T) podChannelRec {
	t.Helper()
	s, err := r.h.srv.Store.FleetSettings()
	must(t, err)
	rec, _ := parsePodChannel(s[podChannelStateKey])
	return rec
}

// answer is what /version hands machine as stable ("" = as before: the gate).
func (r *chanRig) answer(machine string) string {
	sha, ok := r.h.srv.followerStable(machine)
	if !ok {
		return r.h.srv.releaseGate(time.Now()).forMachine(machine).SHA
	}
	return sha
}

func TestPodChannelOffAddsNothing(t *testing.T) {
	// no pods at all, the channel on by default: nobody's answer changes
	r := newChanRig(t, 0)
	if got := r.h.srv.PodChannelTick(time.Now()); got != nil {
		t.Fatalf("no pods: admitted %v", got)
	}
	if sha, ok := r.h.srv.followerStable("mac-d"); ok || sha != "" {
		t.Fatalf("a Mac with no pods: followerStable = %q %v, want as before", sha, ok)
	}

	// pods, every = 0 (auto): no record, every pod handed stable at once
	r = newChanRig(t, 3)
	setHubSetting(t, r.h.srv, PodChannelEveryKey, "0")
	now := time.Now()
	r.tick(now)
	if rec := r.rec(t); rec.SHA != "" {
		t.Fatalf("off: a record was written: %+v", rec)
	}
	setStable(t, r.rs, shaB, 2)
	r.tick(now.Add(time.Minute))
	for _, p := range r.pods {
		if sha, ok := r.h.srv.followerStable(p); ok || sha != "" {
			t.Fatalf("off: pod %s answered by the channel (%q)", p, sha)
		}
		if got := r.answer(p); got != shaB {
			t.Fatalf("off: pod %s handed %.7s, want stable %.7s at once", p, got, shaB)
		}
	}
	// turned off with a record standing: the record goes
	setHubSetting(t, r.h.srv, PodChannelEveryKey, "")
	r.tick(now.Add(2 * time.Minute))
	if r.rec(t).SHA == "" {
		t.Fatal("on: no record")
	}
	setHubSetting(t, r.h.srv, PodChannelEveryKey, "0")
	r.tick(now.Add(3 * time.Minute))
	if rec := r.rec(t); rec.SHA != "" {
		t.Fatalf("turned off: the record stayed: %+v", rec)
	}
}

func TestPodChannelNonPodSeesStable(t *testing.T) {
	r := newChanRig(t, 2)
	now := time.Now()
	r.tick(now) // opens at A
	setStable(t, r.rs, shaB, 2)
	r.tick(now.Add(time.Minute))
	for _, m := range []string{"mac-d", "fleet-door", "aws-k3s", ""} {
		if sha, ok := r.h.srv.followerStable(m); ok || sha != "" {
			t.Fatalf("%q: followerStable = %q %v, want as before", m, sha, ok)
		}
		if got := r.answer(m); got != shaB {
			t.Fatalf("%q handed %.7s, want the global stable %.7s", m, got, shaB)
		}
	}
	for _, p := range r.pods {
		if got := r.answer(p); got != shaA {
			t.Fatalf("pod %s handed %.7s, want the channel's %.7s", p, got, shaA)
		}
	}
	// a pod with no reading yet (new) is handed the global stable, never older
	r.on(r.pods[0], "")
	r.tick(now.Add(2 * time.Minute))
	if got := r.answer(r.pods[0]); got != shaB {
		t.Fatalf("a pod never heard is handed %.7s, want stable %.7s", got, shaB)
	}
}

func TestPodChannelMovesOnlyEvery(t *testing.T) {
	r := newChanRig(t, 2)
	now := time.Now()
	r.tick(now)
	if rec := r.rec(t); rec.SHA != shaA {
		t.Fatalf("opened at %.7s, want %.7s", rec.SHA, shaA)
	}
	setStable(t, r.rs, shaB, 2)
	r.tick(now.Add(5*time.Hour + 59*time.Minute))
	if rec := r.rec(t); rec.SHA != shaA {
		t.Fatalf("moved to %.7s before 6 h", rec.SHA)
	}
	setStable(t, r.rs, shaC, 3)
	r.tick(now.Add(6 * time.Hour))
	rec := r.rec(t)
	if rec.SHA != shaC || rec.Prev != shaA || rec.State != waveCanary {
		t.Fatalf("after 6 h: %+v, want C from A, canary", rec)
	}
	// and not again for 6 h
	setStable(t, r.rs, shaD, 4)
	putRelease(t, r.rs, shaD, 4)
	r.tick(now.Add(7 * time.Hour))
	if rec := r.rec(t); rec.SHA != shaC {
		t.Fatalf("moved again after 1 h: %.7s", rec.SHA)
	}
}

func TestPodChannelHoldAndPin(t *testing.T) {
	r := newChanRig(t, 2)
	now := time.Now()
	r.tick(now)
	setHubSetting(t, r.h.srv, PodChannelKey, "hold")
	setStable(t, r.rs, shaB, 2)
	r.tick(now.Add(7 * time.Hour))
	if rec := r.rec(t); rec.SHA != shaA {
		t.Fatalf("hold: moved to %.7s", rec.SHA)
	}
	// a pin moves it at once, whatever every says
	if v, why := checkPodChannel(r.h.srv, shaC); v != shaC || why != "" {
		t.Fatalf("pin C refused: %q %q", v, why)
	}
	setHubSetting(t, r.h.srv, PodChannelKey, shaC)
	r.tick(now.Add(7*time.Hour + time.Minute))
	if rec := r.rec(t); rec.SHA != shaC || rec.Prev != shaA {
		t.Fatalf("pin: %+v, want C from A", rec)
	}
	// a sha this hub has no release of is refused by the setting, ignored by the tick
	const unknown = "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"
	if _, why := checkPodChannel(r.h.srv, unknown); why == "" {
		t.Fatal("pin to an unknown release accepted")
	}
	if _, why := checkPodChannel(r.h.srv, "now"); why == "" {
		t.Fatal("a bad word accepted")
	}
	setHubSetting(t, r.h.srv, PodChannelKey, unknown)
	r.tick(now.Add(8 * time.Hour))
	if rec := r.rec(t); rec.SHA != shaC {
		t.Fatalf("pinned to an unknown release: %.7s", rec.SHA)
	}
}

// open at A, stable B, a move 6 h on.
func (r *chanRig) moveToB(t *testing.T, now time.Time, working ...string) time.Time {
	t.Helper()
	r.tick(now, working...)
	setStable(t, r.rs, shaB, 2)
	at := now.Add(6 * time.Hour)
	r.tick(at, working...)
	return at
}

func (r *chanRig) handed(t *testing.T, want map[string]string) {
	t.Helper()
	for p, w := range want {
		if got := r.answer(p); got != w {
			t.Errorf("pod %s handed %.7s, want %.7s", p, got, w)
		}
	}
}

func TestPodChannelCanaryThenWavesPerNode(t *testing.T) {
	r := newChanRig(t, 7)
	p := r.pods
	// n1: p0..p3 · n2: p4, p5 · p6 placed nowhere
	for i, n := range []string{"n1", "n1", "n1", "n1", "n2", "n2"} {
		r.node(t, p[i], n)
	}
	now := r.moveToB(t, time.Now())
	rec := r.rec(t)
	if rec.Canary != p[0] {
		t.Fatalf("canary %q, want %s (idle, placed, first)", rec.Canary, p[0])
	}
	r.handed(t, map[string]string{p[0]: shaB, p[1]: shaA, p[4]: shaA, p[6]: shaA})
	// the canary has not switched: nobody else
	if got := r.tick(now.Add(time.Minute)); len(got) != 0 {
		t.Fatalf("admitted %v before the canary was on B", got)
	}
	// the canary on B and heard: 2 per node
	r.on(p[0], shaB)
	got := r.tick(now.Add(2 * time.Minute))
	if strings.Join(got, ",") != strings.Join([]string{p[1], p[2], p[4], p[5]}, ",") {
		t.Fatalf("first wave %v, want %v", got, []string{p[1], p[2], p[4], p[5]})
	}
	r.handed(t, map[string]string{p[1]: shaB, p[2]: shaB, p[3]: shaA, p[4]: shaB, p[6]: shaA})
	// nothing frees: nothing more
	if got := r.tick(now.Add(3 * time.Minute)); len(got) != 0 {
		t.Fatalf("admitted %v with every slot busy", got)
	}
	// p1 on B frees n1's slot: p3; the unplaced p6 still last
	r.on(p[1], shaB)
	if got := r.tick(now.Add(4 * time.Minute)); strings.Join(got, ",") != p[3] {
		t.Fatalf("second wave %v, want [%s] (the unplaced %s after every placed one)", got, p[3], p[6])
	}
	if got := r.tick(now.Add(4*time.Minute + 15*time.Second)); strings.Join(got, ",") != p[6] {
		t.Fatalf("third wave %v, want [%s]", got, p[6])
	}
	r.tick(now.Add(4*time.Minute + 30*time.Second))
	if rec := r.rec(t); rec.State != waveDone {
		t.Fatalf("every pod admitted, state %q", rec.State)
	}
	v, err := r.h.srv.podChannelView(now.Add(5 * time.Minute))
	must(t, err)
	if v.Channel.SHA != shaB || v.Wave.Canary != p[0] || v.Wave.CanaryState != "on-target" || v.Wave.Switched != 2 || v.Wave.Admitted != 7 {
		t.Fatalf("view %+v", v)
	}
}

func TestPodChannelSlotFreesAfterWait(t *testing.T) {
	r := newChanRig(t, 4)
	setHubSetting(t, r.h.srv, PodSwitchSlotsKey, "1")
	for _, pod := range r.pods {
		r.node(t, pod, "n1")
	}
	now := r.moveToB(t, time.Now())
	r.on(r.pods[0], shaB)
	if got := r.tick(now.Add(time.Minute)); len(got) != 1 || got[0] != r.pods[1] {
		t.Fatalf("one slot: admitted %v", got)
	}
	if got := r.tick(now.Add(10 * time.Minute)); len(got) != 0 {
		t.Fatalf("slot still held: admitted %v", got)
	}
	if got := r.tick(now.Add(17 * time.Minute)); len(got) != 1 || got[0] != r.pods[2] {
		t.Fatalf("after 15 min the slot frees: admitted %v", got)
	}
	r.handed(t, map[string]string{r.pods[1]: shaB}) // still admitted
}

func TestPodChannelCanaryFailStops(t *testing.T) {
	r := newChanRig(t, 3)
	now := r.moveToB(t, time.Now())
	canary := r.rec(t).Canary
	r.tick(now.Add(16 * time.Minute))
	rec := r.rec(t)
	if rec.State != waveStopped {
		t.Fatalf("canary not on B after 16 min: state %q", rec.State)
	}
	r.tick(now.Add(20 * time.Minute))
	r.tick(now.Add(40 * time.Minute))
	n := 0
	for _, m := range *r.notes {
		if strings.Contains(m, "金丝雀 "+canary) {
			n++
		}
	}
	if n != 1 {
		t.Fatalf("operator told %d times, want once: %v", n, *r.notes)
	}
	for _, p := range r.pods {
		if p != canary {
			r.handed(t, map[string]string{p: shaA})
		}
	}
}

func TestPodChannelAsleepGetsTargetDirectly(t *testing.T) {
	r := newChanRig(t, 3)
	for _, pod := range r.pods {
		r.node(t, pod, "n1")
	}
	if ok, err := r.h.srv.Store.SetPodAsleep(r.pods[2], time.Now()); err != nil || !ok {
		t.Fatal(ok, err)
	}
	r.moveToB(t, time.Now())
	rec := r.rec(t)
	if rec.Canary == r.pods[2] || !rec.Direct[r.pods[2]] {
		t.Fatalf("asleep pod: %+v", rec)
	}
	// handed B while the canary still switches; it takes no slot
	r.handed(t, map[string]string{r.pods[2]: shaB, r.pods[1]: shaA})
}

func TestPodChannelIdleBeforeWorking(t *testing.T) {
	r := newChanRig(t, 3)
	setHubSetting(t, r.h.srv, PodSwitchSlotsKey, "1")
	for _, pod := range r.pods {
		r.node(t, pod, "n1")
	}
	p := r.pods
	// p0 has work running: never the canary
	now := r.moveToB(t, time.Now(), p[0])
	if c := r.rec(t).Canary; c != p[1] {
		t.Fatalf("canary %s, want the idle %s", c, p[1])
	}
	r.on(p[1], shaB)
	if got := r.tick(now.Add(time.Minute), p[0]); len(got) != 1 || got[0] != p[2] {
		t.Fatalf("idle before working: admitted %v, want [%s]", got, p[2])
	}
	r.on(p[2], shaB)
	if got := r.tick(now.Add(2*time.Minute), p[0]); len(got) != 0 {
		t.Fatalf("a working pod admitted mid-work: %v", got)
	}
	if got := r.tick(now.Add(3 * time.Minute)); len(got) != 1 || got[0] != p[0] {
		t.Fatalf("the working pod once idle: admitted %v", got)
	}

	// only busy pods: no canary at all
	r2 := newChanRig(t, 2)
	r2.moveToB(t, time.Now(), r2.pods...)
	if rec := r2.rec(t); rec.Canary != "" || len(rec.Admitted) != 0 {
		t.Fatalf("a busy pod was made the canary: %+v", rec)
	}
}

func TestPodChannelNeverBackwards(t *testing.T) {
	r := newChanRig(t, 2)
	r.on(r.pods[1], shaC) // a newer image's seed
	now := r.moveToB(t, time.Now())
	rec := r.rec(t)
	if !rec.Ahead[r.pods[1]] {
		t.Fatalf("pod on C not ahead of B: %+v", rec)
	}
	r.on(r.pods[0], shaB)
	r.tick(now.Add(time.Minute))
	if _, ok := r.rec(t).Admitted[r.pods[1]]; ok {
		t.Fatal("a pod ahead of the channel was admitted")
	}
	r.handed(t, map[string]string{r.pods[1]: shaC})
}

// podSpreadShare is bin/fleet-pod-update.py's spread_delay at its default
// (python3: int.from_bytes(sha256(name)[:4], "big") % 900).
func TestPodSpreadShareMatchesSidecar(t *testing.T) {
	for name, want := range map[string]int{"u-test1234": 673, "u-abcd": 728} {
		if got := podSpreadShare(name); got != want {
			t.Fatalf("podSpreadShare(%s) = %d, want %d (the sidecar's)", name, got, want)
		}
	}
}

// BREAK-IT pod-switched-mid-task: a pod with work running is held back from
// the wave until it reads idle; the idle ones go meanwhile.
func TestPodChannelWorkingHeldUntilIdle(t *testing.T) {
	r := newChanRig(t, 3)
	for _, pod := range r.pods {
		r.node(t, pod, "n1")
	}
	p := r.pods
	now := r.moveToB(t, time.Now(), p[0])
	if c := r.rec(t).Canary; c != p[1] {
		t.Fatalf("canary %s, want the idle %s", c, p[1])
	}
	r.on(p[1], shaB)
	if got := r.tick(now.Add(time.Minute), p[0]); strings.Join(got, ",") != p[2] {
		t.Fatalf("admitted %v, want the idle [%s] alone", got, p[2])
	}
	// a person attached is work too
	r.set[p[0]] = podActivity{Online: true, Working: ip(0), Idle: ip(1), Viewers: ip(1)}
	if got := r.tick(now.Add(2 * time.Minute)); len(got) != 0 {
		t.Fatalf("a pod with a person attached admitted: %v", got)
	}
	r.handed(t, map[string]string{p[0]: shaA})
	rec := r.rec(t)
	if _, ok := rec.Held[p[0]]; !ok {
		t.Fatalf("not booked held: %+v", rec.Held)
	}
	v, err := r.h.srv.podChannelView(now.Add(2 * time.Minute))
	must(t, err)
	if v.Wave.Held != 1 || v.Wave.Waiting != 1 {
		t.Fatalf("wave counts %+v, want 1 waiting, 1 held", v.Wave)
	}
	for _, l := range v.Pods {
		if l.Pod == p[0] && (l.Held != "working" || l.HeldSince == nil || !l.HeldSince.Equal(now.UTC())) {
			t.Fatalf("held pod's line %+v (held_since want %s, the move)", l, now.UTC())
		}
		if l.Pod != p[0] && l.Held != "" {
			t.Fatalf("an idle pod reads held: %+v", l)
		}
	}
	delete(r.set, p[0])
	if got := r.tick(now.Add(3 * time.Minute)); strings.Join(got, ",") != p[0] {
		t.Fatalf("idle again: admitted %v, want [%s]", got, p[0])
	}
	if rec := r.rec(t); rec.Held != nil {
		t.Fatalf("held book not cleared: %+v", rec.Held)
	}
	r.handed(t, map[string]string{p[0]: shaB})
}

// fleet.pod_switch_wait_max: past it (since the channel moved) a working pod
// is admitted anyway; 0 = held until idle.
func TestPodChannelWaitMaxAdmitsWorking(t *testing.T) {
	r := newChanRig(t, 2)
	setHubSetting(t, r.h.srv, PodSwitchWaitMaxKey, "1")
	p := r.pods
	now := r.moveToB(t, time.Now(), p[0])
	r.on(p[1], shaB)
	if got := r.tick(now.Add(59*time.Minute), p[0]); len(got) != 0 {
		t.Fatalf("before the cap: admitted %v", got)
	}
	if got := r.tick(now.Add(61*time.Minute), p[0]); strings.Join(got, ",") != p[0] {
		t.Fatalf("past the cap: admitted %v, want [%s]", got, p[0])
	}
	r.handed(t, map[string]string{p[0]: shaB})

	// 0 = no cap
	r2 := newChanRig(t, 2)
	setHubSetting(t, r2.h.srv, PodSwitchWaitMaxKey, "0")
	now = r2.moveToB(t, time.Now(), r2.pods[0])
	r2.on(r2.pods[1], shaB)
	if got := r2.tick(now.Add(48*time.Hour), r2.pods[0]); len(got) != 0 {
		t.Fatalf("no cap: a working pod admitted after 48 h: %v", got)
	}

	// every pod working: no canary until the cap, then one
	r3 := newChanRig(t, 2)
	setHubSetting(t, r3.h.srv, PodSwitchWaitMaxKey, "1")
	now = r3.moveToB(t, time.Now(), r3.pods...)
	if c := r3.rec(t).Canary; c != "" {
		t.Fatalf("a working canary before the cap: %s", c)
	}
	if got := r3.tick(now.Add(61*time.Minute), r3.pods...); len(got) != 1 || r3.rec(t).Canary != got[0] {
		t.Fatalf("past the cap: admitted %v, canary %q", got, r3.rec(t).Canary)
	}
}

// A heard pod with no census reads working — unless its inventory holds no
// agent session at all (fillSessionless): that one may even be the canary.
func TestPodChannelSessionlessNoCensusAdmitted(t *testing.T) {
	r := newChanRig(t, 2)
	p := r.pods
	workersOn(t, r.h, p[0], `[{"key":null,"state":"unknown"}]`)                                  // home shell only
	workersOn(t, r.h, p[1], `[{"key":null,"state":"unknown"},{"key":"issue-1","state":"idle"}]`) // a session
	for _, pod := range p {
		r.set[pod] = podActivity{Online: true} // no census
	}
	now := r.moveToB(t, time.Now())
	if c := r.rec(t).Canary; c != p[0] {
		t.Fatalf("canary %q, want the sessionless %s", c, p[0])
	}
	r.on(p[0], shaB)
	if got := r.tick(now.Add(time.Minute)); len(got) != 0 {
		t.Fatalf("a pod with a session and no census admitted: %v", got)
	}
	if _, ok := r.rec(t).Held[p[1]]; !ok {
		t.Fatal("the no-census pod with a session is not held")
	}
	// the inventory's live work holds a pod whose census reads idle
	r2 := newChanRig(t, 2)
	workersOn(t, r2.h, r2.pods[0], `[{"key":"issue-1","state":"working"}]`)
	r2.moveToB(t, time.Now())
	if c := r2.rec(t).Canary; c != r2.pods[1] {
		t.Fatalf("canary %q, want %s (the inventory says %s works)", c, r2.pods[1], r2.pods[0])
	}
}

// An admitted pod that turns busy before it reached the target keeps its
// admission, and its slot past the 15-minute wait while it works.
func TestPodChannelAdmittedTurningBusyKeepsAdmission(t *testing.T) {
	r := newChanRig(t, 3)
	setHubSetting(t, r.h.srv, PodSwitchSlotsKey, "1")
	for _, pod := range r.pods {
		r.node(t, pod, "n1")
	}
	p := r.pods
	now := r.moveToB(t, time.Now())
	r.on(p[0], shaB)
	if got := r.tick(now.Add(time.Minute)); strings.Join(got, ",") != p[1] {
		t.Fatalf("admitted %v, want [%s]", got, p[1])
	}
	if got := r.tick(now.Add(10*time.Minute), p[1]); len(got) != 0 {
		t.Fatalf("admitted %v while the slot is held", got)
	}
	r.handed(t, map[string]string{p[1]: shaB})
	if _, ok := r.rec(t).Admitted[p[1]]; !ok {
		t.Fatal("a pod that turned busy lost its admission")
	}
	if got := r.tick(now.Add(17*time.Minute), p[1]); len(got) != 0 {
		t.Fatalf("past 15 min with the admitted pod working: admitted %v", got)
	}
	r.handed(t, map[string]string{p[1]: shaB})
	if got := r.tick(now.Add(18 * time.Minute)); strings.Join(got, ",") != p[2] {
		t.Fatalf("the admitted pod idle again: admitted %v, want [%s]", got, p[2])
	}
}

// 2026-12-13: every awake pod worked, so no idle pod could be the canary, while
// one pod was already on the target — it slept, was admitted directly, woke on
// it. The wave sat at «no idle pod for the canary yet» with switched=1. A pod on
// the target by any road stands in for the canary and the waves go (the working
// pods still wait until idle: never mid-work).
func TestPodChannelCanaryReachedByAnotherRoad(t *testing.T) {
	r := newChanRig(t, 3)
	for _, pod := range r.pods {
		r.node(t, pod, "n1")
	}
	p := r.pods
	t0 := time.Now()
	if ok, err := r.h.srv.Store.SetPodAsleep(p[2], t0); err != nil || !ok {
		t.Fatal(ok, err)
	}
	now := r.moveToB(t, t0, p[0], p[1])
	rec := r.rec(t)
	if rec.State != waveCanary || rec.Canary != "" || !rec.Direct[p[2]] {
		t.Fatalf("all awake pods working: want canary state, no canary, %s admitted asleep: %+v", p[2], rec)
	}
	// it wakes on B (the sidecar's first ask is answered B) and is heard
	if ok, err := r.h.srv.Store.SetPodWaking(p[2], "test", now); err != nil || !ok {
		t.Fatal(ok, err)
	}
	if _, err := r.h.srv.Store.SetPodAwake(p[2], now.Add(time.Minute)); err != nil {
		t.Fatal(err)
	}
	r.on(p[2], shaB)
	r.tick(now.Add(2*time.Minute), p[0], p[1])
	rec = r.rec(t)
	if rec.State != waveWaves || rec.Canary != p[2] {
		t.Fatalf("a pod on B by another road: state %q canary %q reason %q, want waves with %s standing in",
			rec.State, rec.Canary, rec.Reason, p[2])
	}
	v, err := r.h.srv.podChannelView(now.Add(2 * time.Minute))
	must(t, err)
	if v.Wave.CanaryState != "on-target" || v.Wave.Switched != 1 {
		t.Fatalf("view %+v", v.Wave)
	}
	r.handed(t, map[string]string{p[0]: shaA, p[1]: shaA}) // still working: held
	// p0 idle: admitted in the wave
	if got := r.tick(now.Add(3*time.Minute), p[1]); strings.Join(got, ",") != p[0] {
		t.Fatalf("idle again: admitted %v, want [%s]", got, p[0])
	}
}

// A canary picked and still switching while another pod reaches the target on
// its own: that pod releases the waves; the picked one keeps its admission.
func TestPodChannelStandInForSlowCanary(t *testing.T) {
	r := newChanRig(t, 4)
	for _, pod := range r.pods {
		r.node(t, pod, "n1")
	}
	p := r.pods
	now := r.moveToB(t, time.Now())
	slow := r.rec(t).Canary
	if slow != p[0] {
		t.Fatalf("canary %q, want %s", slow, p[0])
	}
	r.on(p[3], shaB) // restarted onto B (a newer image's seed)
	got := r.tick(now.Add(time.Minute))
	rec := r.rec(t)
	if rec.State != waveWaves || rec.Canary != p[3] {
		t.Fatalf("state %q canary %q, want waves with %s standing in", rec.State, rec.Canary, p[3])
	}
	if _, ok := rec.Admitted[slow]; !ok {
		t.Fatalf("the slow canary lost its admission: %+v", rec.Admitted)
	}
	// n1 has 2 slots, the slow canary holds one: one more pod
	if len(got) != 1 || got[0] != p[1] {
		t.Fatalf("admitted %v, want [%s] (one slot left beside the slow canary)", got, p[1])
	}
}

func tp(t time.Time) *time.Time { return &t }

// BREAK-IT pod-held-by-idle-viewer (operator 2026-12-14): working is a turn in
// flight or a person's input within the window — never a person merely
// attached, and never a background job beside an ended turn alone (BREAK-IT
// pod-held-by-background-job: a switch keeps the job running). A census from
// before last_input reads as before.
func TestPodActWorkingInputNotAttachment(t *testing.T) {
	now := time.Now()
	win := 15 * time.Minute
	for _, c := range []struct {
		name string
		a    podActivity
		want bool
	}{
		{"attached idle viewer, input long ago", podActivity{Online: true, At: now, Working: ip(0), Idle: ip(2), Viewers: ip(2), LastInput: tp(now.Add(-3 * time.Hour))}, false},
		{"attached viewer, never typed", podActivity{Online: true, At: now, Working: ip(0), Idle: ip(1), Viewers: ip(1), LastInput: tp(time.Time{})}, false},
		{"session counted working only because watched", podActivity{Online: true, At: now, Working: ip(1), Idle: ip(0), Viewers: ip(1), Watched: 1, LastInput: tp(now.Add(-time.Hour))}, false},
		{"recent input", podActivity{Online: true, At: now, Working: ip(0), Idle: ip(1), Viewers: ip(1), LastInput: tp(now.Add(-14 * time.Minute))}, true},
		{"recent input, nobody attached any more", podActivity{Online: true, At: now, Working: ip(0), Idle: ip(1), Viewers: ip(0), LastInput: tp(now.Add(-time.Minute))}, true},
		{"input just past the window", podActivity{Online: true, At: now, Working: ip(0), Idle: ip(1), Viewers: ip(1), LastInput: tp(now.Add(-16 * time.Minute))}, false},
		{"mid-turn session, nobody attached", podActivity{Online: true, At: now, Working: ip(1), Idle: ip(0), Viewers: ip(0), LastInput: tp(time.Time{})}, true},
		{"only a background job beside an ended turn", podActivity{Online: true, At: now, Working: ip(1), Idle: ip(1), Viewers: ip(0), Background: 1, LastInput: tp(now.Add(-10 * time.Hour))}, false},
		{"background jobs and a watched session, no turn", podActivity{Online: true, At: now, Working: ip(3), Idle: ip(0), Viewers: ip(1), Watched: 1, Background: 2, LastInput: tp(time.Time{})}, false},
		{"mid-turn session beside a background job", podActivity{Online: true, At: now, Working: ip(2), Idle: ip(0), Viewers: ip(0), Background: 1, LastInput: tp(time.Time{})}, true},
		{"background job, recent input", podActivity{Online: true, At: now, Working: ip(1), Idle: ip(0), Viewers: ip(1), Background: 1, LastInput: tp(now.Add(-time.Minute))}, true},
		{"mid-turn session beside a watched one", podActivity{Online: true, At: now, Working: ip(2), Idle: ip(0), Viewers: ip(1), Watched: 1, LastInput: tp(time.Time{})}, true},
		{"old census: viewer, no last_input", podActivity{Online: true, At: now, Working: ip(0), Idle: ip(1), Viewers: ip(1)}, true},
		{"old census: viewers unknown", podActivity{Online: true, At: now, Working: ip(0), Idle: ip(1)}, true},
		{"old census: nobody", podActivity{Online: true, At: now, Working: ip(0), Idle: ip(1), Viewers: ip(0)}, false},
		{"no census", podActivity{Online: true, At: now}, true},
		{"no census but last_input", podActivity{Online: true, At: now, Viewers: ip(0), LastInput: tp(time.Time{})}, true},
		{"silent pod", podActivity{Online: false, At: now, Working: ip(3), Idle: ip(0), Viewers: ip(1)}, false},
	} {
		if got := podActWorking(c.a, now, win); got != c.want {
			t.Errorf("%s: working %v, want %v", c.name, got, c.want)
		}
	}
	// fleet.pod_active_input_minutes 0: input never holds
	a := podActivity{Online: true, At: now, Working: ip(0), Idle: ip(1), Viewers: ip(1), LastInput: tp(now)}
	if podActWorking(a, now, 0) {
		t.Fatal("window 0: input held the pod")
	}
}

// The census reads last_input and the watched-only sessions off park_metrics.
func TestPodActivityCensusLastInput(t *testing.T) {
	var a podActivity
	a.census(nil)
	if a.Working != nil || a.LastInput != nil {
		t.Fatalf("no census read as one: %+v", a)
	}
	w, i, v := 1, 0, 2
	at := 1797000000.5
	a.census(&control.ParkMetrics{SessionsWorking: &w, SessionsIdle: &i, Viewers: &v, IdleReasons: map[string]int{"watched": 1, "background": 2}, LastInput: &at})
	if a.Watched != 1 || a.Background != 2 || a.LastInput == nil || a.LastInput.Unix() != 1797000000 || *a.Viewers != 2 {
		t.Fatalf("census %+v", a)
	}
	zero := 0.0
	var b podActivity
	b.census(&control.ParkMetrics{SessionsWorking: &w, SessionsIdle: &i, LastInput: &zero})
	if b.LastInput == nil || !b.LastInput.IsZero() {
		t.Fatalf("last_input 0 is known-none, got %v", b.LastInput)
	}
	var c podActivity
	c.census(&control.ParkMetrics{SessionsWorking: &w, SessionsIdle: &i, Viewers: &v})
	if c.LastInput != nil {
		t.Fatal("an older node's census grew a last_input")
	}
}

// The waves: a pod whose person left a view attached and idle is admitted; one
// typed into within the window is held; an older census with a viewer is held.
func TestPodChannelIdleViewerAdmitted(t *testing.T) {
	r := newChanRig(t, 3)
	for _, pod := range r.pods {
		r.node(t, pod, "n1")
	}
	p := r.pods
	start := time.Now()
	at := start.Add(6 * time.Hour) // when moveToB moves the channel
	// p[0] watched for hours by an idle view; p[1] typed into a minute ago;
	// p[2] an older release's census with a viewer
	r.set[p[0]] = podActivity{Online: true, Working: ip(1), Idle: ip(0), Viewers: ip(2), Watched: 1, LastInput: tp(at.Add(-3 * time.Hour))}
	r.set[p[1]] = podActivity{Online: true, Working: ip(0), Idle: ip(1), Viewers: ip(1), LastInput: tp(at.Add(-time.Minute))}
	r.set[p[2]] = podActivity{Online: true, Working: ip(0), Idle: ip(1), Viewers: ip(1)}
	now := r.moveToB(t, start)
	if !now.Equal(at) {
		t.Fatalf("moveToB moved at %s, want %s", now, at)
	}
	if c := r.rec(t).Canary; c != p[0] {
		t.Fatalf("canary %q, want the idle-viewer pod %s", c, p[0])
	}
	r.on(p[0], shaB)
	if got := r.tick(now.Add(time.Minute)); len(got) != 0 {
		t.Fatalf("admitted %v: recent input and an old census with a viewer must hold", got)
	}
	rec := r.rec(t)
	if _, ok := rec.Held[p[1]]; !ok {
		t.Fatalf("the typed-into pod not held: %+v", rec.Held)
	}
	if _, ok := rec.Held[p[2]]; !ok {
		t.Fatalf("the old census with a viewer not held: %+v", rec.Held)
	}
	// the input ages past fleet.pod_active_input_minutes (default 15)
	if got := r.tick(now.Add(15 * time.Minute)); strings.Join(got, ",") != p[1] {
		t.Fatalf("input 15 min old: admitted %v, want [%s]", got, p[1])
	}
	r.handed(t, map[string]string{p[0]: shaB, p[1]: shaB, p[2]: shaA})
}

// fleet.pod_active_input_minutes moves the window.
func TestPodChannelActiveInputSetting(t *testing.T) {
	r := newChanRig(t, 2)
	setHubSetting(t, r.h.srv, PodActiveInputKey, "60")
	if got := r.h.srv.podActiveInput(); got != time.Hour {
		t.Fatalf("podActiveInput %v, want 1h", got)
	}
	setHubSetting(t, r.h.srv, PodActiveInputKey, "0")
	if got := r.h.srv.podActiveInput(); got != 0 {
		t.Fatalf("podActiveInput %v, want 0", got)
	}
	setHubSetting(t, r.h.srv, PodActiveInputKey, "")
	if got := r.h.srv.podActiveInput(); got != 15*time.Minute {
		t.Fatalf("default %v, want 15m", got)
	}
	hs, ok := hubSettings[PodActiveInputKey]
	if !ok || hs.def != "15" || hs.help == "" {
		t.Fatalf("%s not registered with default 15 and help: %+v", PodActiveInputKey, hs)
	}
	if _, bad := hs.check(r.h.srv, "1441"); bad == "" {
		t.Fatal("1441 minutes accepted")
	}
	if v, bad := hs.check(r.h.srv, " 30 "); bad != "" || v != "30" {
		t.Fatalf("30 refused: %q %q", v, bad)
	}
}

// The canary: never a working pod; a pod nobody is attached to before one with
// an idle viewer; an idle-viewer pod when it is the only one not working.
func TestPodChannelCanaryPrefersUnattached(t *testing.T) {
	attached := podChannelPod{pod: "u-a", node: "n1", online: true}
	quiet := podChannelPod{pod: "u-q", node: "n1", online: true, quiet: true}
	busy := podChannelPod{pod: "u-b", node: "n1", online: true, working: true}
	if c, ok := pickCanary([]podChannelPod{busy, attached, quiet}); !ok || c.pod != "u-q" {
		t.Fatalf("canary %+v %v, want the unattached u-q", c, ok)
	}
	if c, ok := pickCanary([]podChannelPod{busy, attached}); !ok || c.pod != "u-a" {
		t.Fatalf("canary %+v %v, want the idle-viewer u-a", c, ok)
	}
	if c, ok := pickCanary([]podChannelPod{busy}); ok {
		t.Fatalf("a working canary: %+v", c)
	}
}
