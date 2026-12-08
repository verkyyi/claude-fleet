package store

import (
	"path/filepath"
	"reflect"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/shared/model"
)

// Credential gateway §8 #6: limit_snapshots carries who filed a reading. A
// database from before the column upgrades by adding it alone — every old row
// reads exactly as before and says 'hub' (which filed every one of them), the
// pass is repeatable, and a new row keeps its own source. Both legs run it:
// on Postgres the store under test is the Postgres database.
func TestLimitsSourceColumnUpgrade(t *testing.T) {
	s := openTestPath(t, filepath.Join(t.TempDir(), "limits.db"))
	reset := time.Date(2026, 12, 1, 5, 0, 0, 0, time.UTC)
	at := time.Date(2026, 11, 30, 9, 30, 0, 0, time.UTC)
	old := &model.LimitsSnapshot{AccountUUID: "acc", EndpointID: "ep", ObservedAt: at,
		FiveHour: model.Window{Utilization: 41.5, ResetsAt: &reset}, SevenDay: model.Window{Utilization: 12},
		Scoped:         []model.ScopedWindow{{Kind: "weekly_scoped", Model: "Opus", Utilization: 7, IsActive: true}},
		ExtraUsageJSON: `{"x":1}`, SpendJSON: `{"y":2}`, RawJSON: `{}`}

	// an old database: no column, a row written the old way
	if _, err := s.write.Exec(`ALTER TABLE limit_snapshots DROP COLUMN source`); err != nil {
		t.Fatal(err)
	}
	if _, err := s.write.Exec(`INSERT INTO limit_snapshots (account_uuid, endpoint_id, observed_at,
		five_hour_pct, five_hour_resets_at, seven_day_pct, seven_day_resets_at,
		scoped_json, extra_usage_json, spend_json, raw_json) VALUES (?,?,?,?,?,?,?,?,?,?,?)`,
		"acc", "ep", fmtTime(at), 41.5, fmtTimePtr(&reset), 12.0, nil,
		`[{"kind":"weekly_scoped","model":"Opus","surface":"","utilization":7,"resets_at":null,"is_active":true}]`, `{"x":1}`, `{"y":2}`, `{}`); err != nil {
		t.Fatal(err)
	}
	var before [10]any
	readRaw := func() [10]any {
		t.Helper()
		var r [10]any
		row := s.read.QueryRow(`SELECT account_uuid, endpoint_id, observed_at, five_hour_pct, five_hour_resets_at,
			seven_day_pct, seven_day_resets_at, scoped_json, extra_usage_json, spend_json FROM limit_snapshots`)
		var a, e, o, sc, x, sp string
		var f5, s7 float64
		var r5, r7 *string
		if err := row.Scan(&a, &e, &o, &f5, &r5, &s7, &r7, &sc, &x, &sp); err != nil {
			t.Fatal(err)
		}
		r = [10]any{a, e, o, f5, r5, s7, r7, sc, x, sp}
		return r
	}
	before = readRaw()

	for i := 0; i < 2; i++ { // the pass is repeatable
		if err := migrate(s.write); err != nil {
			t.Fatalf("migrate #%d: %v", i+1, err)
		}
	}
	if after := readRaw(); !reflect.DeepEqual(before, after) {
		t.Fatalf("an old row changed:\n before %v\n after  %v", before, after)
	}
	got, err := s.LatestLimitsFrom("acc", "ep")
	if err != nil || got == nil {
		t.Fatal(got, err)
	}
	if got.Source != LimitsSourceHub {
		t.Fatalf("an old row's source = %q; want %q", got.Source, LimitsSourceHub)
	}
	got.Source = ""
	want := *old
	want.RawJSON = "" // never read back
	if !reflect.DeepEqual(*got, want) {
		t.Fatalf("an old row reads differently:\n got  %+v\n want %+v", *got, want)
	}

	// new rows: unnamed = the hub's, the core's keep their own
	if err := s.InsertLimits(&model.LimitsSnapshot{AccountUUID: "acc2", EndpointID: "ep", ObservedAt: at}); err != nil {
		t.Fatal(err)
	}
	if err := s.InsertLimits(&model.LimitsSnapshot{AccountUUID: "acc3", EndpointID: "ep", ObservedAt: at, Source: LimitsSourceCore}); err != nil {
		t.Fatal(err)
	}
	for acc, src := range map[string]string{"acc2": LimitsSourceHub, "acc3": LimitsSourceCore} {
		if l, err := s.LatestLimitsFrom(acc, ""); err != nil || l == nil || l.Source != src {
			t.Fatalf("%s: %+v %v; want source %q", acc, l, err, src)
		}
	}
}
