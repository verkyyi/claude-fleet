package store

import (
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"sort"
	"strconv"
	"strings"
	"time"
)

// Moving named people — and the machines that are theirs — from one hub's
// database to another's (`ccquota db move-principals`; docs/dev/CREDGATE-CUTOVER.md
// «把机器从一个 hub 搬到另一个 hub»). Two hubs that were one database once (a copy
// taken, then each serving on its own) have both gone on numbering tasks, minting
// IDs and changing schedules since; this brings what the source holds for those
// people into the target, with the target's own rows left as they are — or, where
// a number means two different things, renumbered and listed.
//
// Credentials are not moved (credgate migrate's rows): both hubs read one core.
//
// What moves, and how a row on both sides is judged — a row on both sides is
// the one changed LAST, the source's on a tie: the machines may already run
// against the target, and a run again (or after a rollback) never takes the
// target back to an older state; every row the target keeps is listed.
//
//   - fleet_tasks (owner ∈ the people): by number. The same number holding the
//     same record (its token): the later updated_at. The same record under two
//     numbers (opened on the target just before the split, reached the source
//     later): it takes the source's number. The same number holding ANOTHER
//     record on the target: the target's is renumbered above both hubs' highest
//     (its token, ID and code stay; parent_task, the IDs' task and aliases,
//     fleet_operations.task_ref / dependency_task and fleet_previews.task_id
//     follow), the source's takes the number. A renumber refused: the target holds
//     an expired operation naming the number (its guard trigger keeps it) or an
//     old-style worker start naming it only in its request. A target record still open (no outcome, not finished —
//     any version) is not renumbered unless asked (RenumberOpen). Then the task
//     counter is raised past the source's highest.
//   - fleet_operations (task_owner ∈ the people): by id, the later updated; one
//     expired on the target stands.
//     fleet_previews (owner ∈ the people, not expired): by id.
//   - fleet_ids, fleet_id_natives, fleet_history_hides: the more events (seq);
//     fleet_session_archives: the later archived_at; fleet_id_results by (id,
//     seq), the later at. A short code another of the owner's IDs holds on the
//     target is lengthened and listed.
//   - fleet_schedules (+ runs, manual starts, pages): the higher revision — the
//     source's spec on a tie or above, sent to the machine again (pending). A
//     target copy of one of the people's schedules on an endpoint that is
//     retired (or the target does not know) and that the source does not have is
//     deleted (marked deleted); one bound to no machine endpoint ("" or the task
//     runner's machine:task-runner) is not. The owners' limits are checked first.
//     A schedule the target keeps brings nothing of the source's; runs and pages
//     are added by id, the target's standing where both hold one; an attempt the
//     target ran under another run id is a conflict.
//   - usage (UsageSince): usage_events and usage_hourly of the people's endpoints
//     from that hour on, with the endpoints (retired) and accounts they name.
//     Events by their dedup key; hourly rows by their key, inserted only where the
//     target has none — an hour whose events the target already holds from another
//     endpoint (a node that re-sent its scan) is skipped whole, never counted twice
//     (so a partly re-sent hour is undercounted, never double).
//   - settings: fleet.auto_assign.<person> = off for each person moved;
//     fleet.node_maintenance.<machine> removed for each machine named
//     (Machines); every other difference listed, never changed.
//
// A live binding (an open ID or record, a schedule, a running run, a live
// preview) goes to the machine's endpoint online on the target; the same
// endpoint both hold only while it is online there. Every mapping is listed.
//
// Only people (a hub user on both hubs: the move creates none) move — never a shared owner such as "operator" — and
// only the machines named; a machine named with a person on it who is not named
// is refused (unless AllowPartialMachine).
//
// The plan is made with nothing held. Then one transaction on the target: its
// tables locked one by one in a fixed order under one bounded wait (LockTimeout, all tables together; Postgres), every target read the
// plan rests on read again — only the columns its decisions use (hmCheckCols);
// anything changed is a refusal, run again — the writes, each update guarded by
// its row's version (hmGuard) and each touching exactly the rows it must, the counter raised, the
// pusher's sequence moved, commit. Held for seconds, reported. A refusal writes
// nothing. A second run plans nothing.

// HubMoveOptions steer HubMove.
type HubMoveOptions struct {
	// Principals are the people moved (each a hub user on the source).
	Principals []string
	// UsageSince: usage from this hour on moves; zero = no usage.
	UsageSince time.Time
	// OnlineWithin: a target endpoint is online when it reported this recently
	// (0 = every endpoint not retired).
	OnlineWithin time.Duration
	// EndpointMap names a target endpoint for a source endpoint by hand.
	EndpointMap map[string]string
	// ScheduleLimits are the target's per-owner limits (its
	// CCQUOTA_FLEET_SCHEDULE_LIMITS); nil = the defaults.
	ScheduleLimits ScheduleOverrides
	// TaskFloor raises the target's task counter to at least this.
	TaskFloor int64
	// RenumberOpen lets an open target record be renumbered.
	RenumberOpen bool
	// Machines are the machines moved (first label of the host name): only
	// their maintenance flags are cleared, only their endpoints mapped, and
	// every person with a login on them must be named (or AllowPartialMachine).
	Machines            []string
	AllowPartialMachine bool
	// LockTimeout bounds the wait for ALL the target's table locks together
	// (default 10s; taken one by one in hubMoveLocked's order, each waiting
	// only what is left): not had in time ⇒ nothing written, run again later.
	LockTimeout time.Duration
	// StatementTimeout bounds each statement under the lock (default 60s).
	StatementTimeout time.Duration
	// afterPlan runs between the plan and the lock (tests: the target moving on meanwhile).
	afterPlan func()
	DryRun    bool
	Now       time.Time
	Out       io.Writer
}

// HubMoveTable is one table's line of the report.
type HubMoveTable struct {
	Table                                       string
	Read, Target                                int64
	Insert, Update, Delete, Same, Kept, Skipped int64
	Conflicts, Renumbered                       int64
	Notes                                       []string
}

// HubMoveRenumber is one target record that gave up its number.
type HubMoveRenumber struct {
	Owner      string
	From, To   int64
	Open       bool
	State      string
	Outcome    string
	Title      string
	Machine    string
	Login      string
	ForeignNum bool // the source holds this number for a person not moved
	SameRecord bool // the same record (token) under the source's number: it takes that number
}

// HubMoveReport is the whole move.
type HubMoveReport struct {
	Tables     []*HubMoveTable
	Endpoints  []string // source endpoint → target endpoint, one line each
	Renumbered []HubMoveRenumber
	// Conflicts: one line each — kept as the target had them.
	Conflicts []string
	// Refusals: nothing was written.
	Refusals []string
	// Settings: what was set, removed, and every other difference.
	Settings     []string
	SettingsDiff []string
	TaskTop      int64 // the task counter after the move
	Residual     int   // writes a second plan still finds (after a move)
	ResidualOps  []string
	Checked      bool
	// Locked: how long the target's tables were held (a move that wrote).
	Locked time.Duration
	// Kept: rows the target holds newer than the source's (left, listed).
	Kept []string
	// Left: endpoints of machines not moved that live bindings stay on.
	Left []string
	// OthersLive: live records of people NOT named bound to the machines
	// moved (an open task, an open ID, a schedule) — a refusal, listed.
	OthersLive []string
	// Bulk: the history rows added after the lock, per table.
	Bulk []string
	// LockOps / LockChecks: the writes and the target reads checked again
	// under the lock (a dry run shows them too)
	LockOps, LockChecks int
}

// OK is a move with no refusal.
func (r *HubMoveReport) OK() bool { return len(r.Refusals) == 0 }

func (r *HubMoveReport) table(name string) *HubMoveTable {
	for _, t := range r.Tables {
		if t.Table == name {
			return t
		}
	}
	t := &HubMoveTable{Table: name}
	r.Tables = append(r.Tables, t)
	return t
}

func (r *HubMoveReport) refuse(f string, a ...any) {
	s := fmt.Sprintf(f, a...)
	for _, x := range r.Refusals {
		if x == s {
			return
		}
	}
	r.Refusals = append(r.Refusals, s)
}

// hmq is what both a *sql.DB and a *sql.Tx answer.
type hmq interface {
	QueryContext(ctx context.Context, q string, args ...any) (*sql.Rows, error)
	QueryRowContext(ctx context.Context, q string, args ...any) *sql.Row
	ExecContext(ctx context.Context, q string, args ...any) (sql.Result, error)
}

// hmRows is one table's rows as read.
type hmRows struct {
	cols *credCols
	key  []string
	rows [][]any
	by   map[string][]any
}

func (h *hmRows) get(row []any, col string) any { return row[h.cols.idx[col]] }
func (h *hmRows) str(row []any, col string) string {
	return strings.TrimPrefix(strings.TrimPrefix(moveNorm(h.get(row, col)), "s"), "n")
}
func (h *hmRows) num(row []any, col string) int64 {
	n, _ := strconv.ParseInt(h.str(row, col), 10, 64)
	return n
}
func (h *hmRows) set(row []any, col string, v any) { row[h.cols.idx[col]] = v }
func (h *hmRows) k(row []any) string               { return moveKey(h.cols, h.key, row) }

// hmOp is one write.
type hmOp struct {
	q    string
	args []any
	want int64 // rows it must touch; -1 = any
}

// hmCheck is one read of the target the plan rests on: run again under the
// lock, it must give what it gave when the plan was made.
type hmCheck struct {
	what string
	redo func(ctx context.Context, q hmq) (string, error)
	want string
}

// hmRec is the target as the plan reads it: every hmRead through it leaves a
// check behind.
type hmRec struct {
	hmq
	checks *[]hmCheck
}

func hmHash(rows [][]any) string {
	h := sha256.New()
	for _, r := range rows {
		for _, v := range r {
			io.WriteString(h, moveNorm(v))
			h.Write([]byte{0})
		}
		h.Write([]byte{1})
	}
	return hex.EncodeToString(h.Sum(nil))
}

type hubMovePlan struct {
	rep  *HubMoveReport
	cols map[string]*credCols
	ops  []hmOp
	// checks: the target reads the plan rests on
	checks []hmCheck
	// bulk: history rows (usage) written after the lock, in batches, each
	// insert a no-op where the row is there already
	bulk []hmBulk
	// raise: the task counter's new top (0 = leave it)
	raise int64
}

func (p *hubMovePlan) insert(table string, cols *credCols, row []any) {
	ph := strings.TrimSuffix(strings.Repeat("?, ", len(cols.names)), ", ")
	p.ops = append(p.ops, hmOp{`INSERT INTO ` + quoteIdent(table) + ` (` + strings.Join(quoteAll(cols.names), ", ") + `) VALUES (` + ph + `)`,
		append([]any(nil), row...), 1})
}

// update writes row over the target's cur: guarded by the table's version
// column (hmGuard) as the plan read it, so a row the live hub wrote meanwhile
// touches nothing and the whole move goes back (errHubMoveStale).
func (p *hubMovePlan) update(table string, cols *credCols, key []string, row, cur []any) {
	isKey := map[string]bool{}
	for _, k := range key {
		isKey[k] = true
	}
	var set, where []string
	var args, wargs []any
	for i, n := range cols.names {
		if isKey[n] {
			continue
		}
		set = append(set, quoteIdent(n)+" = ?")
		args = append(args, row[i])
	}
	for _, k := range key {
		where = append(where, quoteIdent(k)+" = ?")
		wargs = append(wargs, row[cols.idx[k]])
	}
	if g, ok := hmGuard[table]; ok && cur != nil {
		if i, has := cols.idx[g]; has {
			where = append(where, quoteIdent(g)+" = ?")
			wargs = append(wargs, cur[i])
		}
	}
	p.ops = append(p.ops, hmOp{`UPDATE ` + quoteIdent(table) + ` SET ` + strings.Join(set, ", ") + ` WHERE ` + strings.Join(where, " AND "),
		append(args, wargs...), 1})
}

// hmGuard is each table's version column: an update of a target row holds
// it to the value the plan read.
var hmGuard = map[string]string{"fleet_tasks": "updated_at", "fleet_ids": "seq", "fleet_id_natives": "seq",
	"fleet_id_results": "at", "fleet_session_archives": "archived_at", "fleet_history_hides": "seq",
	"fleet_schedules": "revision", "fleet_operations": "updated"}

// hmCheckCols: the columns of a target read the lock's check compares — the
// key and what the plan's decisions rest on, never what the live hub keeps
// moving (seq, last_seen, observed, updated…): a row the plan writes is held
// by its own guard (hmGuard), a row it leaves may move on.
var hmCheckCols = map[string][]string{
	// state: "still open" is outcome AND state (taskFinished) — a record the
	// target reopens between the plan and the lock is not renumbered as closed
	"fleet_tasks":         {"id", "token", "owner", "outcome", "state"},
	"fleet_ids":           {"id", "owner", "short"},
	"fleet_schedules":     {"id", "owner", "revision", "deleted", "slots", "endpoint"},
	"fleet_schedule_runs": {"id", "schedule_id", "slot", "attempt"},
	"fleet_operations":    {"id", "actor", "idem"},
}

