package api

import (
	"strings"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// fakeBoxDisk makes boxDiskStat answer used% of a 242 GB disk.
func fakeBoxDisk(t *testing.T, used *float64) {
	t.Helper()
	old := boxDiskStat
	boxDiskStat = func(string) (boxDiskUsage, error) {
		total := uint64(242e9)
		return boxDiskUsage{Total: total, Avail: uint64(float64(total) * (100 - *used) / 100), Files: 100, Ffree: 90}, nil
	}
	t.Cleanup(func() { boxDiskStat = old })
}

func openBoxDisk(t *testing.T, s *Server, kind string) bool {
	t.Helper()
	_, _, ok, err := s.Store.OpenFleetAlert(kind, boxDiskSubject)
	must(t, err)
	return ok
}

func countBoxDisk(t *testing.T, s *Server, kind string) int {
	t.Helper()
	all, err := s.Store.FleetAlerts(1000)
	must(t, err)
	n := 0
	for _, a := range all {
		if a.Kind == kind {
			n++
		}
	}
	return n
}

// The box's disk raises box_disk_high at 75% and box_disk_full at 80% — the
// kubelet evicts at 85% (imagefs.available < 15% on one filesystem) — once per
// episode, cleared only 2 points under its line, so a disk sitting on a line
// does not raise and clear every tick (BREAK-IT box-disk-near-eviction).
func TestBoxDiskAlarmEpisodes(t *testing.T) {
	h := newFleetHarness(t)
	s := h.srv
	s.BoxDiskPath = "/releases"
	used := 70.0
	fakeBoxDisk(t, &used)
	now := time.Now()
	tick := func(u float64) {
		used, now = u, now.Add(nodeAlertTick)
		s.BoxDiskTick(now)
	}
	tick(70)
	if openBoxDisk(t, s, store.AlertBoxDiskHigh) || openBoxDisk(t, s, store.AlertBoxDiskFull) {
		t.Fatal("70% raised an alert")
	}
	for _, u := range []float64{75, 76, 74.5, 75.2} { // on the warn line: one episode
		tick(u)
	}
	if !openBoxDisk(t, s, store.AlertBoxDiskHigh) || openBoxDisk(t, s, store.AlertBoxDiskFull) {
		t.Fatal("75%: want box_disk_high only")
	}
	if n := countBoxDisk(t, s, store.AlertBoxDiskHigh); n != 1 {
		t.Fatalf("box_disk_high raised %d times in one episode", n)
	}
	tick(80.4) // the page line
	tick(81)
	if !openBoxDisk(t, s, store.AlertBoxDiskFull) || countBoxDisk(t, s, store.AlertBoxDiskFull) != 1 {
		t.Fatal("80%: want one box_disk_full")
	}
	tick(78.5) // under the page line but inside its gap: stays
	if !openBoxDisk(t, s, store.AlertBoxDiskFull) {
		t.Fatal("box_disk_full cleared 1.5 points under its line")
	}
	tick(77) // space freed
	if openBoxDisk(t, s, store.AlertBoxDiskFull) || !openBoxDisk(t, s, store.AlertBoxDiskHigh) {
		t.Fatal("77%: want box_disk_full cleared, box_disk_high still open")
	}
	tick(60)
	if openBoxDisk(t, s, store.AlertBoxDiskHigh) {
		t.Fatal("60%: box_disk_high still open")
	}
	tick(76) // a new episode is a new alert
	if n := countBoxDisk(t, s, store.AlertBoxDiskHigh); n != 2 {
		t.Fatalf("second episode: box_disk_high rows %d, want 2", n)
	}
	// the pushed message says how full, how much is left, and where the runbook is
	all, err := s.Store.FleetAlerts(1000)
	must(t, err)
	for _, a := range all {
		if a.Kind != store.AlertBoxDiskFull {
			continue
		}
		m := alertMessage(a)
		for _, w := range []string{"box_disk_full", "80.4%", "GB free", "85%", "deploy/aws/README.md"} {
			if !strings.Contains(m, w) {
				t.Errorf("message lacks %q:\n%s", w, m)
			}
		}
	}
}

// No CCQUOTA_BOX_DISK_PATH: nothing read, nothing raised — every other hub as
// before; an unreadable path raises nothing either.
func TestBoxDiskAlarmOffAddsNothing(t *testing.T) {
	h := newFleetHarness(t)
	s := h.srv
	read := false
	old := boxDiskStat
	boxDiskStat = func(string) (boxDiskUsage, error) { read = true; return boxDiskUsage{Total: 100, Avail: 1}, nil }
	t.Cleanup(func() { boxDiskStat = old })
	s.BoxDiskTick(time.Now())
	if read || openBoxDisk(t, s, store.AlertBoxDiskFull) {
		t.Fatal("no path: the disk was read or an alert raised")
	}
	boxDiskStat = statBoxDisk
	s.BoxDiskPath = "/no/such/path/for/box/disk"
	s.BoxDiskTick(time.Now())
	if openBoxDisk(t, s, store.AlertBoxDiskHigh) || openBoxDisk(t, s, store.AlertBoxDiskFull) {
		t.Fatal("an unreadable path raised an alert")
	}
	t.Setenv("CCQUOTA_BOX_DISK_PATH", " /releases ")
	if got := BoxDiskPathFromEnv(); got != "/releases" {
		t.Fatalf("BoxDiskPathFromEnv = %q", got)
	}
}
