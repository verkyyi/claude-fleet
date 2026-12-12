package store

import (
	"context"
	"errors"
	"strings"
	"testing"
	"time"
)

// The move's safety rails on a production target (the first review of the
// move-principals tool): only the people's rows change, the lock is short and
// bounded, a run again never takes the target back.

// hmDump is the target as a test compares it: the rows the move may touch.
func hmDump(t *testing.T, st *Store) string {
	t.Helper()
	var b strings.Builder
	for _, q := range []string{
		`SELECT id || ':' || token || ':' || outcome || ':' || updated_at FROM fleet_tasks ORDER BY id`,
		`SELECT id || ':' || endpoint || ':' || CAST(revision AS TEXT) || ':' || CAST(deleted AS TEXT) FROM fleet_schedules ORDER BY id`,
		`SELECT key || '=' || value FROM fleet_settings ORDER BY key`,
		`SELECT id || ':' || task_ref FROM fleet_operations ORDER BY id`,
		`SELECT id || ':' || CAST(task_id AS TEXT) FROM fleet_previews ORDER BY id`,
		`SELECT id || ':' || endpoint_id || ':' || CAST(seq AS TEXT) FROM fleet_ids ORDER BY id`,
	} {
		rows, err := st.write.Query(q)
		if err != nil {
			t.Fatalf("%s: %v", q, err)
		}
		for rows.Next() {
			var s string
			if err := rows.Scan(&s); err != nil {
				t.Fatal(err)
			}
			b.WriteString(s + "\n")
		}
		rows.Close()
	}
	top, err := taskCounter(context.Background(), st, st.write)
	if err != nil {
		t.Fatal(err)
	}
	b.WriteString("top " + strings.Repeat("|", int(top%50)))
	return b.String()
}

func hmOper(t *testing.T, st *Store, id, owner, ref, actor, idem, updated string) {
	t.Helper()
	hmExec(t, st, `INSERT INTO fleet_operations (id, fleet_id, action, request, actor, idem, status, created, updated, task_owner, task_ref)
		VALUES (?, '', 'worker_start', '{}', ?, ?, 'done', ?, ?, ?, ?)`, id, actor, idem, updated, updated, owner, ref)
}

func hmPreview(t *testing.T, st *Store, id, owner string, task int64, expires time.Time) {
	t.Helper()
	hmExec(t, st, `INSERT INTO fleet_previews (id, owner, endpoint, machine, login, generation, token_hash, task_id, worker, socket, expires)
		VALUES (?, ?, 'ep_src_a', 'mac-a', 'alice', 'g1', 'h', ?, 'w', 's', ?)`, id, owner, task, expires.Unix())
}

