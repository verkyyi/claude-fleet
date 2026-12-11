package store

import (
	"context"
	"database/sql"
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
// What moves, and how a row on both sides is judged:
//
//   - fleet_tasks (owner ∈ the people): by number. The same number holding the
//     same record (its token) on both sides: the source's wins. The same number
//     holding ANOTHER record on the target: the target's is renumbered above both
//     hubs' highest (its token, ID and code stay), the source's takes the number.
//     A target record that is still open (version 1, no terminal outcome) is not
//     renumbered unless asked (RenumberOpen): a session on the target carrying its
//     old number would read the moved record from then on. Then the task counter
//     is raised past the source's highest.
//   - fleet_ids (+ fleet_id_natives, fleet_id_results), fleet_session_archives,
//     fleet_history_hides: by ID; the one with more events (seq) wins, the source's
//     on a tie. A short code another of the owner's IDs holds on the target is
//     lengthened and listed.
//   - fleet_schedules (+ runs, manual starts, pages): the source's spec, revision
//     and all, wins; sent to the machine again (pending). A target copy of one of
//     the people's schedules on an endpoint that is retired (or the target does
//     not know) and that the source does not have is deleted (marked deleted). The
//     owners' limits are checked first.
//   - usage (UsageSince): usage_events and usage_hourly of the people's endpoints
//     from that hour on, with the endpoints (retired) and accounts they name.
//     Events by their dedup key; hourly rows by their key, inserted only where the
//     target has none — an hour whose events the target already holds from another
//     endpoint (a node that re-sent its scan) is skipped, never counted twice.
//   - settings: fleet.auto_assign.<person> = off for each person moved;
//     fleet.node_maintenance.<machine> removed for each machine moved; every other
//     difference listed, never changed.
//
// Every live binding (a schedule not deleted, an open ID, a running run) names
// an endpoint the target has, online and not retired: a source endpoint the
// target does not know is mapped by (machine, login) to the target's endpoint
// there; none — the machine has not joined the target yet — or more than one is a
// refusal, nothing written. History (a closed ID, a finished run, a task's
// execution endpoint) is mapped the same way when it can be, else kept.
//
// Every write happens in one transaction on the target, after the reads that
// decided it, under a lock on the tables it writes (Postgres); a refusal writes
// nothing. A second run plans nothing.

// HubMoveOptions steer HubMove.
type HubMoveOptions struct {
	// Principals are the owners moved: gh:<id> / p:<uuid>, and "operator" for
	// records an admin's machines filed under that name.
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
	DryRun       bool
	Now          time.Time
	Out          io.Writer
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
}

type hubMovePlan struct {
	rep  *HubMoveReport
	cols map[string]*credCols
	ops  []hmOp
	// raise: the task counter's new top (0 = leave it)
	raise int64
}

func (p *hubMovePlan) insert(table string, cols *credCols, row []any) {
	ph := strings.TrimSuffix(strings.Repeat("?, ", len(cols.names)), ", ")
	p.ops = append(p.ops, hmOp{`INSERT INTO ` + quoteIdent(table) + ` (` + strings.Join(quoteAll(cols.names), ", ") + `) VALUES (` + ph + `)`,
		append([]any(nil), row...)})
}

func (p *hubMovePlan) update(table string, cols *credCols, key []string, row []any) {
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
	p.ops = append(p.ops, hmOp{`UPDATE ` + quoteIdent(table) + ` SET ` + strings.Join(set, ", ") + ` WHERE ` + strings.Join(where, " AND "),
		append(args, wargs...)})
}

func (p *hubMovePlan) exec(q string, args ...any) { p.ops = append(p.ops, hmOp{q, args}) }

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
	return out, rows.Err()
}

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
	"usage_events", "usage_hourly", "accounts", "endpoints"}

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
		e := hmEndpoint{id: id, machine: hmMachine(h), login: u, retired: ret != "", moved: tok == hubMovedToken}
		e.seen, _ = time.Parse(rfc, seen)
		out[id] = e
	}
	return out, rows.Err()
}

