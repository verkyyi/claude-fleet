package store

import (
	"strings"
	"testing"
	"time"
)

// TestHubMoveRunsTheTargetHolds: a run both hubs hold is the target's — a run
// the source still has as running, finished and delivered on the target, is
// never put back; an attempt the target ran under another id is a conflict,
// listed; a schedule the target keeps (a newer revision) brings no runs; an
// ID result and a schedule page the target holds newer stand.
func TestHubMoveRunsTheTargetHolds(t *testing.T) {
	r := newHubMoveRig(t)
	at := r.now.Unix()
	// s1: the source's revision wins, so its runs come along
	for _, st := range []*Store{r.src, r.dst} {
		hmExec(t, st, `INSERT INTO fleet_schedule_runs (id, schedule_id, owner, endpoint, revision, slot, attempt, day, state, started)
			VALUES ('s1-y-1', 's1', ?, 'ep_old_a', 5, 'y', 1, '2026-01-02', 'running', ?)`, hmAlice, at)
	}
	hmExec(t, r.dst, `UPDATE fleet_schedule_runs SET state = 'succeeded', ended = ?, notified = 1, delivery_queued = 1 WHERE id = 's1-y-1'`, at+60)
	hmExec(t, r.src, `INSERT INTO fleet_schedule_runs (id, schedule_id, owner, endpoint, revision, slot, attempt, day, state, started)
		VALUES ('s1-z-src', 's1', ?, 'ep_src_a', 5, 'z', 1, '2026-01-03', 'succeeded', ?)`, hmAlice, at)
	hmExec(t, r.dst, `INSERT INTO fleet_schedule_runs (id, schedule_id, owner, endpoint, revision, slot, attempt, day, state, started)
		VALUES ('s1-z-dst', 's1', ?, 'ep_new_a', 5, 'z', 1, '2026-01-03', 'succeeded', ?)`, hmAlice, at)
	// s2 on the target is newer than the source's: kept, and the source's runs stay behind
	hmSchedule(t, r.src, "s2", hmAlice, "ep_src_a", "mac-a", "alice", 1, r.now)
	hmExec(t, r.src, `INSERT INTO fleet_schedule_runs (id, schedule_id, owner, endpoint, revision, slot, attempt, day, state, started)
		VALUES ('s2-a-1', 's2', ?, 'ep_src_a', 1, 'a', 1, '2026-01-04', 'succeeded', ?)`, hmAlice, at)
	// pages and results
	for _, st := range []*Store{r.src, r.dst} {
		hmExec(t, st, `INSERT INTO fleet_schedule_pages (schedule_id, owner, proposal_id, url) VALUES ('s1', ?, 'p-src', 'u-src')`, hmAlice)
		hmExec(t, st, `INSERT INTO fleet_id_results (id, seq, state, at) VALUES ('id-1', 1, 'src', 10)`)
	}
	hmExec(t, r.dst, `UPDATE fleet_schedule_pages SET proposal_id = 'p-dst' WHERE schedule_id = 's1'`)
	hmExec(t, r.dst, `UPDATE fleet_id_results SET state = 'dst', at = 20 WHERE id = 'id-1'`)

	rep, out := r.move(t, HubMoveOptions{})
	if !rep.OK() || rep.Residual != 0 {
		t.Fatalf("move:\n%s", out)
	}
	if got := hmStr(t, r.dst, `SELECT state || '/' || CAST(notified AS TEXT) || '/' || CAST(delivery_queued AS TEXT) FROM fleet_schedule_runs WHERE id = 's1-y-1'`); got != "succeeded/1/1" {
		t.Fatalf("the target's finished, delivered run is now %s:\n%s", got, out)
	}
	if hmCount(t, r.dst, `SELECT COUNT(*) FROM fleet_schedule_runs WHERE id = 's1-z-src'`) != 0 ||
		!strings.Contains(out, "fleet_schedule_runs s1-z-src: the target ran that slot's attempt as s1-z-dst") {
		t.Fatalf("an attempt the target ran under another id is not a listed conflict:\n%s", out)
	}
	if hmCount(t, r.dst, `SELECT COUNT(*) FROM fleet_schedule_runs WHERE id = 's2-a-1'`) != 0 {
		t.Fatalf("a kept schedule took the source's runs:\n%s", out)
	}
	if hmStr(t, r.dst, `SELECT proposal_id FROM fleet_schedule_pages WHERE schedule_id = 's1'`) != "p-dst" {
		t.Fatal("the target's page was overwritten")
	}
	if hmStr(t, r.dst, `SELECT state FROM fleet_id_results WHERE id = 'id-1' AND seq = 1`) != "dst" {
		t.Fatal("the target's newer ID result was overwritten")
	}
	if rep, out := r.move(t, HubMoveOptions{}); !rep.OK() || hmWrites(rep) != 0 {
		t.Fatalf("again:\n%s", out)
	}
}