// TestHubMoveOperationsFollowTheNumber: a target record that gives up its
// number takes its execution records (fleet_operations.task_ref — readers
// match on the number alone) and its previews (task_id) along, whoever's it
// is; the people's own execution records and live previews move from the
// source; another person's stay.
func TestHubMoveOperationsFollowTheNumber(t *testing.T) {
	r := newHubMoveRig(t)
	at := r.now.Add(-time.Hour).UTC().Format(rfc)
	// the target's T5 is carol's (not moved); the source's T5 is alice's
	hmTask(t, r.src, 5, "tok5s", hmAlice, "", 1, r.now)
	hmTask(t, r.dst, 5, "tok5c", hmCarol, "succeeded", 1, r.now.Add(-time.Hour))
	hmOper(t, r.dst, "op-carol", hmCarol, "T5", "carol", "i1", at)  // carol's record's start
	hmOper(t, r.dst, "op-alice2", hmAlice, "T2", "alice", "i2", at) // the target's own T2's
	hmPreview(t, r.dst, "pv-carol", hmCarol, 5, r.now.Add(time.Hour))
	hmOper(t, r.src, "op-src", hmAlice, "T5", "alice", "i3", at)       // the source's T5's start
	hmOper(t, r.src, "op-src-carol", hmCarol, "T4", "carol", "i4", at) // not a person moved
	hmPreview(t, r.src, "pv-live", hmAlice, 5, r.now.Add(time.Hour))
	hmPreview(t, r.src, "pv-gone", hmAlice, 5, r.now.Add(-time.Hour))

	rep, out := r.move(t, HubMoveOptions{})
	if !rep.OK() || rep.Residual != 0 {
		t.Fatalf("move:\n%s", out)
	}
	carolNum := "T" + hmStr(t, r.dst, `SELECT CAST(id AS TEXT) FROM fleet_tasks WHERE token = 'tok5c'`)
	if carolNum == "T5" {
		t.Fatalf("carol's record kept T5:\n%s", out)
	}
	if got := hmStr(t, r.dst, `SELECT task_ref FROM fleet_operations WHERE id = 'op-carol'`); got != carolNum {
		t.Fatalf("carol's start says %s; her record is %s now\n%s", got, carolNum, out)
	}
	if got := hmStr(t, r.dst, `SELECT task_ref FROM fleet_operations WHERE id = 'op-alice2'`); got != "T8" {
		t.Fatalf("the renumbered T2's start says %s; want T8\n%s", got, out)
	}
	if got := hmStr(t, r.dst, `SELECT 'T' || CAST(task_id AS TEXT) FROM fleet_previews WHERE id = 'pv-carol'`); got != carolNum {
		t.Fatalf("carol's preview points at %s; want %s", got, carolNum)
	}
	// T5 on the target now reads only the moved record's history
	if n := hmCount(t, r.dst, `SELECT COUNT(*) FROM fleet_operations WHERE task_ref = 'T5'`); n != 1 ||
		hmStr(t, r.dst, `SELECT id FROM fleet_operations WHERE task_ref = 'T5'`) != "op-src" {
		t.Fatalf("T5's execution records on the target: %d\n%s", n, out)
	}
	if hmCount(t, r.dst, `SELECT COUNT(*) FROM fleet_operations WHERE id = 'op-src-carol'`) != 0 {
		t.Fatal("a person not moved had an execution record moved")
	}
	if hmCount(t, r.dst, `SELECT COUNT(*) FROM fleet_previews WHERE id = 'pv-live'`) != 1 ||
		hmCount(t, r.dst, `SELECT COUNT(*) FROM fleet_previews WHERE id = 'pv-gone'`) != 0 {
		t.Fatal("previews: the live one moves, the expired one does not")
	}
	if hmStr(t, r.dst, `SELECT endpoint FROM fleet_previews WHERE id = 'pv-live'`) != "ep_new_a" {
		t.Fatal("the moved preview is not on the machine's target endpoint")
	}
	if rep, out := r.move(t, HubMoveOptions{}); !rep.OK() || hmWrites(rep) != 0 {
		t.Fatalf("again:\n%s", out)
	}
}

// TestHubMoveScheduleNoMachineEndpoint: a schedule bound to the task runner
// (machine:task-runner, no endpoints row) or to no machine yet ("") is not a
// stale copy on an unknown endpoint — kept on the target, moved as it is from
// the source.
func TestHubMoveScheduleNoMachineEndpoint(t *testing.T) {
	r := newHubMoveRig(t)
	hmSchedule(t, r.dst, "s-runner-t", hmAlice, hmTaskRunner, "", "", 1, r.now)
	hmSchedule(t, r.dst, "s-none-t", hmAlice, "", "", "", 1, r.now)
	hmSchedule(t, r.src, "s-runner-s", hmBob, hmTaskRunner, "", "", 2, r.now)
	hmSchedule(t, r.src, "s-none-s", hmBob, "", "", "", 2, r.now)
	rep, out := r.move(t, HubMoveOptions{})
	if !rep.OK() || rep.Residual != 0 {
		t.Fatalf("move:\n%s", out)
	}
	for _, id := range []string{"s-runner-t", "s-none-t"} {
		if hmCount(t, r.dst, `SELECT deleted FROM fleet_schedules WHERE id = ?`, id) != 0 {
			t.Fatalf("%s was deleted as a stale copy:\n%s", id, out)
		}
	}
	if hmStr(t, r.dst, `SELECT endpoint FROM fleet_schedules WHERE id = 's-runner-s'`) != hmTaskRunner ||
		hmStr(t, r.dst, `SELECT endpoint FROM fleet_schedules WHERE id = 's-none-s'`) != "" {
		t.Fatalf("the source's schedules did not move as they are:\n%s", out)
	}
}