// hmCheckHash hashes the columns of rows a check compares, in a fixed order.
func hmCheckHash(table string, cols *credCols, key []string, rows [][]any) string {
	var idx []int
	seen := map[int]bool{}
	for _, c := range append(append([]string(nil), key...), hmCheckCols[table]...) {
		if i, ok := cols.idx[c]; ok && !seen[i] {
			idx, seen[i] = append(idx, i), true
		}
	}
	if len(idx) == 0 {
		for i := range cols.names {
			idx = append(idx, i)
		}
	}
	lines := make([]string, len(rows))
	for j, r := range rows {
		var b strings.Builder
		for _, i := range idx {
			b.WriteString(moveNorm(r[i]))
			b.WriteByte(0)
		}
		lines[j] = b.String()
	}
	sort.Strings(lines)
	h := sha256.New()
	for _, l := range lines {
		io.WriteString(h, l)
		h.Write([]byte{1})
	}
	return hex.EncodeToString(h.Sum(nil))
}

// hmBulk is one table's history rows to add.
type hmBulk struct {
	table string
	cols  *credCols
	rows  [][]any
}

func (p *hubMovePlan) bulkInsert(table string, cols *credCols, row []any) {
	if n := len(p.bulk); n > 0 && p.bulk[n-1].table == table {
		p.bulk[n-1].rows = append(p.bulk[n-1].rows, append([]any(nil), row...))
		return
	}
	p.bulk = append(p.bulk, hmBulk{table, cols, [][]any{append([]any(nil), row...)}})
}

// writes is how many writes the plan holds.
func (p *hubMovePlan) writes() int {
	n := len(p.ops)
	for _, b := range p.bulk {
		n += len(b.rows)
	}
	return n
}

// hubMoveBulk adds the history rows after the core's transaction: batches of
// hmBulkRows, each its own short transaction holding no table lock, every row
// ON CONFLICT DO NOTHING — a row the live hub took meanwhile (a re-sent scan)
// is simply there. Re-runnable: what is written is what a run again skips.
func hubMoveBulk(ctx context.Context, dst *Store, p *hubMovePlan) error {
	for _, b := range p.bulk {
		names := strings.Join(quoteAll(b.cols.names), ", ")
		one := "(" + strings.TrimSuffix(strings.Repeat("?, ", len(b.cols.names)), ", ") + ")"
		per := max(1, min(hmBulkRows, 30000/len(b.cols.names))) // under Postgres' bind limit
		var added int64
		for i := 0; i < len(b.rows); i += per {
			j := min(len(b.rows), i+per)
			vals := make([]string, 0, j-i)
			var args []any
			for _, r := range b.rows[i:j] {
				vals = append(vals, one)
				args = append(args, r...)
			}
			res, err := dst.write.ExecContext(ctx, `INSERT INTO `+quoteIdent(b.table)+` (`+names+`) VALUES `+strings.Join(vals, ", ")+` ON CONFLICT DO NOTHING`, args...)
			if err != nil {
				return fmt.Errorf("%s (rows %d–%d): %w — the rows before are in; run again", b.table, i+1, j, err)
			}
			n, _ := res.RowsAffected()
			added += n
		}
		p.rep.Bulk = append(p.rep.Bulk, fmt.Sprintf("%s: %d added, %d there already", b.table, added, int64(len(b.rows))-added))
	}
	return nil
}

// hmBulkRows is a batch of history rows.
const hmBulkRows = 500

func (p *hubMovePlan) exec(q string, args ...any) { p.ops = append(p.ops, hmOp{q, args, -1}) }

// exec1 is a write that must touch exactly one row.
func (p *hubMovePlan) exec1(q string, args ...any) { p.ops = append(p.ops, hmOp{q, args, 1}) }

// check adds a target read the plan rests on (q is the target as planned).
func (p *hubMovePlan) check(ctx context.Context, q hmq, what string, redo func(ctx context.Context, q hmq) (string, error)) error {
	if _, ok := q.(*hmRec); !ok {
		return nil
	}
	v, err := redo(ctx, q)
	if err != nil {
		return err
	}
	p.checks = append(p.checks, hmCheck{what, redo, v})
	return nil
}

// hmRead reads table's rows (cols) matching where.
func hmRead(ctx context.Context, q hmq, table string, cols *credCols, key []string, where string, args ...any) (*hmRows, error) {
	s := "SELECT " + strings.Join(quoteAll(cols.names), ", ") + " FROM " + quoteIdent(table)
	if where != "" {
		s += " WHERE " + where
	}
	out := &hmRows{cols: cols, key: key, by: map[string][]any{}}
	rows, err := q.QueryContext(ctx, s, args...)
	if err != nil {
		return nil, fmt.Errorf("read %s: %w", table, err)
	}
	defer rows.Close()
	n := len(cols.names)
	for rows.Next() {
		vals := make([]any, n)
		ptrs := make([]any, n)
		for i := range vals {
			ptrs[i] = &vals[i]
		}
		if err := rows.Scan(ptrs...); err != nil {
			return nil, err
		}
		for i, v := range vals {
			if b, ok := v.([]byte); ok { // one spelling of TEXT on both sides
				vals[i] = string(b)
			}
		}
		out.rows = append(out.rows, vals)
		if len(key) > 0 {
			out.by[out.k(vals)] = vals
		}
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}
	if rec, ok := q.(*hmRec); ok && !hmVolatile[table] {
		*rec.checks = append(*rec.checks, hmCheck{what: table, want: hmCheckHash(table, cols, key, out.rows),
			redo: func(ctx context.Context, q hmq) (string, error) {
				again, err := hmRead(ctx, q, table, cols, key, where, args...)
				if err != nil {
					return "", err
				}
				return hmCheckHash(table, cols, key, again.rows), nil
			}})
	}
	return out, nil
}

// hmLater: a is a later time than b (RFC 3339, else a number, else the text).
func hmLater(a, b string) bool {
	ta, ea := time.Parse(time.RFC3339Nano, a)
	tb, eb := time.Parse(time.RFC3339Nano, b)
	if ea == nil && eb == nil {
		return ta.After(tb)
	}
	na, ea := strconv.ParseFloat(a, 64)
	nb, eb := strconv.ParseFloat(b, 64)
	if ea == nil && eb == nil {
		return na > nb
	}
	return a > b
}

// hmPlain hides an hmRec: a read a check makes itself leaves no check.
type hmPlain struct{ hmq }

// hmVolatile are the tables whose rows the live target keeps adding to for
// these people while the plan is made (the machines already report to it);
// their checks are narrower ones the planner adds itself.
var hmVolatile = map[string]bool{"usage_events": true}

// hmReadIn is hmRead for rows whose col is one of vals, in chunks.
func hmReadIn(ctx context.Context, q hmq, table string, cols *credCols, key []string, col string, vals []string, extra string, eargs ...any) (*hmRows, error) {
	out := &hmRows{cols: cols, key: key, by: map[string][]any{}}
	for i := 0; i < len(vals); i += 400 {
		j := min(len(vals), i+400)
		args := make([]any, 0, j-i+len(eargs))
		for _, v := range vals[i:j] {
			args = append(args, v)
		}
		w := quoteIdent(col) + " IN (" + strings.TrimSuffix(strings.Repeat("?, ", j-i), ", ") + ")"
		if extra != "" {
			w += " AND " + extra
			args = append(args, eargs...)
		}
		part, err := hmRead(ctx, q, table, cols, key, w, args...)
		if err != nil {
			return nil, err
		}
		out.rows = append(out.rows, part.rows...)
		for k, v := range part.by {
			out.by[k] = v
		}
	}
	return out, nil
}

// hubMoveTablesRead is every table the move reads or writes.
var hubMoveTablesRead = []string{"fleet_tasks", "fleet_ids", "fleet_id_natives", "fleet_id_results", "fleet_session_archives",
	"fleet_history_hides", "fleet_schedules", "fleet_schedule_runs", "fleet_schedule_pages", "fleet_schedule_manual",
	"usage_events", "usage_hourly", "accounts", "endpoints", "fleet_operations", "fleet_previews"}

// hmColsOf reads each table's columns once, before the target's transaction
// (a SQLite writer is one connection: the transaction holds it).
func hmColsOf(ctx context.Context, from, to *Store) (map[string]*credCols, error) {
	out := map[string]*credCols{}
	for _, table := range hubMoveTablesRead {
		ok := true
		for _, st := range []*Store{from, to} {
			has, err := st.d.tableExists(st.write, table)
			if err != nil {
				return nil, err
			}
			ok = ok && has
		}
		if !ok {
			continue
		}
		c, err := credMoveColumns(ctx, from, to, table)
		if err != nil {
			return nil, fmt.Errorf("%s: %w", table, err)
		}
		out[table] = c
	}
	return out, nil
}

// colsOf is a table's columns, the source's, all of them on the target too;
// ok false = one side has no such table.
func (p *hubMovePlan) colsOf(table string) (*credCols, bool, error) {
	c, ok := p.cols[table]
	return c, ok, nil
}

func hmIn(n int) string { return strings.TrimSuffix(strings.Repeat("?, ", n), ", ") }

func hmAnys(ss []string) []any {
	out := make([]any, len(ss))
	for i, s := range ss {
		out[i] = s
	}
	return out
}

func hmMachine(h string) string {
	h = strings.ToLower(strings.TrimSpace(h))
	if i := strings.IndexByte(h, '.'); i > 0 {
		h = h[:i]
	}
	return h
}

func hmClip(s string, n int) string {
	s = strings.Join(strings.Fields(s), " ")
	if r := []rune(s); len(r) > n {
		return string(r[:n]) + "…"
	}
	return s
}

// ---- endpoints ----

type hmEndpoint struct {
	id, machine, login string
	retired            bool
	seen               time.Time
	// moved: a row an earlier run copied in for usage history (hubMovedToken)
	moved bool
}

// hubMovedToken is the token hash of an endpoint row the move copied in: no
// token hashes to it, and a later run knows the row for one of its own.
const hubMovedToken = "moved:no-token"

type hmEndpoints struct {
	src, dst map[string]hmEndpoint
	o        *HubMoveOptions
	rep      *HubMoveReport
	used     map[string]string // source → target, for the report
	hosts    map[string]bool   // machines whose live bindings moved
	leftN    map[string]int    // live bindings left on machines not moved
}

