package api

import (
	"encoding/json"
	"strings"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// A codex_shape_gap audit (credgate AffinityBind sent a request the classifier
// could not read whole on its conversation's account) raises one alert per
// gap signature, keeps counting while it recurs, and clears after a quiet day.
func TestCodexShapeGapAlert(t *testing.T) {
	st := usageSilentStore(t)
	srv := &Server{Store: st}
	t0 := time.Now().UTC().Truncate(time.Second)
	note := func(worker string, g credgate.CodexShapeGap, at time.Time) {
		b, _ := json.Marshal(g)
		credHub{srv}.AuditWorker("credproxy", worker, "", credgate.AuditCodexShapeGap, "", string(b), at)
	}
	audio := credgate.CodexShapeGap{Decision: "source_account", Gaps: []string{"content[].type:input_audio", "content[].input_audio.key:format"}, References: 40}
	note("w1", audio, t0)
	note("w1", audio, t0.Add(10*time.Second)) // same worker inside a minute: not rewritten
	note("w2", audio, t0.Add(20*time.Second))
	note("w3", credgate.CodexShapeGap{Decision: "worker_origin", References: 1, Unrecorded: 1}, t0)

	subs, err := st.OpenFleetAlertSubjects(store.AlertCodexShapeGap, "")
	if err != nil || len(subs) != 2 {
		t.Fatal(subs, err)
	}
	sub := "content[].input_audio.key:format,content[].type:input_audio" // sorted
	raw, _, ok, err := st.OpenFleetAlert(store.AlertCodexShapeGap, sub)
	if err != nil || !ok {
		t.Fatal(subs, err)
	}
	var d codexShapeGapDetail
	if err := json.Unmarshal([]byte(raw), &d); err != nil || d.Count != 2 || strings.Join(d.Workers, " ") != "w1 w2" || !d.LastAt.Equal(t0.Add(20*time.Second)) {
		t.Fatalf("%s %v", raw, err)
	}
	if _, _, ok, _ := st.OpenFleetAlert(store.AlertCodexShapeGap, "unrecorded_reference"); !ok {
		t.Fatal("an unrecorded reference is its own gap")
	}

	srv.CodexShapeGapTick(t0.Add(23 * time.Hour))
	if subs, _ := st.OpenFleetAlertSubjects(store.AlertCodexShapeGap, ""); len(subs) != 2 {
		t.Fatal("cleared inside a day", subs)
	}
	note("w3", credgate.CodexShapeGap{Decision: "worker_origin", References: 1, Unrecorded: 1}, t0.Add(23*time.Hour))
	srv.CodexShapeGapTick(t0.Add(25 * time.Hour))
	if subs, _ := st.OpenFleetAlertSubjects(store.AlertCodexShapeGap, ""); len(subs) != 1 || subs[0] != "unrecorded_reference" {
		t.Fatal("a quiet day clears only the quiet gap", subs)
	}
	// seen again after it cleared: raised afresh
	note("w4", audio, t0.Add(26*time.Hour))
	if _, raised, ok, _ := st.OpenFleetAlert(store.AlertCodexShapeGap, sub); !ok || !raised.Equal(t0.Add(26*time.Hour)) {
		t.Fatal(ok, raised)
	}
}