// TestHubMoveNeverGoesBack: the machines run against the target, which moves
// on; a move again (or after a rollback) leaves what the target changed later
// and lists it.
func TestHubMoveNeverGoesBack(t *testing.T) {
	r := newHubMoveRig(t)
	if rep, out := r.move(t, HubMoveOptions{}); !rep.OK() {
		t.Fatalf("move:\n%s", out)
	}
	later := r.now.Add(time.Hour).UTC().Format(rfc)
	hmExec(t, r.dst, `UPDATE fleet_tasks SET outcome = 'succeeded', state = 'succeeded', updated_at = ? WHERE id = 3`, later)
	hmExec(t, r.dst, `UPDATE fleet_schedules SET revision = 9 WHERE id = 's1'`)
	hmExec(t, r.dst, `UPDATE fleet_ids SET seq = 50 WHERE id = 'id-1'`)
	hmExec(t, r.dst, `INSERT INTO fleet_session_archives (owner, id, archived, archived_at) VALUES (?, 'id-1', 1, 4000000000)
		ON CONFLICT (owner, id) DO UPDATE SET archived = 1, archived_at = 4000000000`, hmAlice)
	hmExec(t, r.src, `INSERT INTO fleet_session_archives (owner, id, archived, archived_at) VALUES (?, 'id-1', 0, 3000000000)
		ON CONFLICT (owner, id) DO UPDATE SET archived = 0, archived_at = 3000000000`, hmAlice)
	before := hmDump(t, r.dst)
	rep, out := r.move(t, HubMoveOptions{})
	if !rep.OK() || rep.Residual != 0 {
		t.Fatalf("again:\n%s", out)
	}
	if got := hmDump(t, r.dst); got != before {
		t.Fatalf("a run again took the target back:\nbefore %s\nafter  %s\n%s", before, got, out)
	}
	if hmCount(t, r.dst, `SELECT archived FROM fleet_session_archives WHERE owner = ? AND id = 'id-1'`, hmAlice) != 1 {
		t.Fatalf("the target's later archive was undone:\n%s", out)
	}
	for _, want := range []string{"fleet_tasks T3: the target's", "fleet_schedules s1: the target's revision 9", "fleet_ids", "fleet_session_archives"} {
		if !strings.Contains(out, want) {
			t.Fatalf("%q is not listed as kept:\n%s", want, out)
		}
	}
}