func readEndpoints(ctx context.Context, q hmq) (map[string]hmEndpoint, error) {
	rows, err := q.QueryContext(ctx, `SELECT endpoint_id, hostname, enrolled_host, os_user, enrolled_user,
		COALESCE(retired_at, ''), COALESCE(last_seen, ''), token_hash FROM endpoints`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := map[string]hmEndpoint{}
	for rows.Next() {
		var id, h, eh, u, eu, ret, seen, tok string
		if err := rows.Scan(&id, &h, &eh, &u, &eu, &ret, &seen, &tok); err != nil {
			return nil, err
		}
		if h == "" {
			h = eh
		}
		if u == "" {
			u = eu
		}
		e := hmEndpoint{id: id, machine: hmMachine(h), login: u, retired: ret != "", moved: strings.HasPrefix(tok, hubMovedToken)}
		e.seen, _ = time.Parse(rfc, seen)
		out[id] = e
	}
	return out, rows.Err()
}

// mapEP is where a source endpoint's binding goes on the target: live = the
// row is a live binding (a target endpoint retired there will not do).
// machine/login stand in when the source has no row for it.
func (m *hmEndpoints) mapEP(id, machine, login string, live bool, what string) (string, bool) {
	if hmPseudoEP(id) {
		return id, true // not bound to a machine (yet), or bound to no endpoint row
	}
	if to, ok := m.o.EndpointMap[id]; ok {
		if _, known := m.dst[to]; !known {
			m.rep.refuse("--map-endpoint %s=%s: the target has no endpoint %s", id, to, to)
			return "", false
		}
		m.note(id, to, machine)
		return to, true
	}
	if d, ok := m.dst[id]; ok && !d.moved {
		if !live {
			return id, true // history: the same endpoint on both (from before the split)
		}
		// a live binding stays on the same endpoint only while a machine
		// still answers there: the copy the split left behind has none
		if !d.retired && m.online(d) {
			m.note(id, id, machine)
			return id, true
		}
	}
	if s, ok := m.src[id]; ok {
		machine, login = s.machine, s.login
	}
	machine = hmMachine(machine)
	if !m.machine(machine) {
		if !live {
			return id, true // history: kept as the source named it
		}
		if _, known := m.dst[id]; known {
			// a machine that is not moving (a cloud pod, another person's
			// machine): its binding is not the move's to remap — left on the
			// endpoint the target already has, listed
			m.left(id, machine, login, what)
			return id, true
		}
		m.rep.refuse("endpoint %s (%s/%s, %s): %s is not among the machines moved (--machines) — add it, or --map-endpoint %s=<target endpoint>",
			id, machine, login, what, machine, id)
		return "", false
	}
	var hits []hmEndpoint
	for _, d := range m.dst {
		if d.retired || d.machine != machine || d.login != login || machine == "" {
			continue
		}
		if !m.online(d) {
			continue
		}
		hits = append(hits, d)
	}
	switch len(hits) {
	case 1:
		m.note(id, hits[0].id, machine)
		return hits[0].id, true
	case 0:
		if !live {
			return id, true // history: kept as the source named it
		}
		m.rep.refuse("endpoint %s (%s/%s, %s): the target has no endpoint online for %s/%s — has the machine joined the target? (or --map-endpoint %s=<target endpoint>)",
			id, machine, login, what, machine, login, id)
	default:
		ids := make([]string, len(hits))
		for i, h := range hits {
			ids[i] = h.id
		}
		sort.Strings(ids)
		m.rep.refuse("endpoint %s (%s/%s, %s): the target has %d endpoints online for it (%s) — name one with --map-endpoint",
			id, machine, login, what, len(hits), strings.Join(ids, ", "))
	}
	return "", false
}

// stale: a target endpoint a live binding cannot stay on — retired, or one
// the target does not know (a pseudo endpoint is never stale).
func (m *hmEndpoints) stale(id string) bool {
	if hmPseudoEP(id) {
		return false
	}
	d, ok := m.dst[id]
	return !ok || d.retired || d.moved || !m.online(d)
}

// online: the target endpoint reported within --online-within (0 = any not retired).
func (m *hmEndpoints) online(d hmEndpoint) bool {
	if m.o.OnlineWithin <= 0 {
		return true
	}
	return !d.seen.IsZero() && m.o.Now.Sub(d.seen) <= m.o.OnlineWithin
}

// left notes a live binding left on a machine not moved.
func (m *hmEndpoints) left(id, machine, login, what string) {
	k := id + " (" + machine + "/" + login + ")"
	if m.leftN == nil {
		m.leftN = map[string]int{}
	}
	if m.leftN[k] == 0 {
		m.rep.Left = append(m.rep.Left, k)
	}
	m.leftN[k]++
}

// machine: one of the machines moved.
func (m *hmEndpoints) machine(h string) bool {
	for _, x := range m.o.Machines {
		if hmMachine(x) == h && h != "" {
			return true
		}
	}
	return false
}

// hmTaskRunner is credgate.TaskRunnerEndpoint: a schedule the cluster's task
// runner runs is bound to it, and no endpoints row has it.
const hmTaskRunner = "machine:task-runner"

// hmPseudoEP: a binding to no endpoint row — none yet (""), or a name a
// service answers to (hmTaskRunner and its kind): moved as it is, never
// mapped, never "unknown".
func hmPseudoEP(id string) bool {
	return id == "" || id == hmTaskRunner || strings.HasPrefix(id, "machine:")
}

func (m *hmEndpoints) note(from, to, machine string) {
	if _, ok := m.used[from]; !ok {
		m.used[from] = to
	}
	if machine != "" {
		m.hosts[hmMachine(machine)] = true
	}
}

// ---- the move ----

// HubMove moves o.Principals' rows from src into dst (see the file's head).
func HubMove(ctx context.Context, src, dst *Store, o HubMoveOptions) (*HubMoveReport, error) {
	if len(o.Principals) == 0 {
		return nil, errors.New("no principal named")
	}
	// the target's settings and endpoints are pushed documents: a hub sharing
	// this Store (a test, an in-process caller) re-pushes; a separate hub
	// process sees the rows on its next pass
	defer dst.TouchCredDocs()
	if o.Now.IsZero() {
		o.Now = time.Now()
	}
	if o.Out == nil {
		o.Out = io.Discard
	}
	cols, err := hmColsOf(ctx, src, dst)
	if err != nil {
		return nil, err
	}
	if o.LockTimeout <= 0 {
		o.LockTimeout = 10 * time.Second
	}
	if o.StatementTimeout <= 0 {
		o.StatementTimeout = 60 * time.Second
	}
	// the plan is made with nothing held: the source read (maybe across a
	// network) and the target read as it stands; every target read it rests
	// on is noted, to be read again under the lock
	var checks []hmCheck
	p, err := planHubMove(ctx, src, src.read, dst, &hmRec{hmq: dst.write, checks: &checks}, &o, cols)
	if err != nil {
		return nil, err
	}
	p.checks = append(checks, p.checks...)
	p.rep.LockOps, p.rep.LockChecks = len(p.ops), len(p.checks)
	if o.DryRun || !p.rep.OK() {
		printHubMove(o.Out, p.rep, o.DryRun)
		return p.rep, nil
	}
	if o.afterPlan != nil {
		o.afterPlan()
	}
	if err := hubMoveApply(ctx, dst, p, &o, cols); err != nil {
		if errors.Is(err, errHubMoveStale) || errors.Is(err, errHubMoveLock) {
			p.rep.refuse("%v", err)
			printHubMove(o.Out, p.rep, false)
			return p.rep, nil
		}
		return nil, err
	}
	if err := hubMoveBulk(ctx, dst, p); err != nil {
		return nil, err
	}
	// the check: the same plan again finds nothing to do
	chk, err := planHubMove(ctx, src, src.read, dst, dst.write, &o, cols)
	if err != nil {
		return nil, fmt.Errorf("check after the move: %w", err)
	}
	p.rep.Residual, p.rep.Checked = chk.writes(), true
	for i, op := range chk.ops {
		if i == 5 {
			break
		}
		p.rep.ResidualOps = append(p.rep.ResidualOps, hmClip(op.q, 120))
	}
	if top, err := taskCounter(ctx, dst, dst.write); err == nil {
		p.rep.TaskTop = top
	}
	printHubMove(o.Out, p.rep, false)
	return p.rep, nil
}

var (
	errHubMoveStale = errors.New("the target changed since the plan was made — nothing written; run it again")
	errHubMoveLock  = errors.New("the target hub is busy: its tables were not all had within the lock budget (--lock-timeout, all tables together) — nothing written, every lock let go; run it again later")
)

// hubMoveLocked are the target's tables a move writes, locked in THIS order
// (a fixed order: two moves never wait on each other crosswise), held for the few
// seconds it checks and writes: the live hub's writers to them wait (its reads
// do not), so nothing it does lands between the check and the write.
var hubMoveLocked = []string{"fleet_tasks", "fleet_ids", "fleet_id_natives", "fleet_id_results", "fleet_session_archives",
	"fleet_history_hides", "fleet_schedules", "fleet_schedule_runs", "fleet_schedule_pages", "fleet_schedule_manual",
	"fleet_schedule_owners", "fleet_operations", "fleet_previews", "usage_events", "usage_hourly", "accounts", "endpoints",
	"fleet_settings", "credgate_push_seq"}

// hmLockInOrder takes the tables one by one, in the order given, under one
// budget: each lock waits only what is left of it; the budget spent before a
// table is had ⇒ errHubMoveLock (the caller rolls back, letting go of every
// lock it had). lock(name, wait) waits at most wait and answers
// errHubMoveLock when the lock was not had in it.
func hmLockInOrder(names []string, budget time.Duration, now func() time.Time, lock func(name string, wait time.Duration) error) error {
	deadline := now().Add(budget)
	for _, n := range names {
		left := deadline.Sub(now())
		if left <= 0 {
			return errHubMoveLock
		}
		if err := lock(n, left); err != nil {
			return err
		}
	}
	return nil
}

// hubMoveApply writes plan p in one transaction: lock (bounded wait), read
// again what the plan rests on (any change ⇒ errHubMoveStale), write, each
// write touching the rows it must, raise the counter, wake the pusher.
func hubMoveApply(ctx context.Context, dst *Store, p *hubMovePlan, o *HubMoveOptions, cols map[string]*credCols) error {
	// which tables there are, asked before the transaction (a SQLite writer
	// is one connection: the transaction holds it)
	var names []string
	pushSeq := false
	for _, t := range hubMoveLocked {
		if ok, err := dst.d.tableExists(dst.write, t); err != nil {
			return err
		} else if ok {
			names = append(names, quoteIdent(t))
			pushSeq = pushSeq || t == "credgate_push_seq"
		}
	}
	tx, err := dst.write.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	var held time.Time
	defer func() {
		if !held.IsZero() {
			p.rep.Locked = time.Since(held)
		}
	}()
	if dst.d.pg() {
		if _, err := tx.ExecContext(ctx, fmt.Sprintf(`SET LOCAL statement_timeout = '%dms'`, o.StatementTimeout.Milliseconds())); err != nil {
			return err
		}
		// one table at a time, in hubMoveLocked's order, each wait only what
		// is left of ONE budget (LockTimeout): the locks already had stop the
		// hub's writers for at most that long in all, never 19 waits
		err := hmLockInOrder(names, o.LockTimeout, time.Now, func(name string, wait time.Duration) error {
			if _, err := tx.ExecContext(ctx, fmt.Sprintf(`SET LOCAL lock_timeout = '%dms'`, max(1, wait.Milliseconds()))); err != nil {
				return err
			}
			_, err := tx.ExecContext(ctx, `LOCK TABLE `+name+` IN SHARE ROW EXCLUSIVE MODE`)
			if err != nil && (strings.Contains(err.Error(), "lock timeout") || strings.Contains(err.Error(), "55P03")) {
				return errHubMoveLock
			}
			return err
		})
		if err != nil {
			if errors.Is(err, errHubMoveLock) {
				return err // the transaction goes back: every lock had is let go
			}
			return fmt.Errorf("lock the target's tables: %w", err)
		}
		held = time.Now()
	} else {
		if _, err := tx.ExecContext(ctx, `UPDATE fleet_settings SET key = key WHERE 1 = 0`); err != nil {
			if strings.Contains(err.Error(), "locked") || strings.Contains(err.Error(), "busy") {
				return errHubMoveLock
			}
			return err // SQLite: the write lock, taken first
		}
		held = time.Now()
	}
	for _, c := range p.checks {
		got, err := c.redo(ctx, tx)
		if err != nil {
			return fmt.Errorf("check %s: %w", c.what, err)
		}
		if got != c.want {
			return fmt.Errorf("%w (%s)", errHubMoveStale, c.what)
		}
	}
	for _, op := range p.ops {
		res, err := tx.ExecContext(ctx, op.q, op.args...)
		if err != nil {
			if e := strings.ToLower(err.Error()); strings.Contains(e, "unique") || strings.Contains(e, "duplicate key") || strings.Contains(e, "23505") {
				// a row the live hub added meanwhile, where the plan inserts
				return fmt.Errorf("%w (%s: %v)", errHubMoveStale, hmClip(op.q, 80), err)
			}
			return fmt.Errorf("%s: %w", hmClip(op.q, 80), err)
		}
		if op.want >= 0 {
			if n, err := res.RowsAffected(); err != nil || n != op.want {
				return fmt.Errorf("%w (%s touched %d row(s), not %d)", errHubMoveStale, hmClip(op.q, 80), n, op.want)
			}
		}
	}
	if p.raise > 0 {
		if err := raiseTaskCounter(ctx, dst, tx, p.raise); err != nil {
			return fmt.Errorf("raise the task counter: %w", err)
		}
	}
	// a remote core's pusher reads this sequence: the new settings and
	// endpoints go out on its next pass, not on some later write
	if pushSeq {
		if _, err := tx.ExecContext(ctx, `UPDATE credgate_push_seq SET seq = seq + 1 WHERE id = 1`); err != nil {
			return fmt.Errorf("credgate_push_seq: %w", err)
		}
	}
	return tx.Commit()
}

// hmGate refuses a move that would reach past the people and machines named:
// an owner that is no person (a shared bucket such as "operator" holds an
// admin's other records too), no machine named, or a machine moved with a
// person on it who is not.
func hmGate(ctx context.Context, p *hubMovePlan, sq, dq hmq, o *HubMoveOptions) error {
	named := map[string]bool{}
	for _, pr := range o.Principals {
		named[pr] = true
		var n int64
		if err := sq.QueryRowContext(ctx, `SELECT COUNT(*) FROM hub_users WHERE principal_id = ?`, pr).Scan(&n); err != nil {
			return fmt.Errorf("hub_users: %w", err)
		}
		if n == 0 {
			p.rep.refuse("%s is not a person on the source (no hub user): a shared owner is never moved — name people only", pr)
			continue
		}
		// the move makes no people: the person signs in to the target first
		if err := dq.QueryRowContext(ctx, `SELECT COUNT(*) FROM hub_users WHERE principal_id = ?`, pr).Scan(&n); err != nil {
			return fmt.Errorf("the target's hub_users: %w", err)
		}
		if n == 0 {
			p.rep.refuse("%s has no hub user on the target: have them sign in there first (the move creates no people)", pr)
		}
	}
	if len(o.Machines) == 0 {
		p.rep.refuse("no machine named (--machines): name the machines that move with these people")
		return nil
	}
	want := map[string]bool{}
	for _, m := range o.Machines {
		want[hmMachine(m)] = true
	}
	rows, err := sq.QueryContext(ctx, `SELECT principal_id, hostname, login FROM fleet_accounts`)
	if err != nil {
		return fmt.Errorf("fleet_accounts: %w", err)
	}
	defer rows.Close()
	var others []string
	for rows.Next() {
		var pr, h, l string
		if err := rows.Scan(&pr, &h, &l); err != nil {
			return err
		}
		if want[hmMachine(h)] && !named[pr] {
			others = append(others, fmt.Sprintf("%s (%s/%s)", pr, hmMachine(h), l))
		}
	}
	if err := rows.Err(); err != nil {
		return err
	}
	if len(others) > 0 && !o.AllowPartialMachine {
		sort.Strings(others)
		p.rep.refuse("the machines moved also carry people not named: %s — name them too, or --allow-partial-machine", strings.Join(others, ", "))
	}
	return nil
}

// hmOthersLive refuses a move that would strand live records of people not
// named: on the source, an open task record, an open ID or an undeleted
// schedule whose owner is not moved but which is bound to an endpoint of a
// machine that is. The machine leaves the source with the move; nothing there
// would run them any more, and the move does not take them along. Listed one
// per line (OthersLive).
func hmOthersLive(ctx context.Context, p *hubMovePlan, sq hmq, o *HubMoveOptions, eps *hmEndpoints) error {
	var epIDs []string
	for id, e := range eps.src {
		if eps.machine(e.machine) {
			epIDs = append(epIDs, id)
		}
	}
	if len(epIDs) == 0 {
		return nil
	}
	sort.Strings(epIDs)
	notNamed := "owner NOT IN (" + hmIn(len(o.Principals)) + ")"
	type src struct{ table, sel, epCol, live, what string }
	for _, q := range []src{
		{"fleet_tasks", "'T' || CAST(id AS TEXT), owner, execution_endpoint, state, outcome", "execution_endpoint", "", "task"},
		{"fleet_ids", "short, owner, endpoint_id, '', ''", "endpoint_id", "closed_at = 0", "ID"},
		{"fleet_schedules", "id, owner, endpoint, '', ''", "endpoint", "deleted = 0", "schedule"},
	} {
		if _, ok, err := p.colsOf(q.table); err != nil {
			return err
		} else if !ok {
			continue
		}
		where := notNamed + " AND " + quoteIdent(q.epCol) + " IN (" + hmIn(len(epIDs)) + ")"
		if q.live != "" {
			where += " AND " + q.live
		}
		rows, err := sq.QueryContext(ctx, "SELECT "+q.sel+" FROM "+quoteIdent(q.table)+" WHERE "+where+" ORDER BY 1",
			append(hmAnys(o.Principals), hmAnys(epIDs)...)...)
		if err != nil {
			return fmt.Errorf("%s: %w", q.table, err)
		}
		for rows.Next() {
			var name, owner, ep, state, outcome string
			if err := rows.Scan(&name, &owner, &ep, &state, &outcome); err != nil {
				rows.Close()
				return err
			}
			if q.table == "fleet_tasks" && (outcome != "" || taskFinished(state)) {
				continue // ended: nothing runs it
			}
			e := eps.src[ep]
			p.rep.OthersLive = append(p.rep.OthersLive, fmt.Sprintf("%s %s (%s) on %s (%s/%s)", q.what, name, owner, ep, e.machine, e.login))
		}
		err = rows.Err()
		rows.Close()
		if err != nil {
			return err
		}
	}
	if n := len(p.rep.OthersLive); n > 0 {
		p.rep.refuse("%d live record(s) of people not named are bound to the machines moved (listed above): the machines leave this hub, so nothing would run them, and the move does not take them — close or unbind them on the source first, or name their people too (--principal)", n)
	}
	return nil
}

// taskCounter is the highest number the target has handed out (or will next
// hand out less one).
func taskCounter(ctx context.Context, st *Store, q hmq) (int64, error) {
	var top sql.NullInt64
	if err := q.QueryRowContext(ctx, `SELECT MAX(id) FROM fleet_tasks`).Scan(&top); err != nil {
		return 0, err
	}
	seq := top.Int64
	if st.d.pg() {
		var v sql.NullInt64
		if err := q.QueryRowContext(ctx, `SELECT pg_sequence_last_value(pg_get_serial_sequence('fleet_tasks', 'id')::regclass)`).Scan(&v); err != nil {
			return 0, err
		}
		if v.Valid && v.Int64 > seq {
			seq = v.Int64
		}
		return seq, nil
	}
	var v sql.NullInt64
	err := q.QueryRowContext(ctx, `SELECT seq FROM sqlite_sequence WHERE name = 'fleet_tasks'`).Scan(&v)
	if err != nil && !errors.Is(err, sql.ErrNoRows) {
		return 0, err
	}
	if v.Int64 > seq {
		seq = v.Int64
	}
	return seq, nil
}

// raiseTaskCounter makes the next record's number top+1 or more — never
// lower: the counter itself (the identity's sequence, sqlite_sequence) is set
// to the highest of top, the rows' highest number and where it stood.
func raiseTaskCounter(ctx context.Context, st *Store, q hmq, top int64) error {
	var maxID sql.NullInt64
	if err := q.QueryRowContext(ctx, `SELECT MAX(id) FROM fleet_tasks`).Scan(&maxID); err != nil {
		return err
	}
	top = max(top, maxID.Int64)
	if st.d.pg() {
		_, err := q.ExecContext(ctx, `SELECT setval(pg_get_serial_sequence('fleet_tasks', 'id'),
			GREATEST(?::bigint, COALESCE(pg_sequence_last_value(pg_get_serial_sequence('fleet_tasks', 'id')::regclass), 0)), true)`, top)
		return err
	}
	res, err := q.ExecContext(ctx, `UPDATE sqlite_sequence SET seq = MAX(seq, ?) WHERE name = 'fleet_tasks'`, top)
	if err != nil {
		return err
	}
	if n, _ := res.RowsAffected(); n == 0 {
		_, err = q.ExecContext(ctx, `INSERT INTO sqlite_sequence (name, seq) VALUES ('fleet_tasks', ?)`, top)
	}
	return err
}

func planHubMove(ctx context.Context, src *Store, sq hmq, dst *Store, dq hmq, o *HubMoveOptions, cols map[string]*credCols) (*hubMovePlan, error) {
	p := &hubMovePlan{rep: &HubMoveReport{}, cols: cols}
	se, err := readEndpoints(ctx, sq)
	if err != nil {
		return nil, fmt.Errorf("the source's endpoints: %w", err)
	}
	de, err := readEndpoints(ctx, dq)
	if err != nil {
		return nil, fmt.Errorf("the target's endpoints: %w", err)
	}
	eps := &hmEndpoints{src: se, dst: de, o: o, rep: p.rep, used: map[string]string{}, hosts: map[string]bool{}}
	if err := hmGate(ctx, p, sq, dq, o); err != nil {
		return nil, err
	}
	if err := hmOthersLive(ctx, p, sq, o, eps); err != nil {
		return nil, err
	}
	owners := o.Principals
	movedIDs, err := planTasks(ctx, p, src, sq, dst, dq, o, eps)
	if err != nil {
		return nil, err
	}
	if err := planOperations(ctx, p, sq, dq, o, eps); err != nil {
		return nil, err
	}
	if err := planIDs(ctx, p, src, sq, dst, dq, owners, eps, movedIDs); err != nil {
		return nil, err
	}
	if err := planSchedules(ctx, p, src, sq, dst, dq, o, eps); err != nil {
		return nil, err
	}
	if !o.UsageSince.IsZero() {
		if err := planUsage(ctx, p, src, sq, dst, dq, o); err != nil {
			return nil, err
		}
	}
	if err := planSettings(ctx, p, sq, dq, o, eps); err != nil {
		return nil, err
	}
	// the target endpoints the bindings go to are still there, not retired
	tos := map[string]bool{}
	for _, t := range eps.used {
		tos[t] = true
	}
	if len(tos) > 0 {
		list := make([]string, 0, len(tos))
		for t := range tos {
			list = append(list, t)
		}
		sort.Strings(list)
		ec := newCredCols([]string{"endpoint_id", "retired_at", "token_hash"})
		if err := p.check(ctx, dq, "the target endpoints bound to", func(ctx context.Context, q hmq) (string, error) {
			r, err := hmReadIn(ctx, hmPlain{q}, "endpoints", ec, nil, "endpoint_id", list, "")
			if err != nil {
				return "", err
			}
			sort.Slice(r.rows, func(i, j int) bool { return r.str(r.rows[i], "endpoint_id") < r.str(r.rows[j], "endpoint_id") })
			return hmHash(r.rows), nil
		}); err != nil {
			return nil, err
		}
	}
	froms := make([]string, 0, len(eps.used))
	for f := range eps.used {
		froms = append(froms, f)
	}
	sort.Strings(froms)
	for _, f := range froms {
		s, ok := se[f]
		if !ok {
			s = de[f]
		}
		to := eps.used[f]
		if to == f {
			to += " (the same endpoint, online on the target)"
		}
		p.rep.Endpoints = append(p.rep.Endpoints, fmt.Sprintf("%s (%s/%s) → %s", f, s.machine, s.login, to))
	}
	return p, nil
}

// ---- tasks ----

// renumber rewrites: the target's record moves from one number to another.
func planTasks(ctx context.Context, p *hubMovePlan, src *Store, sq hmq, dst *Store, dq hmq, o *HubMoveOptions, eps *hmEndpoints) (map[string]bool, error) {
	cols, ok, err := p.colsOf("fleet_tasks")
	if err != nil || !ok {
		return nil, fmt.Errorf("fleet_tasks: %v (both are a hub's database?)", err)
	}
	t := p.rep.table("fleet_tasks")
	key := []string{"id"}
	s, err := hmRead(ctx, sq, "fleet_tasks", cols, key, "owner IN ("+hmIn(len(o.Principals))+") ORDER BY id", hmAnys(o.Principals)...)
	if err != nil {
		return nil, err
	}
	t.Read = int64(len(s.rows))
	srcTop, err := taskCounter(ctx, src, sq)
	if err != nil {
		return nil, err
	}
	dstTop, err := taskCounter(ctx, dst, dq)
	if err != nil {
		return nil, err
	}
	// a record the target numbers meanwhile would take a number this plan hands out
	if err := p.check(ctx, dq, "the task counter", func(ctx context.Context, q hmq) (string, error) {
		n, err := taskCounter(ctx, dst, q)
		return strconv.FormatInt(n, 10), err
	}); err != nil {
		return nil, err
	}
	ids := make([]string, len(s.rows))
	toks := make([]string, len(s.rows))
	for i, r := range s.rows {
		ids[i], toks[i] = s.str(r, "id"), s.str(r, "token")
	}
	d, err := hmReadIn(ctx, dq, "fleet_tasks", cols, key, "id", ids, "")
	if err != nil {
		return nil, err
	}
	byTok, err := hmReadIn(ctx, dq, "fleet_tasks", cols, []string{"token"}, "token", toks, "")
	if err != nil {
		return nil, err
	}
	var mine int64
	if err := dq.QueryRowContext(ctx, `SELECT COUNT(*) FROM fleet_tasks WHERE owner IN (`+hmIn(len(o.Principals))+`)`, hmAnys(o.Principals)...).Scan(&mine); err != nil {
		return nil, err
	}
	t.Target = mine
	// the numbers the source holds for anyone (a record of a person not moved
	// that shares a number with a target record is listed, never moved)
	next := max(srcTop, dstTop, o.TaskFloor)
	top := next
	// pass 1: which target records leave their number. A target record whose
	// token the source holds under another number is that record: it takes the
	// source's number (the machines ran against the source, so its numbering
	// is what their sessions carry). A target record under a number the source
	// gives to another of these people's records moves above both hubs'.
	srcByTok := map[string]int64{}
	for _, r := range s.rows {
		srcByTok[s.str(r, "token")] = s.num(r, "id")
	}
	type hmMove struct {
		from, to int64
		tok      string
		owner    string
	}
	var moves []hmMove
	moving := map[int64]bool{}
	skip := map[string]bool{} // source rows left as they are
	for _, r := range s.rows {
		other, ok := byTok.by[moveKey(cols, []string{"token"}, r)]
		if !ok || s.str(other, "id") == s.str(r, "id") || moving[s.num(other, "id")] {
			continue
		}
		if s.str(other, "owner") != s.str(r, "owner") {
			t.Conflicts++
			p.rep.Conflicts = append(p.rep.Conflicts, fmt.Sprintf("fleet_tasks T%s: its record (token) is T%s on the target under another owner — left", s.str(r, "id"), s.str(other, "id")))
			skip[s.k(r)] = true
			continue
		}
		n, to := s.num(other, "id"), s.num(r, "id")
		moving[n] = true
		moves = append(moves, hmMove{from: n, to: to, tok: s.str(other, "token"), owner: s.str(other, "owner")})
		p.rep.Renumbered = append(p.rep.Renumbered, HubMoveRenumber{Owner: s.str(other, "owner"), From: n, To: to,
			State: s.str(other, "state"), Outcome: s.str(other, "outcome"), Title: hmClip(s.str(other, "title"), 40),
			Machine: s.str(other, "machine"), Login: s.str(other, "login"), SameRecord: true})
		t.Renumbered++
	}
	for _, r := range s.rows {
		cur, ok := d.by[s.k(r)]
		if !ok || s.str(cur, "token") == s.str(r, "token") || skip[s.k(r)] {
			continue
		}
		n := s.num(cur, "id")
		if _, same := srcByTok[s.str(cur, "token")]; same && moving[n] {
			continue // the same record as a source one: pass 1 gave it that number
		}
		// the same number, another record: the target's moves up
		// open: no result and not finished, whatever its version (a v0
		// record a placement still makes is as live as a v1 one)
		open := s.str(cur, "outcome") == "" && !taskFinished(s.str(cur, "state"))
		rec := HubMoveRenumber{Owner: s.str(cur, "owner"), From: n, Open: open, State: s.str(cur, "state"),
			Outcome: s.str(cur, "outcome"), Title: hmClip(s.str(cur, "title"), 40), Machine: s.str(cur, "machine"), Login: s.str(cur, "login")}
		if open && !o.RenumberOpen {
			p.rep.refuse("T%d on the target is another record, still open (%s on %s/%s): close it there first, or --renumber-open", n, rec.Owner, rec.Machine, rec.Login)
			skip[s.k(r)] = true
			continue
		}
		top++
		rec.To = top
		moving[n] = true
		moves = append(moves, hmMove{from: n, to: top, tok: s.str(cur, "token"), owner: s.str(cur, "owner")})
		p.rep.Renumbered = append(p.rep.Renumbered, rec)
		t.Renumbered++
	}
	// execution records a renumber cannot carry: refused, listed
	if len(moves) > 0 {
		if oc, ok, _ := p.colsOf("fleet_operations"); ok {
			from := map[string]int64{}
			for _, m := range moves {
				from[TaskRef(m.from)] = m.from
			}
			_, dep := oc.idx["dependency_task"]
			blocked := func(ctx context.Context, q hmq) (string, error) {
				return hmRenumberBlocked(ctx, q, from, dep)
			}
			b, err := blocked(ctx, dq)
			if err != nil {
				return nil, err
			}
			if b != "" {
				p.rep.refuse("renumbering would leave the target's execution records on the old number: %s — settle them on the target first", b)
			}
			if err := p.check(ctx, dq, "the execution records a renumber leaves", blocked); err != nil {
				return nil, err
			}
		}
	}
	// the moves, through numbers no record has (minus the old one), so a swap
	// or a chain never meets a taken number; references follow the same way
	for _, m := range moves {
		p.exec1(`UPDATE fleet_tasks SET id = ? WHERE id = ? AND token = ?`, -m.from, m.from, m.tok)
	}
	for _, m := range moves {
		p.exec1(`UPDATE fleet_tasks SET id = ? WHERE id = ? AND token = ?`, m.to, -m.from, m.tok)
	}
	for _, phase := range []int{0, 1} {
		for _, m := range moves {
			oldRef, newRef := TaskRef(m.from), "T~"+strconv.FormatInt(m.to, 10)
			if phase == 1 {
				oldRef, newRef = newRef, TaskRef(m.to)
			}
			p.exec(`UPDATE fleet_tasks SET parent_task = ? WHERE owner = ? AND parent_task = ?`, newRef, m.owner, oldRef)
			p.exec(`UPDATE fleet_ids SET task = ? WHERE owner = ? AND task = ?`, newRef, m.owner, oldRef)
			p.exec(`UPDATE fleet_ids SET aliases = REPLACE(aliases, ?, ?) WHERE owner = ? AND aliases LIKE ?`,
				`"`+oldRef+`"`, `"`+newRef+`"`, m.owner, `%"`+oldRef+`"%`)
			// a number is the hub's, not an owner's: every execution record
			// filed under it (worker start, session exit, blocker) is that record's
			if _, ok, _ := p.colsOf("fleet_operations"); ok {
				p.exec(`UPDATE fleet_operations SET task_ref = ? WHERE task_ref = ?`, newRef, oldRef)
				if oc, ok, _ := p.colsOf("fleet_operations"); ok {
					if _, dep := oc.idx["dependency_task"]; dep {
						p.exec(`UPDATE fleet_operations SET dependency_task = ? WHERE dependency_task = ?`, newRef, oldRef)
					}
				}
			}
			if _, ok, _ := p.colsOf("fleet_previews"); ok {
				from, to := m.from, -m.to
				if phase == 1 {
					from, to = -m.to, m.to
				}
				p.exec(`UPDATE fleet_previews SET task_id = ? WHERE task_id = ?`, to, from)
			}
		}
	}
	// pass 2: the source's records, over whatever now holds their number
	for _, r := range s.rows {
		r = append([]any(nil), r...)
		if skip[s.k(r)] {
			continue
		}
		if ep := s.str(r, "execution_endpoint"); ep != "" {
			open := s.str(r, "outcome") == "" && !taskFinished(s.str(r, "state"))
			to, ok := eps.mapEP(ep, s.str(r, "machine"), s.str(r, "login"), open, "task T"+s.str(r, "id"))
			if !ok {
				continue
			}
			s.set(r, "execution_endpoint", to)
		}
		cur, ok := d.by[s.k(r)]
		if ok && s.str(cur, "token") != s.str(r, "token") {
			ok = false // its holder moved in pass 1
		}
		if !ok {
			if other, has := byTok.by[moveKey(cols, []string{"token"}, r)]; has && moving[s.num(other, "id")] {
				cur, ok = other, true // the same record, moved here in pass 1
				cur = append([]any(nil), cur...)
				s.set(cur, "id", s.get(r, "id"))
			}
		}
		switch {
		case !ok:
			t.Insert++
			p.insert("fleet_tasks", cols, r)
		case rowsSame(cur, r):
			t.Same++
		case hmLater(s.str(cur, "updated_at"), s.str(r, "updated_at")):
			t.Kept++
			p.rep.Kept = append(p.rep.Kept, fmt.Sprintf("fleet_tasks T%s: the target's (updated %s) is newer than the source's (%s) — kept",
				s.str(r, "id"), s.str(cur, "updated_at"), s.str(r, "updated_at")))
		default:
			t.Update++
			p.update("fleet_tasks", cols, key, r, cur)
		}
	}
	// a target record sharing a number with a source record of someone not
	// moved: no session of the moved machines carries it — listed only
	if foreign, err := hmTaskNumbersOfOthers(ctx, sq, dq, o.Principals); err == nil {
		for _, f := range foreign {
			p.rep.Renumbered = append(p.rep.Renumbered, f)
		}
	} else {
		return nil, err
	}
	if top > dstTop {
		p.raise = top
	}
	p.rep.TaskTop = max(top, dstTop)
	ids2 := map[string]bool{}
	for _, r := range s.rows {
		if fid := s.str(r, "fid"); fid != "" {
			ids2[fid] = true
		}
	}
	return ids2, nil
}

// hmRenumberBlocked lists the target's execution records a renumber of the
// numbers in from cannot carry: an expired one naming the number (the expired
// guard trigger leaves it as it is — an UPDATE that "touches" it changes
// nothing), and an old-style worker start (task_ref empty) that names the
// record only inside its request (params.task / params.dispatch.task). "" =
// none.
func hmRenumberBlocked(ctx context.Context, q hmq, from map[string]int64, dep bool) (string, error) {
	refs := make([]string, 0, len(from))
	for r := range from {
		refs = append(refs, r)
	}
	sort.Strings(refs)
	depCol := "''"
	if dep {
		depCol = "COALESCE(dependency_task, '')"
	}
	in := hmIn(len(refs))
	args := append(hmAnys(refs), hmAnys(refs)...)
	rows, err := q.QueryContext(ctx, `SELECT id, task_ref, `+depCol+`, status, action, request FROM fleet_operations
		WHERE task_ref IN (`+in+`) OR `+depCol+` IN (`+in+`) OR (action = 'worker_start' AND task_ref = '')`, args...)
	if err != nil {
		return "", fmt.Errorf("fleet_operations: %w", err)
	}
	defer rows.Close()
	var out []string
	for rows.Next() {
		var id, ref, dref, status, action, request string
		if err := rows.Scan(&id, &ref, &dref, &status, &action, &request); err != nil {
			return "", err
		}
		_, byRef := from[ref]
		_, byDep := from[dref]
		switch {
		case status == "expired" && (byRef || byDep):
			n := ref
			if !byRef {
				n = dref
			}
			out = append(out, fmt.Sprintf("%s (expired, %s)", id, n))
		case action == "worker_start" && ref == "":
			var r struct {
				Params struct {
					Task     string `json:"task"`
					Dispatch *struct {
						Task string `json:"task"`
					} `json:"dispatch"`
				} `json:"params"`
			}
			if json.Unmarshal([]byte(request), &r) != nil {
				continue
			}
			for _, t := range []string{r.Params.Task, func() string {
				if r.Params.Dispatch != nil {
					return r.Params.Dispatch.Task
				}
				return ""
			}()} {
				if _, hit := from[t]; hit && t != "" {
					out = append(out, fmt.Sprintf("%s (an old-style worker start naming %s in its request)", id, t))
					break
				}
			}
		}
	}
	if err := rows.Err(); err != nil {
		return "", err
	}
	sort.Strings(out)
	return strings.Join(out, ", "), nil
}

// hmTaskNumbersOfOthers: target records of the people whose number the source
// gave a record of somebody else (not moved) — left where they are, listed.
func hmTaskNumbersOfOthers(ctx context.Context, sq, dq hmq, owners []string) ([]HubMoveRenumber, error) {
	rows, err := dq.QueryContext(ctx, `SELECT id, token, owner, state, outcome, title, machine, login FROM fleet_tasks
		WHERE owner IN (`+hmIn(len(owners))+`) ORDER BY id`, hmAnys(owners)...)
	if err != nil {
		return nil, err
	}
	type rec struct {
		id                                                int64
		tok, owner, state, outcome, title, machine, login string
	}
	var mine []rec
	for rows.Next() {
		var r rec
		if err := rows.Scan(&r.id, &r.tok, &r.owner, &r.state, &r.outcome, &r.title, &r.machine, &r.login); err != nil {
			rows.Close()
			return nil, err
		}
		mine = append(mine, r)
	}
	rows.Close()
	var out []HubMoveRenumber
	for _, r := range mine {
		var tok, owner string
		err := sq.QueryRowContext(ctx, `SELECT token, owner FROM fleet_tasks WHERE id = ?`, r.id).Scan(&tok, &owner)
		if errors.Is(err, sql.ErrNoRows) {
			continue
		}
		if err != nil {
			return nil, err
		}
		in := false
		for _, o := range owners {
			in = in || o == owner
		}
		if tok != r.tok && !in {
			out = append(out, HubMoveRenumber{Owner: r.owner, From: r.id, To: r.id, State: r.state, Outcome: r.outcome,
				Title: hmClip(r.title, 40), Machine: r.machine, Login: r.login, ForeignNum: true})
		}
	}
	return out, nil
}

// planOperations: the people's execution records (task_owner) by id — the
// later updated — and their previews not yet expired, by id. An operation the
// target holds under the same (actor, idem) with another id is left, listed.
func planOperations(ctx context.Context, p *hubMovePlan, sq, dq hmq, o *HubMoveOptions, eps *hmEndpoints) error {
	in := "(" + hmIn(len(o.Principals)) + ")"
	if cols, ok, err := p.colsOf("fleet_operations"); err != nil {
		return err
	} else if ok {
		t := p.rep.table("fleet_operations")
		key := []string{"id"}
		s, err := hmRead(ctx, sq, "fleet_operations", cols, key, "task_owner IN "+in+" ORDER BY id", hmAnys(o.Principals)...)
		if err != nil {
			return err
		}
		ids := make([]string, len(s.rows))
		for i, r := range s.rows {
			ids[i] = s.str(r, "id")
		}
		d, err := hmReadIn(ctx, dq, "fleet_operations", cols, key, "id", ids, "")
		if err != nil {
			return err
		}
		idem, err := hmRead(ctx, dq, "fleet_operations", cols, []string{"actor", "idem"}, "task_owner IN "+in, hmAnys(o.Principals)...)
		if err != nil {
			return err
		}
		t.Read, t.Target = int64(len(s.rows)), int64(len(idem.rows))
		for _, r := range s.rows {
			cur, have := d.by[s.k(r)]
			switch {
			case !have:
				if other, dup := idem.by[moveKey(cols, []string{"actor", "idem"}, r)]; dup {
					t.Conflicts++
					p.rep.Conflicts = append(p.rep.Conflicts, fmt.Sprintf("fleet_operations %s: the target holds its request (actor, idem) as %s — left",
						s.str(r, "id"), s.str(other, "id")))
					continue
				}
				t.Insert++
				p.insert("fleet_operations", cols, r)
			case rowsSame(cur, r):
				t.Same++
			case s.str(cur, "status") == "expired":
				// the expired guard keeps it as it is: no write would change it
				t.Kept++
				p.rep.Kept = append(p.rep.Kept, "fleet_operations "+s.str(r, "id")+": expired on the target — kept")
			case hmLater(s.str(cur, "updated"), s.str(r, "updated")):
				t.Kept++
				p.rep.Kept = append(p.rep.Kept, "fleet_operations "+s.str(r, "id")+": the target's is newer — kept")
			default:
				t.Update++
				p.update("fleet_operations", cols, key, r, cur)
			}
		}
	}
	cols, ok, err := p.colsOf("fleet_previews")
	if err != nil || !ok {
		return err
	}
	t := p.rep.table("fleet_previews")
	s, err := hmRead(ctx, sq, "fleet_previews", cols, []string{"id"}, "owner IN "+in+" AND expires > ? ORDER BY id",
		append(hmAnys(o.Principals), o.Now.Unix())...)
	if err != nil {
		return err
	}
	ids := make([]string, len(s.rows))
	for i, r := range s.rows {
		ids[i] = s.str(r, "id")
	}
	d, err := hmReadIn(ctx, dq, "fleet_previews", cols, []string{"id"}, "id", ids, "")
	if err != nil {
		return err
	}
	t.Read, t.Target = int64(len(s.rows)), int64(len(d.rows))
	for _, r := range s.rows {
		r = append([]any(nil), r...)
		if _, have := d.by[s.k(r)]; have {
			t.Same++ // the target's own (a preview is written once)
			continue
		}
		to, ok := eps.mapEP(s.str(r, "endpoint"), s.str(r, "machine"), s.str(r, "login"), true, "preview "+s.str(r, "id"))
		if !ok {
			continue
		}
		s.set(r, "endpoint", to)
		t.Insert++
		p.insert("fleet_previews", cols, r)
	}
	return nil
}

// ---- IDs ----

func planIDs(ctx context.Context, p *hubMovePlan, src *Store, sq hmq, dst *Store, dq hmq, owners []string, eps *hmEndpoints, _ map[string]bool) error {
	cols, ok, err := p.colsOf("fleet_ids")
	if err != nil {
		return err
	}
	if !ok {
		return nil
	}
	t := p.rep.table("fleet_ids")
	key := []string{"id"}
	in := "owner IN (" + hmIn(len(owners)) + ")"
	s, err := hmRead(ctx, sq, "fleet_ids", cols, key, in, hmAnys(owners)...)
	if err != nil {
		return err
	}
	d, err := hmRead(ctx, dq, "fleet_ids", cols, key, in, hmAnys(owners)...)
	if err != nil {
		return err
	}
	t.Read, t.Target = int64(len(s.rows)), int64(len(d.rows))
	ids := make([]string, 0, len(s.rows))
	for _, r := range s.rows {
		ids = append(ids, s.str(r, "id"))
	}
	// an ID the target holds under somebody else
	other, err := hmReadIn(ctx, dq, "fleet_ids", cols, key, "id", ids, "NOT ("+in+")", hmAnys(owners)...)
	if err != nil {
		return err
	}
	shorts := map[string]string{} // owner/short → id, on the target
	for _, r := range d.rows {
		shorts[d.str(r, "owner")+"/"+d.str(r, "short")] = d.str(r, "id")
	}
	won := map[string]bool{} // IDs whose source rows the target takes
	for _, r := range s.rows {
		r = append([]any(nil), r...)
		id := s.str(r, "id")
		if _, ok := other.by[s.k(r)]; ok {
			t.Conflicts++
			p.rep.Conflicts = append(p.rep.Conflicts, "fleet_ids "+id+": the target holds it for another owner — left")
			continue
		}
		cur, have := d.by[s.k(r)]
		if have && d.num(cur, "seq") > s.num(r, "seq") {
			t.Kept++
			p.rep.Kept = append(p.rep.Kept, fmt.Sprintf("fleet_ids %s: the target's has more events (seq %d > %d) — kept",
				s.str(r, "short"), d.num(cur, "seq"), s.num(r, "seq")))
			// kept, but still bound where the machine no longer is: the binding
			// follows the machine (a push from it would be "held elsewhere")
			if d.num(cur, "closed_at") == 0 {
				if ep := d.str(cur, "endpoint_id"); eps.stale(ep) {
					if to, ok := eps.mapEP(ep, d.str(cur, "machine"), d.str(cur, "login"), true, "ID "+d.str(cur, "short")); ok && to != ep {
						t.Update++
						p.exec1(`UPDATE fleet_ids SET endpoint_id = ? WHERE id = ? AND endpoint_id = ? AND seq = ?`, to, d.str(cur, "id"), ep, d.num(cur, "seq"))
					}
				}
			}
			continue
		}
		if ep := s.str(r, "endpoint_id"); ep != "" {
			live := s.num(r, "closed_at") == 0
			to, ok := eps.mapEP(ep, s.str(r, "machine"), s.str(r, "login"), live, "ID "+s.str(r, "short"))
			if !ok {
				continue
			}
			s.set(r, "endpoint_id", to)
		}
		owner := s.str(r, "owner")
		if h, taken := shorts[owner+"/"+s.str(r, "short")]; taken && h != id {
			code := s.str(r, "code")
			nl := len(s.str(r, "short")) + 1
			for ; nl <= len(code); nl++ {
				if h2, t2 := shorts[owner+"/"+code[:nl]]; !t2 || h2 == id {
					break
				}
			}
			if nl > len(code) {
				t.Conflicts++
				p.rep.Conflicts = append(p.rep.Conflicts, "fleet_ids "+id+": no free short code — left")
				continue
			}
			p.rep.Conflicts = append(p.rep.Conflicts, fmt.Sprintf("fleet_ids %s: short %s is another of the owner's IDs on the target — written as %s",
				id, s.str(r, "short"), code[:nl]))
			s.set(r, "short", code[:nl])
		}
		if have && d.str(cur, "short") != s.str(r, "short") {
			delete(shorts, owner+"/"+d.str(cur, "short"))
		}
		shorts[owner+"/"+s.str(r, "short")] = id
		won[id] = true
		switch {
		case !have:
			t.Insert++
			p.insert("fleet_ids", cols, r)
		case rowsSame(cur, r):
			t.Same++
		default:
			t.Update++
			p.update("fleet_ids", cols, key, r, cur)
		}
	}
	wonIDs := make([]string, 0, len(won))
	for id := range won {
		wonIDs = append(wonIDs, id)
	}
	sort.Strings(wonIDs)
	for _, sub := range []struct {
		table string
		key   []string
	}{{"fleet_id_natives", []string{"id", "n"}}, {"fleet_id_results", []string{"id", "seq"}}} {
		newer := func(h *hmRows, s, d []any) bool { return h.num(d, "seq") > h.num(s, "seq") }
		if sub.table == "fleet_id_results" {
			newer = func(h *hmRows, s, d []any) bool { return h.num(d, "at") > h.num(s, "at") }
		}
		if err := planChildren(ctx, p, src, sq, dst, dq, sub.table, sub.key, "id", wonIDs, newer); err != nil {
			return err
		}
	}
	for _, tb := range []string{"fleet_session_archives", "fleet_history_hides"} {
		c, ok, err := p.colsOf(tb)
		if err != nil {
			return err
		}
		if !ok {
			continue
		}
		var newer func(h *hmRows, s, d []any) bool
		if tb == "fleet_history_hides" {
			newer = func(h *hmRows, s, d []any) bool { return h.num(d, "seq") > h.num(s, "seq") }
		}
		if _, has := c.idx["archived_at"]; has && tb == "fleet_session_archives" {
			newer = func(h *hmRows, s, d []any) bool { return h.num(d, "archived_at") > h.num(s, "archived_at") }
		}
		_ = c
		if err := planChildren(ctx, p, src, sq, dst, dq, tb, []string{"owner", "id"}, "owner", owners, newer); err != nil {
			return err
		}
	}
	return nil
}

// planChildren: rows of table whose col is one of vals, the source's winning
// (unless keepTarget says the target's is newer).
func planChildren(ctx context.Context, p *hubMovePlan, src *Store, sq hmq, dst *Store, dq hmq, table string, key []string, col string, vals []string, keepTarget func(h *hmRows, s, d []any) bool) error {
	cols, ok, err := p.colsOf(table)
	if err != nil || !ok {
		return err
	}
	t := p.rep.table(table)
	s, err := hmReadIn(ctx, sq, table, cols, key, col, vals, "")
	if err != nil {
		return err
	}
	d, err := hmReadIn(ctx, dq, table, cols, key, col, vals, "")
	if err != nil {
		return err
	}
	t.Read, t.Target = int64(len(s.rows)), int64(len(d.rows))
	for _, r := range s.rows {
		cur, have := d.by[s.k(r)]
		switch {
		case !have:
			t.Insert++
			p.insert(table, cols, r)
		case rowsSame(cur, r):
			t.Same++
		case keepTarget != nil && keepTarget(s, r, cur):
			t.Kept++
			p.rep.Kept = append(p.rep.Kept, table+" "+strings.ReplaceAll(s.k(r), "\x1f", "/")+": the target's is newer — kept")
		default:
			t.Update++
			p.update(table, cols, key, r, cur)
		}
	}
	return nil
}

// ---- schedules ----

var hmScheduleSync = map[string]bool{"sync_state": true, "sync_note": true, "observed": true, "last_install": true}

func planSchedules(ctx context.Context, p *hubMovePlan, src *Store, sq hmq, dst *Store, dq hmq, o *HubMoveOptions, eps *hmEndpoints) error {
	cols, ok, err := p.colsOf("fleet_schedules")
	if err != nil || !ok {
		return err
	}
	t := p.rep.table("fleet_schedules")
	key := []string{"id"}
	in := "owner IN (" + hmIn(len(o.Principals)) + ")"
	s, err := hmRead(ctx, sq, "fleet_schedules", cols, key, in+" ORDER BY id", hmAnys(o.Principals)...)
	if err != nil {
		return err
	}
	d, err := hmRead(ctx, dq, "fleet_schedules", cols, key, in+" ORDER BY id", hmAnys(o.Principals)...)
	if err != nil {
		return err
	}
	t.Read, t.Target = int64(len(s.rows)), int64(len(d.rows))
	ids := make([]string, len(s.rows))
	for i, r := range s.rows {
		ids[i] = s.str(r, "id")
	}
	other, err := hmReadIn(ctx, dq, "fleet_schedules", cols, key, "id", ids, "NOT ("+in+")", hmAnys(o.Principals)...)
	if err != nil {
		return err
	}
	// final[owner][id] = (live, slots) after the move, for the limits
	type held struct {
		live  bool
		slots int64
	}
	final := map[string]map[string]held{}
	hold := func(owner, id string, live bool, slots int64) {
		if final[owner] == nil {
			final[owner] = map[string]held{}
		}
		final[owner][id] = held{live, slots}
	}
	for _, r := range d.rows {
		hold(d.str(r, "owner"), d.str(r, "id"), d.num(r, "deleted") == 0, d.num(r, "slots"))
	}
	same := func(a, b []any) bool {
		for i, n := range cols.names {
			if !hmScheduleSync[n] && moveNorm(a[i]) != moveNorm(b[i]) {
				return false
			}
		}
		return true
	}
	var moved []string
	for _, r := range s.rows {
		r = append([]any(nil), r...)
		id := s.str(r, "id")
		if _, ok := other.by[s.k(r)]; ok {
			t.Conflicts++
			p.rep.Conflicts = append(p.rep.Conflicts, "fleet_schedules "+id+": the target holds it for another owner — left")
			continue
		}
		deleted := s.num(r, "deleted") != 0
		if ep := s.str(r, "endpoint"); ep != "" {
			to, ok := eps.mapEP(ep, s.str(r, "hostname"), s.str(r, "login"), !deleted, "schedule "+id)
			if !ok {
				continue
			}
			s.set(r, "endpoint", to)
		}
		cur, have := d.by[s.k(r)]
		if have && d.num(cur, "revision") > s.num(r, "revision") {
			// edited on the target after the source's last edit (the machine
			// already runs against it): the target's stands
			t.Kept++
			p.rep.Kept = append(p.rep.Kept, fmt.Sprintf("fleet_schedules %s: the target's revision %d is newer than the source's %d — kept",
				id, d.num(cur, "revision"), s.num(r, "revision")))
			if d.num(cur, "deleted") == 0 {
				if ep := d.str(cur, "endpoint"); eps.stale(ep) {
					if to, ok := eps.mapEP(ep, d.str(cur, "hostname"), d.str(cur, "login"), true, "schedule "+id); ok && to != ep {
						t.Update++
						p.exec1(`UPDATE fleet_schedules SET endpoint = ?, sync_state = 'pending', sync_note = '' WHERE id = ? AND endpoint = ? AND revision = ?`,
							to, id, ep, d.num(cur, "revision"))
					}
				}
			}
			continue
		}
		// the source's stands: its runs, page and manual starts come with it
		moved = append(moved, id)
		hold(s.str(r, "owner"), id, !deleted, s.num(r, "slots"))
		if have && same(cur, r) {
			t.Same++
			continue
		}
		s.set(r, "sync_state", "pending")
		s.set(r, "sync_note", "")
		s.set(r, "observed", "{}")
		s.set(r, "last_install", int64(0))
		if deleted {
			s.set(r, "sync_state", "synced")
		}
		if have {
			t.Update++
			p.update("fleet_schedules", cols, key, r, cur)
		} else {
			t.Insert++
			p.insert("fleet_schedules", cols, r)
		}
	}
	// the target's own copies of the people's schedules the source has not:
	// on a retired (or unknown) endpoint they are deleted
	for _, r := range d.rows {
		if _, ok := s.by[d.k(r)]; ok || d.num(r, "deleted") != 0 {
			continue
		}
		ep := d.str(r, "endpoint")
		if hmPseudoEP(ep) {
			t.Notes = append(t.Notes, "kept "+d.str(r, "id")+": bound to no machine endpoint ("+strconv.Quote(ep)+")")
			continue
		}
		if de, known := eps.dst[ep]; known && !de.retired {
			t.Notes = append(t.Notes, "kept "+d.str(r, "id")+": on a live endpoint of the target")
			continue
		}
		var spec map[string]any
		if err := json.Unmarshal([]byte(d.str(r, "spec")), &spec); err != nil {
			return fmt.Errorf("fleet_schedules %s on the target: spec: %w", d.str(r, "id"), err)
		}
		rev := d.num(r, "revision") + 1
		spec["deleted"], spec["enabled"], spec["revision"] = true, false, rev
		b, _ := json.Marshal(spec)
		t.Delete++
		hold(d.str(r, "owner"), d.str(r, "id"), false, 0)
		p.exec1(`UPDATE fleet_schedules SET deleted = 1, slots = 0, revision = ?, spec = ?, sync_state = 'synced',
			sync_note = 'deleted when its people moved hubs: its endpoint is retired', updated = ? WHERE id = ? AND revision = ?`,
			rev, string(b), o.Now.Unix(), d.str(r, "id"), d.num(r, "revision"))
	}
	for owner, set := range final {
		var n, slots int64
		for _, h := range set {
			if h.live {
				n++
				slots += h.slots
			}
		}
		lim := o.ScheduleLimits.For(owner)
		if n > int64(lim.Tasks) || slots > int64(lim.DailySlots) {
			p.rep.refuse("schedule limit: %s would hold %d schedule(s) / %d daily slot(s) on the target, its limit is %d / %d (--schedule-limits: the target's CCQUOTA_FLEET_SCHEDULE_LIMITS)",
				owner, n, slots, lim.Tasks, lim.DailySlots)
		}
	}
	// each owner's lock row (scheduleLock), as a save would make it
	for _, owner := range o.Principals {
		var n int64
		if err := dq.QueryRowContext(ctx, `SELECT COUNT(*) FROM fleet_schedule_owners WHERE owner = ?`, owner).Scan(&n); err != nil {
			return err
		}
		if n == 0 && len(final[owner]) > 0 {
			p.exec1(`INSERT INTO fleet_schedule_owners (owner, revision) VALUES (?, 0)`, owner)
		}
	}
	sort.Strings(moved)
	// runs: the endpoint mapped as the schedule's own
	if err := planScheduleRuns(ctx, p, src, sq, dst, dq, moved, eps); err != nil {
		return err
	}
	// a page the target holds is its own (the target's flow wrote it): it stands
	if err := planChildren(ctx, p, src, sq, dst, dq, "fleet_schedule_pages", []string{"schedule_id"}, "schedule_id", moved,
		func(*hmRows, []any, []any) bool { return true }); err != nil {
		return err
	}
	// manual starts: inserted when absent; one the target holds for another
	// schedule is a conflict
	mc, ok, err := p.colsOf("fleet_schedule_manual")
	if err != nil || !ok {
		return err
	}
	mt := p.rep.table("fleet_schedule_manual")
	ms, err := hmReadIn(ctx, sq, "fleet_schedule_manual", mc, []string{"id"}, "schedule_id", moved, "")
	if err != nil {
		return err
	}
	mids := make([]string, len(ms.rows))
	for i, r := range ms.rows {
		mids[i] = ms.str(r, "id")
	}
	md, err := hmReadIn(ctx, dq, "fleet_schedule_manual", mc, []string{"id"}, "id", mids, "")
	if err != nil {
		return err
	}
	mt.Read, mt.Target = int64(len(ms.rows)), int64(len(md.rows))
	for _, r := range ms.rows {
		cur, have := md.by[ms.k(r)]
		switch {
		case !have:
			mt.Insert++
			p.insert("fleet_schedule_manual", mc, r)
		case rowsSame(cur, r):
			mt.Same++
		default:
			mt.Conflicts++
			p.rep.Conflicts = append(p.rep.Conflicts, "fleet_schedule_manual "+ms.str(r, "id")+": the target holds another start under it — left")
		}
	}
	return nil
}

func planScheduleRuns(ctx context.Context, p *hubMovePlan, src *Store, sq hmq, dst *Store, dq hmq, moved []string, eps *hmEndpoints) error {
	cols, ok, err := p.colsOf("fleet_schedule_runs")
	if err != nil || !ok {
		return err
	}
	t := p.rep.table("fleet_schedule_runs")
	key := []string{"id"}
	s, err := hmReadIn(ctx, sq, "fleet_schedule_runs", cols, key, "schedule_id", moved, "")
	if err != nil {
		return err
	}
	d, err := hmReadIn(ctx, dq, "fleet_schedule_runs", cols, key, "schedule_id", moved, "")
	if err != nil {
		return err
	}
	t.Read, t.Target = int64(len(s.rows)), int64(len(d.rows))
	// a run is a slot's attempt: UNIQUE(schedule_id, slot, attempt)
	slot := func(h *hmRows, r []any) string {
		return h.str(r, "schedule_id") + "\x1f" + h.str(r, "slot") + "\x1f" + h.str(r, "attempt")
	}
	slots := map[string]string{}
	for _, r := range d.rows {
		slots[slot(d, r)] = d.str(r, "id")
	}
	var kept int64
	for _, r := range s.rows {
		r = append([]any(nil), r...)
		cur, have := d.by[s.k(r)]
		if have {
			// both hubs hold it: the target's stands, whatever the source says
			// (a run the target finished and delivered is never put back to
			// running, nor its delivery undone)
			s.set(r, "endpoint", s.get(cur, "endpoint")) // the binding is the target's either way
			if rowsSame(cur, r) {
				t.Same++
			} else {
				t.Kept++
				kept++
			}
			continue
		}
		if other, taken := slots[slot(s, r)]; taken {
			t.Conflicts++
			p.rep.Conflicts = append(p.rep.Conflicts, fmt.Sprintf("fleet_schedule_runs %s: the target ran that slot's attempt as %s — left",
				s.str(r, "id"), other))
			continue
		}
		if ep := s.str(r, "endpoint"); ep != "" {
			to, ok := eps.mapEP(ep, "", "", s.str(r, "state") == "running", "run "+s.str(r, "id"))
			if !ok {
				continue
			}
			s.set(r, "endpoint", to)
		}
		t.Insert++
		slots[slot(s, r)] = s.str(r, "id")
		p.insert("fleet_schedule_runs", cols, r)
	}
	if kept > 0 {
		t.Notes = append(t.Notes, fmt.Sprintf("%d run(s) both hubs hold and tell apart: the target's stand", kept))
	}
	return nil
}

// ---- usage ----

var hmHourlyKey = []string{"hour", "account_uuid", "endpoint_id", "session_id", "os_user", "cwd",
	"model", "provider", "git_branch", "effort", "entrypoint", "is_sidechain", "source"}

func planUsage(ctx context.Context, p *hubMovePlan, src *Store, sq hmq, dst *Store, dq hmq, o *HubMoveOptions) error {
	// the people's endpoints on the source: every endpoint on a (machine,
	// login) of theirs
	rows, err := sq.QueryContext(ctx, `SELECT hostname, login FROM fleet_accounts WHERE principal_id IN (`+hmIn(len(o.Principals))+`)`, hmAnys(o.Principals)...)
	if err != nil {
		return fmt.Errorf("the source's accounts: %w", err)
	}
	pairs := map[string]bool{}
	for rows.Next() {
		var h, l string
		if err := rows.Scan(&h, &l); err != nil {
			rows.Close()
			return err
		}
		pairs[hmMachine(h)+"/"+l] = true
	}
	rows.Close()
	se, err := readEndpoints(ctx, sq)
	if err != nil {
		return err
	}
	var epIDs []string
	for id, e := range se {
		if pairs[e.machine+"/"+e.login] {
			epIDs = append(epIDs, id)
		}
	}
	sort.Strings(epIDs)
	isSrcEP := map[string]bool{}
	for _, id := range epIDs {
		isSrcEP[id] = true
	}
	since := o.UsageSince.UTC()
	hour := hourKey(since)

	// usage_events first: what the target already holds decides which hours
	// are already counted there
	ec, ok, err := p.colsOf("usage_events")
	if err != nil || !ok {
		return fmt.Errorf("usage_events: %v", err)
	}
	var names []string
	for _, n := range ec.names {
		if n != "id" {
			names = append(names, n)
		}
	}
	ec = newCredCols(names)
	et := p.rep.table("usage_events")
	sev, err := hmReadIn(ctx, sq, "usage_events", ec, nil, "endpoint_id", epIDs, "ts >= ?", since.Format(rfc))
	if err != nil {
		return err
	}
	et.Read = int64(len(sev.rows))
	accts := map[string]bool{}
	for _, r := range sev.rows {
		accts[sev.str(r, "account_uuid")] = true
	}
	hc, ok, err := p.colsOf("usage_hourly")
	if err != nil || !ok {
		return fmt.Errorf("usage_hourly: %v", err)
	}
	ht := p.rep.table("usage_hourly")
	sh, err := hmReadIn(ctx, sq, "usage_hourly", hc, hmHourlyKey, "endpoint_id", epIDs, "hour >= ?", hour)
	if err != nil {
		return err
	}
	ht.Read = int64(len(sh.rows))
	for _, r := range sh.rows {
		accts[sh.str(r, "account_uuid")] = true
	}
	acctList := make([]string, 0, len(accts))
	for a := range accts {
		acctList = append(acctList, a)
	}
	sort.Strings(acctList)
	// the target's events of those subscriptions in the window
	dk := newCredCols([]string{"account_uuid", "source", "message_uuid", "endpoint_id"})
	dev, err := hmReadIn(ctx, dq, "usage_events", dk, nil, "account_uuid", acctList, "ts >= ?", since.Format(rfc))
	if err != nil {
		return err
	}
	have := map[string]string{} // dedup key → endpoint
	for _, r := range dev.rows {
		have[dev.str(r, "account_uuid")+"\x1f"+dev.str(r, "source")+"\x1f"+dev.str(r, "message_uuid")] = dev.str(r, "endpoint_id")
		if dev.str(r, "source") == "codex" {
			have["codex\x1f"+dev.str(r, "message_uuid")] = dev.str(r, "endpoint_id")
		}
	}
	// a Codex event is one hub-wide by (source, message_uuid), whatever its
	// account (idx_codex_request_dedup): the target's under another account count
	var cx []string
	for _, r := range sev.rows {
		if sev.str(r, "source") == "codex" {
			cx = append(cx, sev.str(r, "message_uuid"))
		}
	}
	if len(cx) > 0 {
		dcx, err := hmReadIn(ctx, dq, "usage_events", dk, nil, "message_uuid", cx, "source = 'codex'")
		if err != nil {
			return err
		}
		for _, r := range dcx.rows {
			if _, ok := have["codex\x1f"+dcx.str(r, "message_uuid")]; !ok {
				have["codex\x1f"+dcx.str(r, "message_uuid")] = dcx.str(r, "endpoint_id")
			}
		}
	}
	et.Target = int64(len(dev.rows))
	elsewhere := map[string]bool{} // hour/account/endpoint/session already counted by another endpoint
	for _, r := range sev.rows {
		k := sev.str(r, "account_uuid") + "\x1f" + sev.str(r, "source") + "\x1f" + sev.str(r, "message_uuid")
		ep, dup := have[k]
		if !dup && sev.str(r, "source") == "codex" {
			ep, dup = have["codex\x1f"+sev.str(r, "message_uuid")]
		}
		switch {
		case !dup:
			et.Insert++
			p.bulkInsert("usage_events", ec, r)
			have[k] = sev.str(r, "endpoint_id")
		case ep == sev.str(r, "endpoint_id"):
			et.Same++
		default:
			et.Skipped++
			ts, _ := time.Parse(rfc, sev.str(r, "ts"))
			elsewhere[hourKey(ts)+"\x1f"+sev.str(r, "account_uuid")+"\x1f"+sev.str(r, "endpoint_id")+"\x1f"+sev.str(r, "session_id")] = true
		}
	}
	if et.Skipped > 0 {
		et.Notes = append(et.Notes, fmt.Sprintf("%d already on the target from another endpoint (a re-sent scan): not copied, their hours not counted twice", et.Skipped))
	}
	dh, err := hmReadIn(ctx, dq, "usage_hourly", hc, hmHourlyKey, "endpoint_id", epIDs, "hour >= ?", hour)
	if err != nil {
		return err
	}
	ht.Target = int64(len(dh.rows))
	for _, r := range sh.rows {
		if elsewhere[sh.str(r, "hour")+"\x1f"+sh.str(r, "account_uuid")+"\x1f"+sh.str(r, "endpoint_id")+"\x1f"+sh.str(r, "session_id")] {
			ht.Skipped++
			continue
		}
		cur, ok := dh.by[sh.k(r)]
		switch {
		case !ok:
			ht.Insert++
			p.bulkInsert("usage_hourly", hc, r)
		case rowsSame(cur, r):
			ht.Same++
		default:
			ht.Conflicts++
			if ht.Conflicts <= 10 {
				p.rep.Conflicts = append(p.rep.Conflicts, "usage_hourly "+moveKeyText(hc, []string{"hour", "endpoint_id", "session_id", "model"}, r)+": the target's differs — left")
			}
		}
	}
	// the accounts and endpoints the rows name: added when missing (an
	// endpoint retired — it reports to the source, never here); an endpoint's
	// own subscription is one of the accounts
	usedEP := map[string]bool{}
	for _, r := range sev.rows {
		usedEP[sev.str(r, "endpoint_id")] = true
	}
	for _, r := range sh.rows {
		usedEP[sh.str(r, "endpoint_id")] = true
	}
	var used []string
	for _, id := range epIDs {
		if usedEP[id] {
			used = append(used, id)
		}
	}
	for i := 0; i < len(used); i += 400 {
		part := used[i:min(len(used), i+400)]
		rows, err := sq.QueryContext(ctx, `SELECT COALESCE(account_uuid, '') FROM endpoints WHERE endpoint_id IN (`+hmIn(len(part))+`)`, hmAnys(part)...)
		if err != nil {
			return err
		}
		for rows.Next() {
			var a string
			if err := rows.Scan(&a); err != nil {
				rows.Close()
				return err
			}
			if a != "" && !accts[a] {
				accts[a] = true
				acctList = append(acctList, a)
			}
		}
		rows.Close()
	}
	sort.Strings(acctList)
	if err := planMissing(ctx, p, src, sq, dst, dq, "accounts", "account_uuid", acctList, nil); err != nil {
		return err
	}
	return planMissing(ctx, p, src, sq, dst, dq, "endpoints", "endpoint_id", used, func(h *hmRows, r []any) {
		if h.str(r, "retired_at") == "" || h.get(r, "retired_at") == nil {
			h.set(r, "retired_at", o.Now.UTC().Format(rfc))
		}
		// no token of the source's opens anything here
		h.set(r, "token_hash", hubMovedToken+":"+h.str(r, "endpoint_id")) // one per row (idx_endpoints_token)
		if _, ok := h.cols.idx["prev_token_hash"]; ok {
			h.set(r, "prev_token_hash", "")
		}
	})
}

// planMissing inserts table's rows (by col) the target lacks; never updates.
func planMissing(ctx context.Context, p *hubMovePlan, src *Store, sq hmq, dst *Store, dq hmq, table, col string, vals []string, fix func(*hmRows, []any)) error {
	cols, ok, err := p.colsOf(table)
	if err != nil || !ok {
		return err
	}
	t := p.rep.table(table)
	s, err := hmReadIn(ctx, sq, table, cols, []string{col}, col, vals, "")
	if err != nil {
		return err
	}
	d, err := hmReadIn(ctx, dq, table, cols, []string{col}, col, vals, "")
	if err != nil {
		return err
	}
	t.Read, t.Target = int64(len(s.rows)), int64(len(d.rows))
	for _, r := range s.rows {
		if _, ok := d.by[s.k(r)]; ok {
			t.Same++
			continue
		}
		r = append([]any(nil), r...)
		if fix != nil {
			fix(s, r)
		}
		t.Insert++
		p.insert(table, cols, r)
	}
	return nil
}

// ---- settings ----

// HubMoveAutoAssignPrefix is the per-person switch the move sets off
// (api.AutoAssignPersonPrefix).
const HubMoveAutoAssignPrefix = "fleet.auto_assign."

// HubMoveMaintenancePrefix is api.NodeMaintenancePrefix.
const HubMoveMaintenancePrefix = "fleet.node_maintenance."

func hmSettings(ctx context.Context, q hmq) (map[string]string, error) {
	rows, err := q.QueryContext(ctx, `SELECT key, value FROM fleet_settings`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := map[string]string{}
	for rows.Next() {
		var k, v string
		if err := rows.Scan(&k, &v); err != nil {
			return nil, err
		}
		out[k] = v
	}
	return out, rows.Err()
}

// hmSecretish names a setting whose value the listing never prints: anything
// that may hold a credential, a signing input or a code that lets someone in
// (an invite / trial code) — only its length is shown.
func hmSecretish(k string) bool {
	k = strings.ToLower(k)
	for _, w := range []string{"token", "secret", "pass", "seal", "private", "key", "code", "auth", "cookie", "webhook", "dsn", "cert", "signing", "signature", "url", "cred"} {
		if strings.Contains(k, w) {
			return true
		}
	}
	return false
}

func hmShowValue(k, v string) string {
	if hmSecretish(k) {
		return fmt.Sprintf("<%d bytes>", len(v))
	}
	return strconv.Quote(hmClip(v, 60))
}

func planSettings(ctx context.Context, p *hubMovePlan, sq, dq hmq, o *HubMoveOptions, eps *hmEndpoints) error {
	ss, err := hmSettings(ctx, sq)
	if err != nil {
		return err
	}
	ds, err := hmSettings(ctx, dq)
	if err != nil {
		return err
	}
	t := p.rep.table("fleet_settings")
	t.Read, t.Target = int64(len(ss)), int64(len(ds))
	now := o.Now.UTC().Format(rfc)
	ours := map[string]bool{}
	// every principal named: the hub reads the switch only for a person's
	// (api autoAssignOffFor), so one on a non-person owner is inert
	for _, pr := range o.Principals {
		k := HubMoveAutoAssignPrefix + pr
		ours[k] = true
		if ds[k] == "off" {
			t.Same++
			continue
		}
		t.Update++
		p.rep.Settings = append(p.rep.Settings, k+" = off (was "+hmShowValue(k, ds[k])+")")
		p.exec1(`INSERT INTO fleet_settings (key, value, updated) VALUES (?, 'off', ?)
			ON CONFLICT(key) DO UPDATE SET value = excluded.value, updated = excluded.updated`, k, now)
	}
	// the machines moved, as named: a machine some other person still uses
	// keeps its flag
	hosts := map[string]bool{}
	for _, h := range o.Machines {
		hosts[hmMachine(h)] = true
	}
	var hl []string
	for h := range hosts {
		if h != "" {
			hl = append(hl, h)
		}
	}
	sort.Strings(hl)
	for _, h := range hl {
		k := HubMoveMaintenancePrefix + h
		ours[k] = true
		if v, ok := ds[k]; ok {
			t.Delete++
			p.rep.Settings = append(p.rep.Settings, k+" removed (was "+hmShowValue(k, v)+")")
			p.exec1(`DELETE FROM fleet_settings WHERE key = ?`, k)
		}
	}
	// the keys written are as the plan read them
	ourKeys := make([]string, 0, len(ours))
	for k := range ours {
		ourKeys = append(ourKeys, k)
	}
	sort.Strings(ourKeys)
	sc := newCredCols([]string{"key", "value"})
	if err := p.check(ctx, dq, "the settings written", func(ctx context.Context, q hmq) (string, error) {
		r, err := hmReadIn(ctx, hmPlain{q}, "fleet_settings", sc, nil, "key", ourKeys, "")
		if err != nil {
			return "", err
		}
		sort.Slice(r.rows, func(i, j int) bool { return r.str(r.rows[i], "key") < r.str(r.rows[j], "key") })
		return hmHash(r.rows), nil
	}); err != nil {
		return err
	}
	var keys []string
	for k := range ss {
		keys = append(keys, k)
	}
	for k := range ds {
		if _, ok := ss[k]; !ok {
			keys = append(keys, k)
		}
	}
	sort.Strings(keys)
	for _, k := range keys {
		if ours[k] {
			continue
		}
		sv, sok := ss[k]
		dv, dok := ds[k]
		switch {
		case sok && !dok:
			p.rep.SettingsDiff = append(p.rep.SettingsDiff, k+": only the source "+hmShowValue(k, sv))
		case !sok && dok:
			p.rep.SettingsDiff = append(p.rep.SettingsDiff, k+": only the target "+hmShowValue(k, dv))
		case sv != dv:
			p.rep.SettingsDiff = append(p.rep.SettingsDiff, k+": source "+hmShowValue(k, sv)+" · target "+hmShowValue(k, dv))
		}
	}
	return nil
}

// ---- the report ----

func printHubMove(w io.Writer, r *HubMoveReport, dry bool) {
	verb := "move"
	if dry {
		verb = "dry run"
	}
	fmt.Fprintf(w, "move-principals (%s):\n", verb)
	for _, t := range r.Tables {
		fmt.Fprintf(w, "  %-24s read %d · target %d · insert %d · update %d · delete %d · same %d · kept-newer %d · skipped %d · conflict %d · renumbered %d\n",
			t.Table, t.Read, t.Target, t.Insert, t.Update, t.Delete, t.Same, t.Kept, t.Skipped, t.Conflicts, t.Renumbered)
		for _, n := range t.Notes {
			fmt.Fprintf(w, "    %s\n", n)
		}
	}
	if len(r.Endpoints) > 0 {
		fmt.Fprintf(w, "endpoints mapped (%d):\n", len(r.Endpoints))
		for _, e := range r.Endpoints {
			fmt.Fprintf(w, "  %s\n", e)
		}
	}
	if len(r.Renumbered) > 0 {
		fmt.Fprintf(w, "task numbers held by another record on the target (%d):\n", len(r.Renumbered))
		for _, x := range r.Renumbered {
			state := x.State
			if x.Outcome != "" {
				state += "/" + x.Outcome
			}
			switch {
			case x.SameRecord:
				fmt.Fprintf(w, "  T%d → T%d (%s, %s, %s/%s %q): the same record — it takes the source's number\n",
					x.From, x.To, x.Owner, state, x.Machine, x.Login, x.Title)
			case x.ForeignNum:
				fmt.Fprintf(w, "  T%d (%s, %s, %s/%s %q): the source's T%d is a person's not moved — left as it is\n",
					x.From, x.Owner, state, x.Machine, x.Login, x.Title, x.From)
			default:
				open := ""
				if x.Open {
					open = " OPEN — a session on the target carrying T" + strconv.FormatInt(x.From, 10) + " now reads the moved record"
				}
				fmt.Fprintf(w, "  T%d → T%d (%s, %s, %s/%s %q)%s\n", x.From, x.To, x.Owner, state, x.Machine, x.Login, x.Title, open)
			}
		}
	}
	if r.TaskTop > 0 {
		fmt.Fprintf(w, "task counter: the next record is T%d or later\n", r.TaskTop+1)
	}
	if len(r.Settings) > 0 {
		fmt.Fprintln(w, "settings written:")
		for _, s := range r.Settings {
			fmt.Fprintf(w, "  %s\n", s)
		}
	}
	if len(r.SettingsDiff) > 0 {
		fmt.Fprintf(w, "settings that differ (listed, not changed: %d):\n", len(r.SettingsDiff))
		for _, s := range r.SettingsDiff {
			fmt.Fprintf(w, "  %s\n", s)
		}
	}
	if len(r.Conflicts) > 0 {
		fmt.Fprintf(w, "conflicts (%d):\n", len(r.Conflicts))
		for _, c := range r.Conflicts {
			fmt.Fprintf(w, "  %s\n", c)
		}
	}
	if len(r.Left) > 0 {
		fmt.Fprintf(w, "live bindings left on machines not moved — the target's endpoint as it is (%d):\n", len(r.Left))
		for _, c := range r.Left {
			fmt.Fprintf(w, "  %s\n", c)
		}
	}
	if len(r.Kept) > 0 {
		fmt.Fprintf(w, "kept — the target's is newer (%d):\n", len(r.Kept))
		for _, c := range r.Kept {
			fmt.Fprintf(w, "  %s\n", c)
		}
	}
	if len(r.OthersLive) > 0 {
		fmt.Fprintf(w, "live records of people not named, bound to the machines moved (%d):\n", len(r.OthersLive))
		for _, c := range r.OthersLive {
			fmt.Fprintf(w, "  %s\n", c)
		}
	}
	if r.LockOps > 0 || r.LockChecks > 0 {
		fmt.Fprintf(w, "under the lock: %d write(s), %d check(s) of the target\n", r.LockOps, r.LockChecks)
	}
	if len(r.Refusals) > 0 {
		fmt.Fprintf(w, "REFUSED — nothing written (%d):\n", len(r.Refusals))
		for _, c := range r.Refusals {
			fmt.Fprintf(w, "  %s\n", c)
		}
		return
	}
	if r.Locked > 0 {
		fmt.Fprintf(w, "the target's tables were held %s\n", r.Locked.Round(time.Millisecond))
	}
	for _, b := range r.Bulk {
		fmt.Fprintf(w, "after the lock, %s\n", b)
	}
	if r.Checked {
		verdict := "ok"
		if r.Residual > 0 {
			verdict = "DIFFER — the move above IS COMMITTED; read what still differs"
		}
		fmt.Fprintf(w, "check: a second plan finds %d write(s) — %s\n", r.Residual, verdict)
		for _, q := range r.ResidualOps {
			fmt.Fprintf(w, "  still: %s\n", q)
		}
	}
}
