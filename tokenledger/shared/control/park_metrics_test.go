package control

import "testing"

// LastInput sums as the newest over fleets that each said; one that did not
// (an older node, a machine that is no person's pod) makes it unknown.
func TestParkMetricsLastInputAdd(t *testing.T) {
	f := func(v float64) *float64 { return &v }
	sum := EmptyParkMetrics()
	sum.Add(&ParkMetrics{LastInput: f(100), Viewers: new(int)})
	sum.Add(&ParkMetrics{LastInput: f(50), Viewers: new(int)})
	if sum.LastInput == nil || *sum.LastInput != 100 {
		t.Fatalf("newest of 100, 50: %v", sum.LastInput)
	}
	sum.Add(&ParkMetrics{Viewers: new(int)})
	if sum.LastInput != nil {
		t.Fatalf("a fleet that did not say left %v", *sum.LastInput)
	}
	if e := EmptyParkMetrics(); e.LastInput == nil || *e.LastInput != 0 {
		t.Fatal("the empty census is not «known, no input»")
	}
}