// TestHubMoveOnlyNamed: only people, only the machines named — a shared
// owner, no machine, a machine with a person not named, a binding on a machine
// not named, a maintenance flag of a machine not named, an open v0 record.
func TestHubMoveOnlyNamed(t *testing.T) {
	for _, c := range []struct {
		name  string
		setup func(r *hubMoveRig)
		o     HubMoveOptions
		want  string
	}{
		{"operator", nil, HubMoveOptions{Principals: []string{hmAlice, hmBob, "operator"}}, "operator is not a person"},
		{"no-machines", nil, HubMoveOptions{Machines: []string{}}, "no machine named"},
		{"person-not-named", func(r *hubMoveRig) {
			hmExec(t, r.src, `INSERT INTO fleet_accounts (principal_id, hostname, login, state, requested_at, updated_at) VALUES (?, 'mac-a', 'carol', 'active', '', '')`, hmCarol)
		}, HubMoveOptions{}, "carry people not named: gh:9 (mac-a/carol)"},
		{"machine-not-named", nil, HubMoveOptions{Machines: []string{"mac-a"}}, "mac-b is not among the machines moved"},
		{"open-v0", func(r *hubMoveRig) {
			hmExec(t, r.dst, `UPDATE fleet_tasks SET outcome = '', authority_version = 0 WHERE id = 2`)
		}, HubMoveOptions{}, "still open"},
		{"not-on-target", func(r *hubMoveRig) {
			hmExec(t, r.dst, `DELETE FROM hub_users WHERE principal_id = ?`, hmBob)
		}, HubMoveOptions{}, hmBob + " has no hub user on the target"},
		// the target's T2 gives up its number; what names it there and cannot
		// follow it is refused, listed
		{"old-style-start", func(r *hubMoveRig) {
			hmExec(t, r.dst, `INSERT INTO fleet_operations (id, fleet_id, action, request, actor, idem, status, created, updated, task_owner, task_ref)
				VALUES ('op-old', '', 'worker_start', '{"params":{"dispatch":{"task":"T2"}}}', 'alice', 'i-old', 'succeeded', '', '', '', '')`)
		}, HubMoveOptions{}, "op-old (an old-style worker start naming T2"},
		{"expired-operation", func(r *hubMoveRig) {
			hmExec(t, r.dst, `INSERT INTO fleet_operations (id, fleet_id, action, request, actor, idem, status, created, updated, task_owner, task_ref)
				VALUES ('op-exp', '', 'worker_start', '{}', 'alice', 'i-exp', 'expired', '', '', ?, 'T2')`, hmAlice)
		}, HubMoveOptions{}, "op-exp (expired, T2)"},
	} {
		t.Run(c.name, func(t *testing.T) {
			r := newHubMoveRig(t)
			if c.setup != nil {
				c.setup(r)
			}
			before := hmDump(t, r.dst)
			rep, out := r.move(t, c.o)
			if rep.OK() || !strings.Contains(out, c.want) || !strings.Contains(out, "REFUSED") {
				t.Fatalf("want a refusal %q:\n%s", c.want, out)
			}
			if hmDump(t, r.dst) != before {
				t.Fatal("a refusal wrote")
			}
		})
	}
	t.Run("allow-partial-machine", func(t *testing.T) {
		r := newHubMoveRig(t)
		hmExec(t, r.src, `INSERT INTO fleet_accounts (principal_id, hostname, login, state, requested_at, updated_at) VALUES (?, 'mac-a', 'carol', 'active', '', '')`, hmCarol)
		if rep, out := r.move(t, HubMoveOptions{AllowPartialMachine: true}); !rep.OK() {
			t.Fatalf("--allow-partial-machine:\n%s", out)
		}
	})
	t.Run("maintenance-of-another-machine", func(t *testing.T) {
		r := newHubMoveRig(t)
		hmExec(t, r.src, `INSERT INTO fleet_accounts (principal_id, hostname, login, state, requested_at, updated_at) VALUES (?, 'pod-host', 'alice', 'active', '', '')`, hmAlice)
		hmExec(t, r.dst, `INSERT INTO fleet_settings (key, value, updated) VALUES ('fleet.node_maintenance.pod-host', 'shared', '')`)
		if rep, out := r.move(t, HubMoveOptions{}); !rep.OK() {
			t.Fatalf("move:\n%s", out)
		}
		if hmCount(t, r.dst, `SELECT COUNT(*) FROM fleet_settings WHERE key = 'fleet.node_maintenance.pod-host'`) != 1 {
			t.Fatal("a machine not named lost its maintenance flag")
		}
		if hmCount(t, r.dst, `SELECT COUNT(*) FROM fleet_settings WHERE key = 'fleet.node_maintenance.mac-a'`) != 0 {
			t.Fatal("a machine named kept its maintenance flag")
		}
	})
}

// TestHubMoveLiveHubMovesOn: a live target keeps writing what the plan does
// not rest on — an ID's events (seq), an endpoint's last_seen, a schedule's
// sync columns, a record the plan only renumbers (its title) — and the move
// still commits.
func TestHubMoveLiveHubMovesOn(t *testing.T) {
	r := newHubMoveRig(t)
	rep, out := r.move(t, HubMoveOptions{afterPlan: func() {
		hmExec(t, r.dst, `UPDATE fleet_ids SET seq = seq + 1 WHERE id = 'id-3'`)
		hmExec(t, r.dst, `UPDATE fleet_ids SET seq = seq + 1 WHERE id = 'id-9'`)
		hmExec(t, r.dst, `UPDATE endpoints SET last_seen = ? WHERE endpoint_id = 'ep_new_a'`, r.now.Add(time.Second).Format(rfc))
		hmExec(t, r.dst, `UPDATE fleet_schedules SET observed = '{"x":1}', sync_state = 'synced' WHERE id = 's2'`)
		hmExec(t, r.dst, `UPDATE fleet_tasks SET title = 'renamed' WHERE id = 2`)
	}})
	if !rep.OK() || rep.Residual != 0 {
		t.Fatalf("a live hub's own writes held the move back:\n%s", out)
	}
	if !strings.Contains(out, "under the lock: ") {
		t.Fatalf("no count of the writes under the lock:\n%s", out)
	}
}