// TestHubMoveOldEndpointNoMachine: the endpoint both hubs hold from before the
// split, not retired on the target but with no machine answering there: an
// open ID, an open record and a live preview bound to it go to the machine's
// rejoined endpoint, and the output names every mapping — the same endpoint
// kept only while it is online.
func TestHubMoveOldEndpointNoMachine(t *testing.T) {
	r := newHubMoveRig(t)
	split := r.now.Add(-7 * 24 * time.Hour)
	for _, st := range []*Store{r.src, r.dst} {
		hmEP(t, st, "ep_both_b", "mac-b", "bob", split, false)
	}
	hmExec(t, r.src, `UPDATE endpoints SET last_seen = ? WHERE endpoint_id = 'ep_both_b'`, r.now.Format(rfc))
	hmID(t, r.src, "id-7", hmBob, "GGGG", "ep_both_b", 2, r.now)
	hmTask(t, r.src, 8, "tok8s", hmBob, "", 1, r.now)
	hmExec(t, r.src, `UPDATE fleet_tasks SET execution_endpoint = 'ep_both_b', machine = 'mac-b', login = 'bob' WHERE id = 8`)
	hmExec(t, r.src, `INSERT INTO fleet_previews (id, owner, endpoint, machine, login, generation, token_hash, task_id, worker, socket, expires)
		VALUES ('pv-b', ?, 'ep_both_b', 'mac-b', 'bob', 'g1', 'h', 8, 'w', 's', ?)`, hmBob, r.now.Add(time.Hour).Unix())
	// a live one the same on both, online on the target: stays, and is said
	hmEP(t, r.dst, "ep_src_a", "mac-a", "alice", r.now, false)

	rep, out := r.move(t, HubMoveOptions{OnlineWithin: 15 * time.Minute})
	if !rep.OK() || rep.Residual != 0 {
		t.Fatalf("move:\n%s", out)
	}
	for q, want := range map[string]string{
		`SELECT endpoint_id FROM fleet_ids WHERE id = 'id-7'`:     "ep_new_b",
		`SELECT execution_endpoint FROM fleet_tasks WHERE id = 8`: "ep_new_b",
		`SELECT endpoint FROM fleet_previews WHERE id = 'pv-b'`:   "ep_new_b",
		`SELECT endpoint_id FROM fleet_ids WHERE id = 'id-2'`:     "ep_src_a",
	} {
		if got := hmStr(t, r.dst, q); got != want {
			t.Fatalf("%s: %s, want %s\n%s", q, got, want, out)
		}
	}
	if !strings.Contains(out, "ep_both_b (mac-b/bob) → ep_new_b") ||
		!strings.Contains(out, "ep_src_a (mac-a/alice) → ep_src_a (the same endpoint, online on the target)") {
		t.Fatalf("the mappings are not all printed:\n%s", out)
	}
}

// TestHubMoveDependencyFollowsTheNumber: an execution record waiting on a
// renumbered record (dependency_task) follows it.
func TestHubMoveDependencyFollowsTheNumber(t *testing.T) {
	r := newHubMoveRig(t)
	hmExec(t, r.dst, `INSERT INTO fleet_operations (id, fleet_id, action, request, actor, idem, status, created, updated, task_owner, task_ref, dependency_task)
		VALUES ('op-wait', '', 'blocker', '{}', 'carol', 'i-wait', 'pending', '', '', ?, 'T40', 'T2')`, hmCarol)
	rep, out := r.move(t, HubMoveOptions{})
	if !rep.OK() || rep.Residual != 0 {
		t.Fatalf("move:\n%s", out)
	}
	moved := "T" + hmStr(t, r.dst, `SELECT CAST(id AS TEXT) FROM fleet_tasks WHERE token = 'tok2t'`)
	if moved == "T2" {
		t.Fatalf("the target's T2 kept its number:\n%s", out)
	}
	if got := hmStr(t, r.dst, `SELECT dependency_task FROM fleet_operations WHERE id = 'op-wait'`); got != moved {
		t.Fatalf("the blocker waits on %s; its record is %s\n%s", got, moved, out)
	}
}

// TestHubMoveDryRunSaysTheLock: a dry run says how many writes and checks
// the lock would hold.
func TestHubMoveDryRunSaysTheLock(t *testing.T) {
	r := newHubMoveRig(t)
	rep, out := r.move(t, HubMoveOptions{DryRun: true})
	if !rep.OK() || rep.LockOps == 0 || !strings.Contains(out, "under the lock: ") {
		t.Fatalf("dry run:\n%s", out)
	}
}

// TestHubMoveExpiredOperationStands: an execution record expired on the
// target is the target's (its guard trigger refuses every change): kept,
// listed, the move goes through.
func TestHubMoveExpiredOperationStands(t *testing.T) {
	r := newHubMoveRig(t)
	early, late := r.now.Add(-2*time.Hour).Format(rfc), r.now.Add(-time.Hour).Format(rfc)
	hmOper(t, r.dst, "op-x", hmAlice, "T1", "alice", "i-x", early)
	hmExec(t, r.dst, `UPDATE fleet_operations SET status = 'expired' WHERE id = 'op-x'`)
	hmOper(t, r.src, "op-x", hmAlice, "T1", "alice", "i-x", late)
	rep, out := r.move(t, HubMoveOptions{})
	if !rep.OK() || rep.Residual != 0 || !strings.Contains(out, "fleet_operations op-x: expired on the target — kept") {
		t.Fatalf("move:\n%s", out)
	}
}