// mapEP is where a source endpoint's binding goes on the target: live = the
// row is a live binding (a target endpoint retired there will not do).
// machine/login stand in when the source has no row for it.
func (m *hmEndpoints) mapEP(id, machine, login string, live bool, what string) (string, bool) {
	if id == "" {
		return "", true
	}
	if to, ok := m.o.EndpointMap[id]; ok {
		if _, known := m.dst[to]; !known {
			m.rep.refuse("--map-endpoint %s=%s: the target has no endpoint %s", id, to, to)
			return "", false
		}
		m.note(id, to, machine)
		return to, true
	}
	if d, ok := m.dst[id]; ok && !d.moved && (!live || !d.retired) {
		return id, true // the same endpoint on both (from before the split)
	}
	if s, ok := m.src[id]; ok {
		machine, login = s.machine, s.login
	}
	machine = hmMachine(machine)
	var hits []hmEndpoint
	for _, d := range m.dst {
		if d.retired || d.machine != machine || d.login != login || machine == "" {
			continue
		}
		if m.o.OnlineWithin > 0 && (d.seen.IsZero() || m.o.Now.Sub(d.seen) > m.o.OnlineWithin) {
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

func (m *hmEndpoints) note(from, to, machine string) {
	if from == to {
		return
	}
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
	if o.DryRun {
		p, err := planHubMove(ctx, src, src.read, dst, dst.write, &o, cols)
		if err != nil {
			return nil, err
		}
		printHubMove(o.Out, p.rep, true)
		return p.rep, nil
	}
	tx, err := dst.write.BeginTx(ctx, nil)
	if err != nil {
		return nil, err
	}
	defer tx.Rollback()
	if dst.d.pg() {
		// the live hub's writers wait (its reads do not) while the plan is
		// read and written: a record numbered meanwhile would take a number
		// this plan hands out
		if _, err := tx.ExecContext(ctx, `LOCK TABLE fleet_tasks, fleet_ids, fleet_schedules, fleet_schedule_runs, fleet_settings IN SHARE ROW EXCLUSIVE MODE`); err != nil {
			return nil, fmt.Errorf("lock the target's tables: %w", err)
		}
	} else if _, err := tx.ExecContext(ctx, `UPDATE fleet_settings SET key = key WHERE 1 = 0`); err != nil {
		return nil, err // SQLite: take the write lock before the reads
	}
	p, err := planHubMove(ctx, src, src.read, dst, tx, &o, cols)
	if err != nil {
		return nil, err
	}
	if !p.rep.OK() {
		printHubMove(o.Out, p.rep, false)
		return p.rep, nil
	}
	for _, op := range p.ops {
		if _, err := tx.ExecContext(ctx, op.q, op.args...); err != nil {
			return nil, fmt.Errorf("%s: %w", hmClip(op.q, 80), err)
		}
	}
	if p.raise > 0 {
		if err := raiseTaskCounter(ctx, dst, tx, p.raise); err != nil {
			return nil, fmt.Errorf("raise the task counter: %w", err)
		}
	}
	if err := tx.Commit(); err != nil {
		return nil, err
	}
	// the check: the same plan again finds nothing to do
	chk, err := planHubMove(ctx, src, src.read, dst, dst.write, &o, cols)
	if err != nil {
		return nil, fmt.Errorf("check after the move: %w", err)
	}
	p.rep.Residual, p.rep.Checked = len(chk.ops), true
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
	owners := o.Principals
	movedIDs, err := planTasks(ctx, p, src, sq, dst, dq, o, eps)
	if err != nil {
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
	froms := make([]string, 0, len(eps.used))
	for f := range eps.used {
		froms = append(froms, f)
	}
	sort.Strings(froms)
	for _, f := range froms {
		s := se[f]
		p.rep.Endpoints = append(p.rep.Endpoints, fmt.Sprintf("%s (%s/%s) → %s", f, s.machine, s.login, eps.used[f]))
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
		open := s.num(cur, "authority_version") != 0 && !taskTerminal(s.str(cur, "outcome"))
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
	// the moves, through numbers no record has (minus the old one), so a swap
	// or a chain never meets a taken number; references follow the same way
	for _, m := range moves {
		p.exec(`UPDATE fleet_tasks SET id = ? WHERE id = ? AND token = ?`, -m.from, m.from, m.tok)
	}
	for _, m := range moves {
		p.exec(`UPDATE fleet_tasks SET id = ? WHERE id = ? AND token = ?`, m.to, -m.from, m.tok)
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
		}
	}
	// pass 2: the source's records, over whatever now holds their number
	for _, r := range s.rows {
		r = append([]any(nil), r...)
		if skip[s.k(r)] {
			continue
		}
		if ep := s.str(r, "execution_endpoint"); ep != "" {
			to, ok := eps.mapEP(ep, s.str(r, "machine"), s.str(r, "login"), false, "task T"+s.str(r, "id"))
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
		default:
			t.Update++
			p.update("fleet_tasks", cols, key, r)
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
			p.update("fleet_ids", cols, key, r)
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
		if err := planChildren(ctx, p, src, sq, dst, dq, sub.table, sub.key, "id", wonIDs, nil); err != nil {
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
		default:
			t.Update++
			p.update(table, cols, key, r)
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
		moved = append(moved, id)
		hold(s.str(r, "owner"), id, !deleted, s.num(r, "slots"))
		cur, have := d.by[s.k(r)]
		if have && same(cur, r) {
			t.Same++
			continue
		}
		if have && d.num(cur, "revision") > s.num(r, "revision") {
			p.rep.Conflicts = append(p.rep.Conflicts, fmt.Sprintf("fleet_schedules %s: the target had revision %d, the source's %d is written",
				id, d.num(cur, "revision"), s.num(r, "revision")))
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
			p.update("fleet_schedules", cols, key, r)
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
		p.exec(`UPDATE fleet_schedules SET deleted = 1, slots = 0, revision = ?, spec = ?, sync_state = 'synced',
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
			p.exec(`INSERT INTO fleet_schedule_owners (owner, revision) VALUES (?, 0)`, owner)
		}
	}
	sort.Strings(moved)
	// runs: the endpoint mapped as the schedule's own
	if err := planScheduleRuns(ctx, p, src, sq, dst, dq, moved, eps); err != nil {
		return err
	}
	if err := planChildren(ctx, p, src, sq, dst, dq, "fleet_schedule_pages", []string{"schedule_id"}, "schedule_id", moved, nil); err != nil {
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
	for _, r := range s.rows {
		r = append([]any(nil), r...)
		if ep := s.str(r, "endpoint"); ep != "" {
			to, ok := eps.mapEP(ep, "", "", s.str(r, "state") == "running", "run "+s.str(r, "id"))
			if !ok {
				continue
			}
			s.set(r, "endpoint", to)
		}
		cur, have := d.by[s.k(r)]
		switch {
		case !have:
			t.Insert++
			p.insert("fleet_schedule_runs", cols, r)
		case rowsSame(cur, r):
			t.Same++
		default:
			t.Update++
			p.update("fleet_schedule_runs", cols, key, r)
		}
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
			p.insert("usage_events", ec, r)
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
			p.insert("usage_hourly", hc, r)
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
		h.set(r, "token_hash", hubMovedToken)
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
	for _, w := range []string{"token", "secret", "pass", "seal", "private", "key", "code", "auth", "cookie", "webhook", "dsn", "cert", "sign"} {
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
		p.exec(`INSERT INTO fleet_settings (key, value, updated) VALUES (?, 'off', ?)
			ON CONFLICT(key) DO UPDATE SET value = excluded.value, updated = excluded.updated`, k, now)
	}
	// the machines moved: every machine a live binding was mapped onto, and
	// every machine of the people's accounts on the source
	hosts := map[string]bool{}
	for h := range eps.hosts {
		hosts[h] = true
	}
	rows, err := sq.QueryContext(ctx, `SELECT hostname FROM fleet_accounts WHERE principal_id IN (`+hmIn(len(o.Principals))+`)`, hmAnys(o.Principals)...)
	if err != nil {
		return err
	}
	for rows.Next() {
		var h string
		if err := rows.Scan(&h); err != nil {
			rows.Close()
			return err
		}
		hosts[hmMachine(h)] = true
	}
	rows.Close()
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
			p.exec(`DELETE FROM fleet_settings WHERE key = ?`, k)
		}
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
	if len(r.Refusals) > 0 {
		fmt.Fprintf(w, "REFUSED — nothing written (%d):\n", len(r.Refusals))
		for _, c := range r.Refusals {
			fmt.Fprintf(w, "  %s\n", c)
		}
		return
	}
	if r.Checked {
		verdict := "ok"
		if r.Residual > 0 {
			verdict = "DIFFER"
		}
		fmt.Fprintf(w, "check: a second plan finds %d write(s) — %s\n", r.Residual, verdict)
		for _, q := range r.ResidualOps {
			fmt.Fprintf(w, "  still: %s\n", q)
		}
	}
}