// TestHubMoveTargetMovedOn: the target changes between the plan and the lock
// (a record numbered, a setting written) — nothing written, run again; the
// run again goes through.
func TestHubMoveTargetMovedOn(t *testing.T) {
	for _, c := range []struct {
		name   string
		change string
	}{
		{"a record numbered", `INSERT INTO fleet_tasks (id, token, owner, title, state, outcome, authority_version, created_at, updated_at) VALUES (40, 'tok40', 'gh:9', 't', 'accepted', '', 1, '', '')`},
		{"a record the plan updates changed", `UPDATE fleet_tasks SET title = 'changed', updated_at = '2000-01-01T00:00:00Z' WHERE id = 1`},
		{"a setting written", `INSERT INTO fleet_settings (key, value, updated) VALUES ('fleet.auto_assign.gh:1', 'on', '')`},
		{"an endpoint retired", `UPDATE endpoints SET retired_at = '2030-01-01T00:00:00Z' WHERE endpoint_id = 'ep_new_a'`},
	} {
		t.Run(c.name, func(t *testing.T) {
			r := newHubMoveRig(t)
			var mid string
			rep, out := r.move(t, HubMoveOptions{afterPlan: func() {
				hmExec(t, r.dst, c.change)
				mid = hmDump(t, r.dst)
			}})
			if rep.OK() || !strings.Contains(out, "changed since the plan") {
				t.Fatalf("want: changed since the plan\n%s", out)
			}
			if hmDump(t, r.dst) != mid {
				t.Fatal("a stale plan wrote")
			}
			if c.name == "an endpoint retired" {
				return // the machine must join again first
			}
			if rep, out := r.move(t, HubMoveOptions{}); !rep.OK() || rep.Residual != 0 {
				t.Fatalf("run again:\n%s", out)
			}
		})
	}
}

