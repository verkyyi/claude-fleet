package store

import (
	"bytes"
	"context"
	"encoding/json"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// The two-hub rig of `ccquota db move-principals`: one database, split — the
// same rows written into both — then each hub going on alone. The source (the
// hub the people leave) and the target (where they go, their machines joined
// there already) each get what that hub did after the split, so every kind of
// collision the move must handle is here:
//
//   - T1: the same record on both, the target's an old copy → the source's wins
//   - T2: the source's record of a moved person; the target's T2 is ANOTHER
//     record (finished) → renumbered above both hubs' highest
//   - T3: only the source has it → inserted
//   - T4: the source's is a person's not moved; the target's T4 is a moved
//     person's other record → listed, left
//   - I1: an ID on both, the target's an old copy on a retired endpoint →
//     the source's, bound to the target's online endpoint of that machine
//   - I2: a short code another of the owner's IDs holds on the target
//   - S1: a schedule on both, the target's copy on the retired endpoint
//   - S2: the target's own copy, on the retired endpoint, the source does
//     not have → deleted
//   - S3: only the source's → inserted, bound to the new endpoint
//   - usage: two events and their hour; one hour the target already has from
//     the new endpoint (a re-sent scan) → not counted twice
//   - settings: maintenance on a moved machine → removed; auto-assign per
//     person → off; another difference → listed
type hubMoveRig struct {
	srcPath, dstPath string
	src, dst         *Store
	now              time.Time
}

const (
	hmAlice = "gh:1"
	hmBob   = "gh:2"
	hmCarol = "gh:9" // not moved
)

func hmExec(t *testing.T, st *Store, q string, args ...any) {
	t.Helper()
	if _, err := st.write.Exec(q, args...); err != nil {
		t.Fatalf("%s: %v", q, err)
	}
}

func hmTask(t *testing.T, st *Store, id int64, tok, owner, outcome string, v int, at time.Time) {
	t.Helper()
	ts := at.UTC().Format(rfc)
	hmExec(t, st, `INSERT INTO fleet_tasks (id, token, owner, title, machine, login, state, outcome, authority_version, fid, created_at, updated_at)
		VALUES (?, ?, ?, ?, 'mac-a', 'alice', 'accepted', ?, ?, ?, ?, ?)`, id, tok, owner, "task "+tok, outcome, v, "fid-"+tok, ts, ts)
}

func hmEP(t *testing.T, st *Store, id, host, user string, seen time.Time, retired bool) {
	t.Helper()
	var ret any
	if retired {
		ret = seen.UTC().Format(rfc)
	}
	hmExec(t, st, `INSERT INTO endpoints (endpoint_id, account_uuid, hostname, os_user, token_hash, enrolled_at, last_seen, retired_at)
		VALUES (?, NULL, ?, ?, ?, ?, ?, ?)`, id, host, user, "hash-"+id, seen.UTC().Format(rfc), seen.UTC().Format(rfc), ret)
}

func hmID(t *testing.T, st *Store, id, owner, short, ep string, seq int, at time.Time) {
	t.Helper()
	hmExec(t, st, `INSERT INTO fleet_ids (id, owner, code, short, endpoint_id, machine, login, seq, updated_at)
		VALUES (?, ?, ?, ?, ?, 'mac-a', 'alice', ?, ?)`, id, owner, short+"XYZ", short, ep, seq, at.UTC().Format(rfc))
}

func hmSchedule(t *testing.T, st *Store, id, owner, ep, host, login string, rev int64, at time.Time) {
	t.Helper()
	spec, _ := json.Marshal(map[string]any{"id": id, "revision": rev, "name": "s " + id, "prompt": "p", "cron": "0 8 * * *",
		"timezone": "Asia/Shanghai", "enabled": true, "deleted": false, "delivery": map[string]any{}})
	hmExec(t, st, `INSERT INTO fleet_schedules (id, owner, endpoint, hostname, login, revision, spec, slots, deleted, sync_state, updated, created)
		VALUES (?, ?, ?, ?, ?, ?, ?, 1, 0, 'synced', ?, ?)`, id, owner, ep, host, login, rev, string(spec), at.Unix(), at.Unix())
}

func newHubMoveRig(t *testing.T) *hubMoveRig {
	t.Helper()
	dir := t.TempDir()
	r := &hubMoveRig{srcPath: filepath.Join(dir, "source.db"), dstPath: filepath.Join(dir, "target.db"),
		now: time.Now().UTC().Truncate(time.Second)}
	split := r.now.Add(-7 * 24 * time.Hour)
	r.src, r.dst = openTestPath(t, r.srcPath), openTestPath(t, r.dstPath)
	for _, st := range []*Store{r.src, r.dst} {
		if err := st.EnsureNodes(); err != nil {
			t.Fatal(err)
		}
		// before the split: the same rows on both
		hmEP(t, st, "ep_old_a", "mac-a.local", "alice", split, false)
		for _, p := range [][2]string{{hmAlice, "alice"}, {hmBob, "bob"}, {hmCarol, "carol"}} {
			hmExec(t, st, `INSERT INTO fleet_principals (principal_id, login, created_at) VALUES (?, ?, ?)`, p[0], p[1], split.Format(rfc))
		}
		// the people are on both hubs (they signed in to the target before the move)
		hmExec(t, st, `INSERT INTO hub_users (principal_id, login, role, added_at) VALUES (?, 'alice', 'user', ?), (?, 'bob', 'user', ?), (?, 'carol', 'user', ?)`,
			hmAlice, split.Format(rfc), hmBob, split.Format(rfc), hmCarol, split.Format(rfc))
		hmTask(t, st, 1, "tok1", hmAlice, "", 1, split)
		hmID(t, st, "id-1", hmAlice, "AAAA", "ep_old_a", 3, split)
		hmID(t, st, "id-3", hmAlice, "CCCC", "ep_old_a", 3, split)
		hmExec(t, st, `INSERT INTO fleet_id_natives (id, n, seq, native) VALUES ('id-1', 1, 1, 'n1')`)
		hmSchedule(t, st, "s1", hmAlice, "ep_old_a", "mac-a", "alice", 2, split)
	}
	s, d := r.src, r.dst
	// the source after the split: its own endpoints for the two machines
	hmExec(t, s, `UPDATE endpoints SET retired_at = ? WHERE endpoint_id = 'ep_old_a'`, split.Format(rfc))
	hmEP(t, s, "ep_src_a", "mac-a", "alice", r.now, false)
	hmEP(t, s, "ep_src_b", "mac-b", "bob", r.now, false)
	hmExec(t, s, `INSERT INTO fleet_accounts (principal_id, hostname, login, state, requested_at, updated_at) VALUES (?, 'mac-a', 'alice', 'active', ?, ?), (?, 'mac-b', 'bob', 'active', ?, ?)`,
		hmAlice, r.now.Format(rfc), r.now.Format(rfc), hmBob, r.now.Format(rfc), r.now.Format(rfc))
	hmExec(t, s, `UPDATE fleet_tasks SET outcome = 'cancelled', state = 'cancelled', updated_at = ? WHERE id = 1`, r.now.Format(rfc))
	hmTask(t, s, 2, "tok2s", hmAlice, "", 1, r.now) // open: a session on mac-a carries T2
	hmTask(t, s, 3, "tok3s", hmBob, "", 1, r.now)
	hmTask(t, s, 4, "tok4s", hmCarol, "succeeded", 1, r.now)
	hmTask(t, s, 7, "tok7s", hmCarol, "", 1, r.now) // the source's highest
	hmExec(t, s, `UPDATE fleet_ids SET endpoint_id = 'ep_src_a', seq = 7 WHERE id = 'id-1'`)
	hmExec(t, s, `INSERT INTO fleet_id_natives (id, n, seq, native) VALUES ('id-1', 2, 5, 'n2')`)
	hmID(t, s, "id-2", hmAlice, "BBBB", "ep_src_a", 2, r.now)
	hmExec(t, s, `UPDATE fleet_schedules SET endpoint = 'ep_src_a', revision = 5 WHERE id = 's1'`)
	hmSchedule(t, s, "s3", hmBob, "ep_src_b", "mac-b", "bob", 1, r.now)
	hmExec(t, s, `INSERT INTO fleet_schedule_manual (id, schedule_id, owner, created) VALUES ('m1', 's3', ?, ?)`, hmBob, r.now.Unix())
	hmExec(t, s, `INSERT INTO fleet_schedule_runs (id, schedule_id, owner, endpoint, revision, slot, attempt, day, state, started)
		VALUES ('s1-x-1', 's1', ?, 'ep_src_a', 5, 'x', 1, '2026-01-01', 'succeeded', ?)`, hmAlice, r.now.Unix())
	hmExec(t, s, `INSERT INTO accounts (account_uuid, first_seen, last_seen) VALUES ('acct-1', ?, ?)`, split.Format(rfc), r.now.Format(rfc))
	h1 := r.now.Add(-3 * time.Hour).Truncate(time.Hour)
	h2 := r.now.Add(-2 * time.Hour).Truncate(time.Hour)
	old := r.now.Add(-30 * 24 * time.Hour)
	for i, e := range []struct {
		msg string
		at  time.Time
	}{{"m-1", h1.Add(time.Minute)}, {"m-2", h1.Add(2 * time.Minute)}, {"m-3", h2.Add(time.Minute)}, {"m-old", old}} {
		hmExec(t, s, `INSERT INTO usage_events (source, account_uuid, endpoint_id, session_id, message_uuid, ts, input_tokens)
			VALUES ('claude', 'acct-1', 'ep_src_a', 'sess', ?, ?, ?)`, e.msg, e.at.Format(rfc), 10+i)
	}
	for _, h := range []time.Time{h1, h2, old.Truncate(time.Hour)} {
		hmExec(t, s, `INSERT INTO usage_hourly (hour, account_uuid, endpoint_id, session_id, os_user, events, input_tokens, min_ts, max_ts)
			VALUES (?, 'acct-1', 'ep_src_a', 'sess', 'alice', 1, 10, ?, ?)`, hourKey(h), h.Format(rfc), h.Format(rfc))
	}
	hmExec(t, s, `INSERT INTO fleet_settings (key, value, updated) VALUES ('fleet.spares', 'off', ?)`, r.now.Format(rfc))

	// the target after the split: the old endpoint retired, the machines
	// joined again (new endpoints, online)
	hmExec(t, d, `UPDATE endpoints SET retired_at = ? WHERE endpoint_id = 'ep_old_a'`, split.Format(rfc))
	hmEP(t, d, "ep_new_a", "mac-a", "alice", r.now, false)
	hmEP(t, d, "ep_new_b", "mac-b.example", "bob", r.now, false)
	hmTask(t, d, 2, "tok2t", hmAlice, "cancelled", 1, split.Add(time.Hour)) // another record, finished
	hmTask(t, d, 4, "tok4t", hmAlice, "succeeded", 1, split.Add(time.Hour))
	hmID(t, d, "id-9", hmAlice, "BBBB", "ep_new_a", 1, r.now) // takes id-2's short
	hmExec(t, s, `UPDATE fleet_ids SET endpoint_id = 'ep_src_a', seq = 4 WHERE id = 'id-3'`)
	hmExec(t, d, `UPDATE fleet_ids SET endpoint_id = 'ep_new_a', seq = 9 WHERE id = 'id-3'`) // pushed since the join
	hmSchedule(t, d, "s2", hmAlice, "ep_old_a", "mac-a", "alice", 3, split)
	hmExec(t, d, `INSERT INTO usage_events (source, account_uuid, endpoint_id, session_id, message_uuid, ts, input_tokens)
		VALUES ('claude', 'acct-1', 'ep_new_a', 'sess', 'm-3', ?, 12)`, h2.Add(time.Minute).Format(rfc)) // the scan re-sent
	hmExec(t, d, `INSERT INTO accounts (account_uuid, first_seen, last_seen) VALUES ('acct-1', ?, ?)`, split.Format(rfc), r.now.Format(rfc))
	hmExec(t, d, `INSERT INTO fleet_settings (key, value, updated) VALUES ('fleet.node_maintenance.mac-a', 'moving', ?), ('fleet.spares', 'on', ?), ('fleet.site_trial_code', 'tc-not-for-the-log', ?)`,
		r.now.Format(rfc), r.now.Format(rfc), r.now.Format(rfc))
	return r
}

// open opens both ends as the command does.
func (r *hubMoveRig) move(t *testing.T, o HubMoveOptions) (*HubMoveReport, string) {
	t.Helper()
	src, err := OpenMoveEnd(r.srcPath, MoveSource)
	if err != nil {
		t.Fatal(err)
	}
	defer src.Close()
	dst, err := OpenMoveEnd(r.dstPath, MoveTargetExisting)
	if err != nil {
		t.Fatal(err)
	}
	defer dst.Close()
	var out bytes.Buffer
	if o.Principals == nil {
		o.Principals = []string{hmAlice, hmBob}
	}
	if o.Machines == nil {
		o.Machines = []string{"mac-a", "mac-b"}
	}
	if o.UsageSince.IsZero() {
		o.UsageSince = r.now.Add(-7 * 24 * time.Hour)
	}
	o.Out, o.Now = &out, r.now
	rep, err := HubMove(context.Background(), src, dst, o)
	if err != nil {
		t.Fatalf("%v\n%s", err, out.String())
	}
	return rep, out.String()
}

func hmCount(t *testing.T, st *Store, q string, args ...any) int64 {
	t.Helper()
	var n int64
	if err := st.write.QueryRow(q, args...).Scan(&n); err != nil {
		t.Fatalf("%s: %v", q, err)
	}
	return n
}

func hmStr(t *testing.T, st *Store, q string, args ...any) string {
	t.Helper()
	var s string
	if err := st.write.QueryRow(q, args...).Scan(&s); err != nil {
		t.Fatalf("%s: %v", q, err)
	}
	return s
}

func hmTable(rep *HubMoveReport, name string) HubMoveTable {
	for _, t := range rep.Tables {
		if t.Table == name {
			return *t
		}
	}
	return HubMoveTable{}
}

// TestHubMove: a dry run writes nothing; the move does every case above in
// one go; a second run finds nothing to do.
func TestHubMove(t *testing.T) {
	r := newHubMoveRig(t)
	before := hmCount(t, r.dst, `SELECT COUNT(*) FROM fleet_tasks`)
	rep, out := r.move(t, HubMoveOptions{DryRun: true})
	if !rep.OK() || hmCount(t, r.dst, `SELECT COUNT(*) FROM fleet_tasks`) != before ||
		hmStr(t, r.dst, `SELECT owner FROM fleet_tasks WHERE id = 2`) != hmAlice || hmTable(rep, "fleet_tasks").Renumbered != 1 {
		t.Fatalf("dry run:\n%s", out)
	}
	if hmStr(t, r.dst, `SELECT token FROM fleet_tasks WHERE id = 2`) != "tok2t" {
		t.Fatal("a dry run wrote")
	}

	rep, out = r.move(t, HubMoveOptions{})
	if !rep.OK() || !rep.Checked || rep.Residual != 0 {
		t.Fatalf("move:\n%s", out)
	}
	// tasks: T2 is the moved record now — a session carrying T2 reads its
	// own (open) record, never the other one's "cancelled"
	got, err := r.dst.ResolveFleetTask(hmAlice, "T2")
	if err != nil || got.token != "tok2s" || got.Outcome != "" {
		t.Fatalf("T2 on the target = %+v, %v; want the moved, open record\n%s", got, err, out)
	}
	// ... and the other record kept everything but its number: above both
	// hubs' highest (7, the source's), its outcome and ID intact
	if n := hmCount(t, r.dst, `SELECT id FROM fleet_tasks WHERE token = 'tok2t'`); n != 8 {
		t.Fatalf("renumbered to T%d; want T8\n%s", n, out)
	}
	if hmStr(t, r.dst, `SELECT outcome FROM fleet_tasks WHERE token = 'tok2t'`) != "cancelled" ||
		hmStr(t, r.dst, `SELECT fid FROM fleet_tasks WHERE token = 'tok2t'`) != "fid-tok2t" {
		t.Fatal("the renumbered record changed")
	}
	if !strings.Contains(out, "T2 → T8") || !strings.Contains(out, "T4 (gh:1") || !strings.Contains(out, "a person's not moved — left") {
		t.Fatalf("the renumbered / left records are not listed:\n%s", out)
	}
	if hmStr(t, r.dst, `SELECT outcome FROM fleet_tasks WHERE id = 1`) != "cancelled" || hmStr(t, r.dst, `SELECT token FROM fleet_tasks WHERE id = 3`) != "tok3s" ||
		hmStr(t, r.dst, `SELECT token FROM fleet_tasks WHERE id = 4`) != "tok4t" {
		t.Fatalf("T1 / T3 / T4:\n%s", out)
	}
	// the counter: the next record is past both hubs' highest and the renumbered one
	next, err := r.dst.CreateFleetTask(FleetTask{Owner: hmAlice, Title: "after"}, "after", r.now)
	if err != nil || next.ID != 9 {
		t.Fatalf("the next record is T%d (%v); want T9", next.ID, err)
	}
	// IDs: the source's, on the target's online endpoint of that machine
	if ep := hmStr(t, r.dst, `SELECT endpoint_id FROM fleet_ids WHERE id = 'id-1'`); ep != "ep_new_a" {
		t.Fatalf("id-1 is on %s; want ep_new_a", ep)
	}
	if hmCount(t, r.dst, `SELECT seq FROM fleet_ids WHERE id = 'id-1'`) != 7 || hmCount(t, r.dst, `SELECT COUNT(*) FROM fleet_id_natives WHERE id = 'id-1'`) != 2 {
		t.Fatal("id-1's events")
	}
	if hmCount(t, r.dst, `SELECT seq FROM fleet_ids WHERE id = 'id-3'`) != 9 {
		t.Fatal("id-3: the target's newer events were overwritten")
	}
	if s := hmStr(t, r.dst, `SELECT short FROM fleet_ids WHERE id = 'id-2'`); s != "BBBBX" || !strings.Contains(out, "short BBBB is another") {
		t.Fatalf("id-2's short = %s\n%s", s, out)
	}
	// schedules
	if hmStr(t, r.dst, `SELECT endpoint FROM fleet_schedules WHERE id = 's1'`) != "ep_new_a" ||
		hmCount(t, r.dst, `SELECT revision FROM fleet_schedules WHERE id = 's1'`) != 5 ||
		hmStr(t, r.dst, `SELECT sync_state FROM fleet_schedules WHERE id = 's1'`) != "pending" {
		t.Fatalf("s1:\n%s", out)
	}
	if hmCount(t, r.dst, `SELECT deleted FROM fleet_schedules WHERE id = 's2'`) != 1 ||
		!strings.Contains(hmStr(t, r.dst, `SELECT spec FROM fleet_schedules WHERE id = 's2'`), `"deleted":true`) {
		t.Fatalf("s2 (on a retired endpoint, the source has none) is not deleted:\n%s", out)
	}
	if hmStr(t, r.dst, `SELECT endpoint FROM fleet_schedules WHERE id = 's3'`) != "ep_new_b" ||
		hmStr(t, r.dst, `SELECT schedule_id FROM fleet_schedule_manual WHERE id = 'm1'`) != "s3" ||
		hmStr(t, r.dst, `SELECT endpoint FROM fleet_schedule_runs WHERE id = 's1-x-1'`) != "ep_new_a" {
		t.Fatalf("s3 / its manual start / s1's run:\n%s", out)
	}
	// usage: from the window only; the re-sent hour not twice
	if n := hmCount(t, r.dst, `SELECT COUNT(*) FROM usage_events WHERE endpoint_id = 'ep_src_a'`); n != 2 {
		t.Fatalf("events copied = %d; want 2 (m-old is before the window, m-3 is there already)\n%s", n, out)
	}
	if n := hmCount(t, r.dst, `SELECT COUNT(*) FROM usage_hourly WHERE endpoint_id = 'ep_src_a'`); n != 1 {
		t.Fatalf("hourly rows copied = %d; want 1\n%s", n, out)
	}
	if hmStr(t, r.dst, `SELECT token_hash FROM endpoints WHERE endpoint_id = 'ep_src_a'`) != "moved:no-token:ep_src_a" ||
		hmStr(t, r.dst, `SELECT COALESCE(retired_at, '') FROM endpoints WHERE endpoint_id = 'ep_src_a'`) == "" {
		t.Fatal("the source's endpoint is not a retired row on the target")
	}
	// settings
	set, _ := r.dst.FleetSettings()
	if set["fleet.auto_assign.gh:1"] != "off" || set["fleet.auto_assign.gh:2"] != "off" || set["fleet.node_maintenance.mac-a"] != "" || set["fleet.spares"] != "on" {
		t.Fatalf("settings = %v", set)
	}
	if !strings.Contains(out, `fleet.spares: source "off" · target "on"`) {
		t.Fatalf("the difference is not listed:\n%s", out)
	}
	if !strings.Contains(out, "after the lock, usage_events: 2 added, 0 there already") || !strings.Contains(out, "the target's tables were held") {
		t.Fatalf("the usage history is not added after the lock:\n%s", out)
	}
	if !strings.Contains(out, `fleet.auto_assign.gh:1 = off (was "")`) {
		t.Fatalf("the switch written is not shown as it is:\n%s", out)
	}
	// a code that lets someone in is listed by its length only
	if strings.Contains(out, "tc-not-for-the-log") || !strings.Contains(out, "fleet.site_trial_code: only the target <18 bytes>") {
		t.Fatalf("a trial code's value is printed, or the setting is not listed:\n%s", out)
	}

	// again: nothing to do, nothing renumbered twice
	rep, out = r.move(t, HubMoveOptions{})
	for _, tb := range rep.Tables {
		if tb.Insert+tb.Update+tb.Delete+tb.Renumbered != 0 {
			t.Fatalf("a second run wrote %s:\n%s", tb.Table, out)
		}
	}
	if hmCount(t, r.dst, `SELECT COUNT(*) FROM fleet_tasks WHERE token = 'tok2t'`) != 1 || hmCount(t, r.dst, `SELECT id FROM fleet_tasks WHERE token = 'tok2t'`) != 8 {
		t.Fatal("renumbered again")
	}
}

// TestHubMoveRefusals: each refusal writes nothing at all.
func TestHubMoveRefusals(t *testing.T) {
	for _, c := range []struct {
		name string
		prep func(t *testing.T, r *hubMoveRig)
		o    HubMoveOptions
		want string
	}{
		{"machine-not-joined", func(t *testing.T, r *hubMoveRig) {
			hmExec(t, r.dst, `DELETE FROM endpoints WHERE endpoint_id = 'ep_new_b'`)
		}, HubMoveOptions{}, "no endpoint online for mac-b/bob"},
		{"machine-offline", func(t *testing.T, r *hubMoveRig) {
			hmExec(t, r.dst, `UPDATE endpoints SET last_seen = ? WHERE endpoint_id = 'ep_new_b'`, r.now.Add(-time.Hour).Format(rfc))
		}, HubMoveOptions{OnlineWithin: 15 * time.Minute}, "no endpoint online for mac-b/bob"},
		{"two-endpoints", func(t *testing.T, r *hubMoveRig) {
			hmEP(t, r.dst, "ep_new_b2", "mac-b", "bob", r.now, false)
		}, HubMoveOptions{}, "2 endpoints online"},
		{"open-record", func(t *testing.T, r *hubMoveRig) {
			hmExec(t, r.dst, `UPDATE fleet_tasks SET outcome = '' WHERE id = 2`)
		}, HubMoveOptions{}, "still open"},
		{"schedule-limit", func(t *testing.T, r *hubMoveRig) {
			hmSchedule(t, r.dst, "s4", hmAlice, "ep_new_a", "mac-a", "alice", 1, r.now)
		}, HubMoveOptions{ScheduleLimits: ScheduleOverrides{hmAlice: {Tasks: 1, DailySlots: 48}}}, "schedule limit: gh:1 would hold 2"},
	} {
		t.Run(c.name, func(t *testing.T) {
			r := newHubMoveRig(t)
			c.prep(t, r)
			snap := hubMoveSnap(t, r.dst)
			rep, out := r.move(t, c.o)
			if rep.OK() || !strings.Contains(out, c.want) || !strings.Contains(out, "REFUSED — nothing written") {
				t.Fatalf("want a refusal %q:\n%s", c.want, out)
			}
			if got := hubMoveSnap(t, r.dst); got != snap {
				t.Fatalf("a refused move wrote:\nbefore %s\nafter  %s", snap, got)
			}
		})
	}
	// the open record, renumbered on purpose
	r := newHubMoveRig(t)
	hmExec(t, r.dst, `UPDATE fleet_tasks SET outcome = '' WHERE id = 2`)
	rep, out := r.move(t, HubMoveOptions{RenumberOpen: true})
	if !rep.OK() || !strings.Contains(out, "T2 → T8") || !strings.Contains(out, "OPEN") {
		t.Fatalf("--renumber-open:\n%s", out)
	}
	// an endpoint named by hand
	r = newHubMoveRig(t)
	hmExec(t, r.dst, `DELETE FROM endpoints WHERE endpoint_id = 'ep_new_b'`)
	hmEP(t, r.dst, "ep_other", "mac-z", "bob", r.now, false)
	rep, out = r.move(t, HubMoveOptions{EndpointMap: map[string]string{"ep_src_b": "ep_other"}})
	if !rep.OK() || hmStr(t, r.dst, `SELECT endpoint FROM fleet_schedules WHERE id = 's3'`) != "ep_other" {
		t.Fatalf("--map-endpoint:\n%s", out)
	}
}

// TestHubMoveCounter: with no number to give up, the target's counter is still
// raised past the source's highest — a record the target opens next never
// takes a number a moved session may carry. --task-floor raises it further.
func TestHubMoveCounter(t *testing.T) {
	r := newHubMoveRig(t)
	hmExec(t, r.dst, `DELETE FROM fleet_tasks WHERE id IN (2, 4)`)
	if rep, out := r.move(t, HubMoveOptions{}); !rep.OK() || len(rep.Renumbered) != 0 {
		t.Fatalf("move:\n%s", out)
	}
	next, err := r.dst.CreateFleetTask(FleetTask{Owner: hmAlice, Title: "after"}, "after", r.now)
	if err != nil || next.ID != 8 {
		t.Fatalf("the next record is T%d (%v); want T8 (the source's highest is T7)", next.ID, err)
	}
	if rep, out := r.move(t, HubMoveOptions{TaskFloor: 100}); !rep.OK() || !strings.Contains(out, "the next record is T101") {
		t.Fatalf("--task-floor:\n%s", out)
	}
	next, err = r.dst.CreateFleetTask(FleetTask{Owner: hmAlice, Title: "after floor"}, "after-floor", r.now)
	if err != nil || next.ID != 101 {
		t.Fatalf("after --task-floor 100 the next record is T%d (%v); want T101", next.ID, err)
	}
}

// hubMoveSnap is every table the move writes, counted, plus the counter.
func hubMoveSnap(t *testing.T, st *Store) string {
	t.Helper()
	var b strings.Builder
	for _, tb := range []string{"fleet_tasks", "fleet_ids", "fleet_id_natives", "fleet_schedules", "fleet_schedule_runs",
		"fleet_schedule_manual", "fleet_schedule_owners", "usage_events", "usage_hourly", "endpoints", "accounts", "fleet_settings"} {
		b.WriteString(tb + "=" + strings.TrimSpace(hmStr(t, st, `SELECT CAST(COUNT(*) AS TEXT) FROM `+tb)) + " ")
	}
	b.WriteString("T2=" + hmStr(t, st, `SELECT token FROM fleet_tasks WHERE id = 2`))
	top, err := taskCounter(context.Background(), st, st.write)
	if err != nil {
		t.Fatal(err)
	}
	b.WriteString(" top=" + strings.TrimSpace(hmStr(t, st, `SELECT CAST(? AS TEXT)`, top)))
	return b.String()
}

// TestHubMoveSameRecordTwoNumbers: a record opened on the target just before
// the split reached the source later under a new number (same token). On the
// target it holds a number the source gave another, still open record of the
// same person. It is the same record, so it takes the source's number — no
// renumber above the top, no refusal for "another open record" — and what
// points at its old number follows. Two records whose numbers the hubs
// swapped trade places through numbers nobody holds.
func TestHubMoveSameRecordTwoNumbers(t *testing.T) {
	r := newHubMoveRig(t)
	at := r.now.Add(-time.Hour)
	hmTask(t, r.src, 5, "tokA", hmAlice, "", 1, at)          // the source's new record, open
	hmTask(t, r.src, 6, "tokX", hmAlice, "cancelled", 1, at) // the record both have
	hmTask(t, r.dst, 5, "tokX", hmAlice, "", 1, at)          // ... under the target's number, open there
	hmTask(t, r.dst, 9, "tokC", hmAlice, "", 1, at)          // the target's own, a child of its T5
	hmExec(t, r.dst, `UPDATE fleet_tasks SET parent_task = 'T5' WHERE id = 9`)
	hmTask(t, r.src, 11, "tokP", hmBob, "", 1, at) // swapped
	hmTask(t, r.src, 12, "tokQ", hmBob, "", 1, at)
	hmTask(t, r.dst, 11, "tokQ", hmBob, "", 1, at)
	hmTask(t, r.dst, 12, "tokP", hmBob, "", 1, at)

	rep, out := r.move(t, HubMoveOptions{})
	if !rep.OK() || !rep.Checked || rep.Residual != 0 {
		t.Fatalf("move:\n%s", out)
	}
	for id, tok := range map[int64]string{5: "tokA", 6: "tokX", 11: "tokP", 12: "tokQ", 9: "tokC"} {
		if got := hmStr(t, r.dst, `SELECT token FROM fleet_tasks WHERE id = ?`, id); got != tok {
			t.Fatalf("T%d on the target is %s; want %s\n%s", id, got, tok, out)
		}
	}
	if hmStr(t, r.dst, `SELECT outcome FROM fleet_tasks WHERE id = 6`) != "cancelled" {
		t.Fatalf("the same record did not take the source's state:\n%s", out)
	}
	if got := hmStr(t, r.dst, `SELECT parent_task FROM fleet_tasks WHERE id = 9`); got != "T6" {
		t.Fatalf("the child points at %s; want T6 (its parent's new number)\n%s", got, out)
	}
	if !strings.Contains(out, "T5 → T6") || !strings.Contains(out, "the same record") || strings.Contains(out, "REFUSED") {
		t.Fatalf("the listing:\n%s", out)
	}
	if n := hmCount(t, r.dst, `SELECT COUNT(*) FROM fleet_tasks WHERE id < 0`); n != 0 {
		t.Fatalf("%d record(s) left on a temporary number", n)
	}
	if rep, out := r.move(t, HubMoveOptions{}); !rep.OK() || hmWrites(rep) != 0 {
		t.Fatalf("again:\n%s", out)
	}
}

func hmWrites(rep *HubMoveReport) int64 {
	var n int64
	for _, t := range rep.Tables {
		n += t.Insert + t.Update + t.Delete + t.Renumbered
	}
	return n
}