// TestHubMoveLockBounded (Postgres): the live hub is writing a table the move
// writes (a writer's ROW EXCLUSIVE: reads go on); the move waits LockTimeout, then gives up with nothing written.
func TestHubMoveLockBounded(t *testing.T) {
	r := newHubMoveRig(t)
	if !r.dst.d.pg() {
		t.Skip("table locks: Postgres (CCQUOTA_DB_URL)")
	}
	before := hmDump(t, r.dst)
	live, err := OpenMoveEnd(r.dstPath, MoveTargetExisting) // the live hub's own connection
	if err != nil {
		t.Fatal(err)
	}
	defer live.Close()
	ctx := context.Background()
	hold, err := live.write.BeginTx(ctx, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer hold.Rollback()
	if _, err := hold.ExecContext(ctx, `LOCK TABLE fleet_settings IN ROW EXCLUSIVE MODE`); err != nil {
		t.Fatal(err)
	}
	t0 := time.Now()
	rep, out := r.move(t, HubMoveOptions{LockTimeout: 300 * time.Millisecond})
	if rep.OK() || !strings.Contains(out, "the target hub is busy") {
		t.Fatalf("want: the target hub is busy\n%s", out)
	}
	if time.Since(t0) > 30*time.Second {
		t.Fatalf("waited %s", time.Since(t0))
	}
	hold.Rollback()
	if hmDump(t, r.dst) != before {
		t.Fatal("a move that had no lock wrote")
	}
	rep, out = r.move(t, HubMoveOptions{})
	if !rep.OK() || rep.Locked <= 0 || !strings.Contains(out, "tables were held") {
		t.Fatalf("the move after:\n%s", out)
	}
}

// TestHubMoveWritesTouchTheirRows: a write that touches another number of
// rows than it must (a row gone, two where one was meant) rolls the whole move
// back.
func TestHubMoveWritesTouchTheirRows(t *testing.T) {
	r := newHubMoveRig(t)
	dst, err := OpenMoveEnd(r.dstPath, MoveTargetExisting)
	if err != nil {
		t.Fatal(err)
	}
	defer dst.Close()
	before := hmDump(t, dst)
	p := &hubMovePlan{rep: &HubMoveReport{}}
	p.exec1(`DELETE FROM fleet_settings WHERE key = ?`, "fleet.node_maintenance.mac-a")
	p.exec1(`UPDATE fleet_tasks SET title = 'x' WHERE id = ?`, 999)
	err = hubMoveApply(context.Background(), dst, p, &HubMoveOptions{LockTimeout: time.Second, StatementTimeout: 10 * time.Second}, nil)
	if !errors.Is(err, errHubMoveStale) {
		t.Fatalf("err = %v; want errHubMoveStale", err)
	}
	if hmDump(t, dst) != before {
		t.Fatal("the first write stayed")
	}
}

// TestHubMoveWakesThePusher: a remote core's pusher reads credgate_push_seq;
// the move moves it, so the new settings and endpoints go on its next pass.
func TestHubMoveWakesThePusher(t *testing.T) {
	r := newHubMoveRig(t)
	if ok, err := r.dst.d.tableExists(r.dst.write, "credgate_push_seq"); err != nil || !ok {
		if err := r.dst.EnsureCredDocsSeq(r.now); err != nil {
			t.Fatal(err)
		}
	}
	seq := hmCount(t, r.dst, `SELECT seq FROM credgate_push_seq WHERE id = 1`)
	if rep, out := r.move(t, HubMoveOptions{}); !rep.OK() {
		t.Fatalf("move:\n%s", out)
	}
	if hmCount(t, r.dst, `SELECT seq FROM credgate_push_seq WHERE id = 1`) <= seq {
		t.Fatal("credgate_push_seq did not move")
	}
}

// TestHubMoveLeavesOtherMachines: an open ID on a machine that is not moving
// (a cloud pod, since retired) whose endpoint the target knows stays on that
// endpoint, listed; one on an endpoint the target does not know is refused.
func TestHubMoveLeavesOtherMachines(t *testing.T) {
	r := newHubMoveRig(t)
	for _, st := range []*Store{r.src, r.dst} {
		hmEP(t, st, "ep_pod", "pod-x", "podu", r.now.Add(-48*time.Hour), st == r.dst)
		hmID(t, st, "id-pod", hmAlice, "PODA", "ep_pod", 4, r.now.Add(-48*time.Hour))
	}
	rep, out := r.move(t, HubMoveOptions{})
	if !rep.OK() || rep.Residual != 0 {
		t.Fatalf("move:\n%s", out)
	}
	if hmStr(t, r.dst, `SELECT endpoint_id FROM fleet_ids WHERE id = 'id-pod'`) != "ep_pod" ||
		!strings.Contains(out, "live bindings left on machines not moved") || !strings.Contains(out, "ep_pod (pod-x/podu)") {
		t.Fatalf("the pod's ID:\n%s", out)
	}

	r = newHubMoveRig(t)
	hmEP(t, r.src, "ep_pod", "pod-x", "podu", r.now, false)
	hmID(t, r.src, "id-pod", hmAlice, "PODA", "ep_pod", 4, r.now)
	before := hmDump(t, r.dst)
	rep, out = r.move(t, HubMoveOptions{})
	if rep.OK() || !strings.Contains(out, "pod-x is not among the machines moved") || hmDump(t, r.dst) != before {
		t.Fatalf("an open ID on an endpoint the target does not know:\n%s", out)
	}
}

// TestHubMoveCodexEventOtherAccount: a Codex event is one hub-wide by
// (source, message_uuid) whatever its account; the target holding it under
// another account is "already there" — not inserted (the unique index would
// roll the whole move back), its hour not counted twice.
func TestHubMoveCodexEventOtherAccount(t *testing.T) {
	r := newHubMoveRig(t)
	at := r.now.Add(-2 * time.Hour).UTC().Format(rfc)
	hmExec(t, r.src, `INSERT INTO usage_events (source, account_uuid, endpoint_id, session_id, message_uuid, ts, input_tokens)
		VALUES ('codex', 'acct-1', 'ep_src_a', 'cx', 'm-cx', ?, 5)`, at)
	hmExec(t, r.dst, `INSERT INTO usage_events (source, account_uuid, endpoint_id, session_id, message_uuid, ts, input_tokens)
		VALUES ('codex', 'acct-other', 'ep_new_a', 'cx', 'm-cx', ?, 5)`, at)
	rep, out := r.move(t, HubMoveOptions{})
	if !rep.OK() || rep.Residual != 0 {
		t.Fatalf("move:\n%s", out)
	}
	if n := hmCount(t, r.dst, `SELECT COUNT(*) FROM usage_events WHERE message_uuid = 'm-cx'`); n != 1 {
		t.Fatalf("m-cx on the target %d times", n)
	}
}

// TestHubMoveCopiesEndpointsApart: the endpoints the usage history names come
// along retired with a token hash nobody's token has — one per row, as the
// unique index on token_hash wants.
func TestHubMoveCopiesEndpointsApart(t *testing.T) {
	r := newHubMoveRig(t)
	at := r.now.Add(-2 * time.Hour).UTC().Format(rfc)
	hmExec(t, r.src, `INSERT INTO usage_events (source, account_uuid, endpoint_id, session_id, message_uuid, ts, input_tokens)
		VALUES ('claude', 'acct-1', 'ep_src_b', 'sb', 'm-b', ?, 5)`, at)
	rep, out := r.move(t, HubMoveOptions{})
	if !rep.OK() || rep.Residual != 0 {
		t.Fatalf("move:\n%s", out)
	}
	if n := hmCount(t, r.dst, `SELECT COUNT(*) FROM endpoints WHERE endpoint_id IN ('ep_src_a', 'ep_src_b') AND retired_at IS NOT NULL`); n != 2 {
		t.Fatalf("%d source endpoint(s) copied retired; want 2\n%s", n, out)
	}
}

// TestHubMoveUsageArrivesMeanwhile: the live hub takes one of the events
// (a node re-sent its scan) between the plan and the write — the history
// batches skip it, the move goes through, the event is there once.
func TestHubMoveUsageArrivesMeanwhile(t *testing.T) {
	r := newHubMoveRig(t)
	rep, out := r.move(t, HubMoveOptions{afterPlan: func() {
		hmExec(t, r.dst, `INSERT INTO usage_events (source, account_uuid, endpoint_id, session_id, message_uuid, ts, input_tokens)
			VALUES ('claude', 'acct-1', 'ep_new_a', 'sess', 'm-1', ?, 10)`, r.now.Add(-time.Hour).UTC().Format(rfc))
	}})
	if !rep.OK() || !strings.Contains(out, "usage_events: 1 added, 1 there already") {
		t.Fatalf("move:\n%s", out)
	}
	if n := hmCount(t, r.dst, `SELECT COUNT(*) FROM usage_events WHERE message_uuid = 'm-1'`); n != 1 {
		t.Fatalf("m-1 on the target %d times", n)
	}
}

// TestHubMoveKeptStillFollowsTheMachine: a row the target keeps (newer) but
// whose live binding is on the machine's retired endpoint is rebound to the
// endpoint the machine rejoined on — content the target's, binding current.
func TestHubMoveKeptStillFollowsTheMachine(t *testing.T) {
	r := newHubMoveRig(t)
	hmID(t, r.src, "id-k", hmAlice, "KEPT", "ep_old_a", 3, r.now.Add(-48*time.Hour))
	hmID(t, r.dst, "id-k", hmAlice, "KEPT", "ep_old_a", 9, r.now.Add(-24*time.Hour)) // more events on the target
	hmSchedule(t, r.src, "s-k", hmAlice, "ep_old_a", "mac-a", "alice", 2, r.now)
	hmSchedule(t, r.dst, "s-k", hmAlice, "ep_old_a", "mac-a", "alice", 7, r.now) // edited on the target
	rep, out := r.move(t, HubMoveOptions{})
	if !rep.OK() || rep.Residual != 0 {
		t.Fatalf("move:\n%s", out)
	}
	if hmStr(t, r.dst, `SELECT endpoint_id FROM fleet_ids WHERE id = 'id-k'`) != "ep_new_a" || hmCount(t, r.dst, `SELECT seq FROM fleet_ids WHERE id = 'id-k'`) != 9 {
		t.Fatalf("the kept ID:\n%s", out)
	}
	if hmStr(t, r.dst, `SELECT endpoint FROM fleet_schedules WHERE id = 's-k'`) != "ep_new_a" || hmCount(t, r.dst, `SELECT revision FROM fleet_schedules WHERE id = 's-k'`) != 7 {
		t.Fatalf("the kept schedule:\n%s", out)
	}
}
