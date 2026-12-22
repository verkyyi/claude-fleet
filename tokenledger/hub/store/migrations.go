package store

import (
	"database/sql"
	"encoding/json"
	"fmt"
	"log"
	"math"
	"sort"
	"strconv"
	"strings"
	"time"
)

// Numbered migrations: the changes a database cannot get from schema.sql's
// CREATE IF NOT EXISTS and migrate()'s added columns — a table dropped, rows
// deleted. Each runs once, in its own transaction, and is recorded in
// hub_migrations with what it did; the number is what the deploy RUNBOOK
// names (deploy/k8s/RUNBOOK.md «库迁移»). Rolling one back is the previous
// image plus the snapshot hub-deploy takes before every release — there is no
// down migration.

// migration is one numbered step.
type migration struct {
	ID   int
	Name string
	Run  func(d dialect, tx *sql.Tx) (map[string]int64, error)
}

// migrations is every numbered step, in order. Never renumber or edit one
// that has shipped: a database records the number it ran.
var migrations = []migration{
	{ID: 1, Name: "remove-company-business", Run: removeCompanyBusiness},
	{ID: 2, Name: "hub-users-principal", Run: hubUsersPrincipal},
	{ID: 3, Name: "remove-spot-nodes", Run: removeSpotNodes},
	{ID: 4, Name: "remove-hub-tickets", Run: removeHubTickets},
	{ID: 5, Name: "remove-pool-move-when-full", Run: removePoolMoveWhenFull},
	{ID: 6, Name: "member-limits-tokens", Run: memberLimitsTokens},
}

// TrialTokensPerUSD is what migration 6 turns a trial's dollar ceiling into
// (claude-fleet T796): $20 → 3,000,000 tokens, the trial the operator chose.
// A token here is counted as every limit counts it — input + cache write +
// output, a cache read not.
const TrialTokensPerUSD = 150_000

// memberLimitsTokens is migration 6 (claude-fleet T796): a trial member's
// limits are read in tokens, so every fleet.member_limits.<principal> and the
// fleet.apply.trial terms still holding usd=<dollars> get tokens=<dollars ×
// TrialTokensPerUSD> in its place (a value with tokens= already just loses
// its usd=). detail counts the rows rewritten. Rolling back is the previous
// image, which refuses tokens= and so reads no limit for those rows — put
// the old values back from hub-deploy's snapshot.
func memberLimitsTokens(d dialect, tx *sql.Tx) (map[string]int64, error) {
	done := map[string]int64{}
	if ok, err := d.tableExists(tx, "fleet_settings"); err != nil || !ok {
		return done, err
	}
	rows, err := tx.Query(`SELECT key, value FROM fleet_settings WHERE key LIKE 'fleet.member_limits.%' OR key = 'fleet.apply.trial'`)
	if err != nil {
		return nil, err
	}
	type kv struct{ k, v string }
	var change []kv
	for rows.Next() {
		var k, v string
		if err := rows.Scan(&k, &v); err != nil {
			rows.Close()
			return nil, err
		}
		if k != "fleet.apply.trial" && !strings.HasPrefix(k, "fleet.member_limits.") {
			continue
		}
		if nv, ok := usdToTokens(v); ok {
			change = append(change, kv{k, nv})
		}
	}
	rows.Close()
	if err := rows.Err(); err != nil {
		return nil, err
	}
	for _, c := range change {
		if _, err := tx.Exec(`UPDATE fleet_settings SET value = ? WHERE key = ?`, c.v, c.k); err != nil {
			return nil, fmt.Errorf("rewrite %s: %w", c.k, err)
		}
	}
	if len(change) > 0 {
		done["rewritten.fleet_settings"] = int64(len(change))
	}
	return done, nil
}

// usdToTokens rewrites one limits value's usd= part; ok false = nothing to do.
func usdToTokens(v string) (string, bool) {
	parts := strings.Split(v, ",")
	hasTokens := false
	for _, p := range parts {
		if strings.HasPrefix(strings.TrimSpace(p), "tokens=") {
			hasTokens = true
		}
	}
	changed := false
	out := parts[:0:0]
	for _, p := range parts {
		k, val, _ := strings.Cut(strings.TrimSpace(p), "=")
		if k != "usd" {
			out = append(out, p)
			continue
		}
		changed = true
		if hasTokens {
			continue
		}
		f, err := strconv.ParseFloat(strings.TrimPrefix(val, "$"), 64)
		if err != nil || f <= 0 {
			continue
		}
		out = append(out, "tokens="+strconv.FormatInt(int64(math.Round(f*TrialTokensPerUSD)), 10))
	}
	return strings.Join(out, ","), changed
}

// RetiredSettings are hub settings no reader takes any more: a stored row is
// ignored, a PUT refused, and migration 5 deletes the row.
//   - pool.move_when_full (claude-fleet T543, EPIC T542): "move a session when
//     its subscription is full" was never this switch's to do — the pool picks
//     a subscription per request — and on a node it only ran the local
//     account-swap planner, which failed every time on a separated login.
//   - fleet.materials.text_engine · claude_model · codex_model (2026-12-21):
//     物料台's copy step is one chain of subscription models now,
//     fleet.materials.text_models (+ text_effort). Migration 5 had already run,
//     so a stored row of these stays in the table, read by nothing.
var RetiredSettings = []string{"pool.move_when_full",
	"fleet.materials.text_engine", "fleet.materials.claude_model", "fleet.materials.codex_model"}

// removePoolMoveWhenFull is migration 5 (claude-fleet T543): the retired
// settings' rows (RetiredSettings, and a start's copy mark of one) are deleted.
// detail counts them. Rolling back is the previous image, which reads the
// setting as its default (off); the old value is in hub-deploy's snapshot.
func removePoolMoveWhenFull(d dialect, tx *sql.Tx) (map[string]int64, error) {
	done := map[string]int64{}
	if ok, err := d.tableExists(tx, "fleet_settings"); err != nil || !ok {
		return done, err
	}
	keys := []string{}
	for _, k := range RetiredSettings {
		keys = append(keys, k, "hub.legacy_migrated."+k)
	}
	res, err := tx.Exec(`DELETE FROM fleet_settings WHERE key IN ('` + strings.Join(keys, "', '") + `')`)
	if err != nil {
		return nil, fmt.Errorf("delete the retired settings: %w", err)
	}
	if n, _ := res.RowsAffected(); n > 0 {
		done["deleted.fleet_settings"] = n
	}
	return done, nil
}

// ticketTables are the hub tickets' tables (claude-fleet#2676 / #2677): the
// tickets, their threads, the per-repo number and the old GitHub registry.
var ticketTables = []string{"fleet_ticket_comments", "fleet_ticket_seq", "fleet_ticket_index", "fleet_tickets"}

// removeHubTickets is migration 4 (claude-fleet#4898, T477): a task's ticket
// is its hub record, so the hub's own tickets are gone and their tables are
// dropped. detail counts each table's rows. Rolling back is the previous
// image, which recreates them empty, plus hub-deploy's snapshot for the rows.
func removeHubTickets(d dialect, tx *sql.Tx) (map[string]int64, error) {
	done := map[string]int64{}
	for _, t := range ticketTables {
		if ok, err := d.tableExists(tx, t); err != nil {
			return nil, err
		} else if !ok {
			continue
		}
		var n int64
		if err := tx.QueryRow(`SELECT COUNT(*) FROM ` + t).Scan(&n); err != nil {
			return nil, err
		}
		if _, err := tx.Exec(`DROP TABLE ` + t); err != nil {
			return nil, fmt.Errorf("drop %s: %w", t, err)
		}
		done["dropped."+t] = n
	}
	return done, nil
}

// spotSettings are the fleet settings only the SPOT nodes read: the switch,
// the placement weight, the start's copy mark of the old image variable, and
// a request one replica handed the leader.
var spotSettings = []string{"fleet.spot", "fleet.spot_weight", "hub.legacy_migrated.fleet.spot", "spot.want"}

// removeSpotNodes is migration 3 (claude-fleet#4797): the SPOT execution
// nodes are gone, so their ledger fleet_spot_nodes is dropped and their
// settings deleted. detail counts both, and the endpoints still marked
// ephemeral (left as they are: nothing reads node_kind any more). Rolling
// back is the previous image, which recreates the table empty at its start,
// plus hub-deploy's snapshot for the rows.
func removeSpotNodes(d dialect, tx *sql.Tx) (map[string]int64, error) {
	done := map[string]int64{}
	if ok, err := d.tableExists(tx, "fleet_spot_nodes"); err != nil {
		return nil, err
	} else if ok {
		var n int64
		if err := tx.QueryRow(`SELECT COUNT(*) FROM fleet_spot_nodes`).Scan(&n); err != nil {
			return nil, err
		}
		if _, err := tx.Exec(`DROP TABLE fleet_spot_nodes`); err != nil {
			return nil, fmt.Errorf("drop fleet_spot_nodes: %w", err)
		}
		done["dropped.fleet_spot_nodes"] = n
	}
	if ok, err := d.tableExists(tx, "fleet_settings"); err != nil {
		return nil, err
	} else if ok {
		in := "'" + strings.Join(spotSettings, "', '") + "'"
		res, err := tx.Exec(`DELETE FROM fleet_settings WHERE key IN (` + in + `)`)
		if err != nil {
			return nil, fmt.Errorf("delete the SPOT settings: %w", err)
		}
		if n, _ := res.RowsAffected(); n > 0 {
			done["deleted.fleet_settings"] = n
		}
	}
	cols, err := d.columns(tx, "endpoints")
	if err != nil {
		return nil, err
	}
	for _, c := range cols {
		if c.name != "node_kind" {
			continue
		}
		var n int64
		if err := tx.QueryRow(`SELECT COUNT(*) FROM endpoints WHERE node_kind = 'ephemeral'`).Scan(&n); err != nil {
			return nil, err
		}
		if n > 0 {
			done["kept.ephemeral_endpoints"] = n
		}
	}
	return done, nil
}

// RemovedSources are the usage sources migration 1 deleted (claude-fleet#1987):
// a gateway's metered calls, vendor invoices and voice-call usage. Nothing on
// this hub takes them any more; the rows that remain are Claude and Codex.
var RemovedSources = []string{"gateway", "vendor_bill", "voice"}

// removedTables are the tables of the features migration 1 removed: the
// business ledger, repo progress, share links, the findings notifier's memory.
var removedTables = []string{
	"growth_facts",
	"repo_issues", "repo_days", "repo_health", "repo_human_steps", "repo_human_days",
	"share_links",
	"finding_notices",
}

// sourceTables carry a `source` column; migration 1 deletes the removed
// sources' rows from each and leaves every other row alone.
var sourceTables = []string{
	"usage_events", "usage_hourly", "accounts", "quota_snapshots",
	"source_collectors", "source_account_switches", "source_pool_bindings",
	"account_usage_observations", "subscription_plans",
}

func removeCompanyBusiness(d dialect, tx *sql.Tx) (map[string]int64, error) {
	done := map[string]int64{}
	in := "'" + RemovedSources[0] + "'"
	for _, src := range RemovedSources[1:] {
		in += ", '" + src + "'"
	}
	for _, t := range sourceTables {
		if err := deleteRows(d, tx, t, fmt.Sprintf(`source IN (%s)`, in), done, map[string]bool{}); err != nil {
			return nil, fmt.Errorf("delete removed sources from %s: %w", t, err)
		}
	}
	for _, t := range removedTables {
		var n int64
		if ok, err := d.tableExists(tx, t); err != nil {
			return nil, err
		} else if !ok {
			continue
		}
		if err := tx.QueryRow(fmt.Sprintf(`SELECT COUNT(*) FROM %s`, t)).Scan(&n); err != nil {
			return nil, err
		}
		if _, err := tx.Exec(`DROP TABLE ` + t); err != nil {
			return nil, fmt.Errorf("drop %s: %w", t, err)
		}
		done["dropped."+t] = n
	}
	// The shippers' tokens pushed into what was just dropped; nothing on this
	// hub accepts their data now, so they stop authenticating anywhere.
	res, err := tx.Exec(`UPDATE endpoints SET retired_at = ?
		WHERE kind IN ('repo_shipper', 'growth_shipper', 'growth_reader') AND retired_at IS NULL`,
		fmtTime(time.Now()))
	if err != nil {
		return nil, fmt.Errorf("retire shipper enrollments: %w", err)
	}
	if n, _ := res.RowsAffected(); n > 0 {
		done["retired.shippers"] = n
	}
	return done, nil
}

// deleteRows deletes table's rows matching where, after letting go of every
// row elsewhere that references one of them (claude-fleet#2050: production's
// endpoints pointed at the gateway / voice accounts, and the bare DELETE died
// on FOREIGN KEY constraint failed). The references come from PRAGMA
// foreign_key_list (Postgres: pg_constraint) over every table, not from a list written here, so a table
// added later is covered: a nullable reference is set NULL (an endpoint goes
// back to "enrolled, never reported" and keeps its row), a NOT NULL one is
// deleted with its own dependents first. Counts land in done as
// "deleted.<table>" / "unlinked.<table>.<column>".
func deleteRows(d dialect, tx *sql.Tx, table, where string, done map[string]int64, visiting map[string]bool) error {
	if visiting[table] {
		return fmt.Errorf("foreign keys cycle through %s", table)
	}
	visiting[table] = true
	defer delete(visiting, table)

	refs, err := referencesTo(d, tx, table)
	if err != nil {
		return err
	}
	for _, r := range refs {
		// The child rows whose key is one of the rows about to go.
		match := fmt.Sprintf(`(%s) IN (SELECT %s FROM %s WHERE %s)`,
			strings.Join(r.from, ", "), strings.Join(r.to, ", "), table, where)
		if r.nullable {
			set := make([]string, len(r.from))
			for i, c := range r.from {
				set[i] = c + " = NULL"
			}
			res, err := tx.Exec(fmt.Sprintf(`UPDATE %s SET %s WHERE %s`, r.child, strings.Join(set, ", "), match))
			if err != nil {
				return fmt.Errorf("unlink %s.%s: %w", r.child, strings.Join(r.from, ","), err)
			}
			if n, _ := res.RowsAffected(); n > 0 {
				done["unlinked."+r.child+"."+strings.Join(r.from, ",")] += n
			}
			continue
		}
		if err := deleteRows(d, tx, r.child, match, done, visiting); err != nil {
			return err
		}
	}
	res, err := tx.Exec(fmt.Sprintf(`DELETE FROM %s WHERE %s`, table, where))
	if err != nil {
		return fmt.Errorf("delete from %s: %w", table, err)
	}
	if n, _ := res.RowsAffected(); n > 0 {
		done["deleted."+table] += n
	}
	return nil
}

// fkRef is one foreign key from child(from…) to a parent's (to…).
type fkRef struct {
	child    string
	from, to []string
	nullable bool // every from column may hold NULL
}

// referencesTo lists every foreign key, in any table, that points at parent.
func referencesTo(d dialect, tx *sql.Tx, parent string) ([]fkRef, error) {
	tables, err := d.tables(tx)
	if err != nil {
		return nil, err
	}
	var parentPK []string
	var out []fkRef
	for _, child := range tables {
		fks, err := d.foreignKeys(tx, child)
		if err != nil {
			return nil, err
		}
		var mine []fkRef
		for _, fk := range fks {
			if strings.EqualFold(fk.table, parent) {
				mine = append(mine, fkRef{child: child, from: fk.from, to: fk.to, nullable: true})
			}
		}
		if len(mine) == 0 {
			continue
		}
		cols, err := d.columns(tx, child)
		if err != nil {
			return nil, err
		}
		// A primary-key column counts as NOT NULL: SQLite would let a
		// non-integer one hold NULL, the hub never does.
		notnull := map[string]bool{}
		for _, c := range cols {
			notnull[c.name] = c.notNull || c.pk != 0
		}
		for _, r := range mine {
			if r.to[0] == "" { // "" = the parent's primary key
				if parentPK == nil {
					if parentPK, err = primaryKey(d, tx, parent); err != nil {
						return nil, err
					}
				}
				if len(parentPK) != len(r.from) {
					return nil, fmt.Errorf("foreign key %s → %s: %d columns against a %d-column key", child, parent, len(r.from), len(parentPK))
				}
				r.to = parentPK
			}
			for _, c := range r.from {
				if notnull[c] {
					r.nullable = false
				}
			}
			out = append(out, r)
		}
	}
	return out, nil
}

// primaryKey lists table's primary-key columns in key order.
func primaryKey(d dialect, tx *sql.Tx, table string) ([]string, error) {
	cols, err := d.columns(tx, table)
	if err != nil {
		return nil, err
	}
	sort.SliceStable(cols, func(i, j int) bool { return cols[i].pk < cols[j].pk })
	var out []string
	for _, c := range cols {
		if c.pk > 0 {
			out = append(out, c.name)
		}
	}
	if len(out) == 0 {
		out = []string{"rowid"}
	}
	return out, nil
}

// runMigrations applies every numbered migration this database has not run.
func runMigrations(db *sql.DB) error {
	if _, err := db.Exec(`CREATE TABLE IF NOT EXISTS hub_migrations (
		id         INTEGER PRIMARY KEY,
		name       TEXT NOT NULL,
		applied_at TEXT NOT NULL,
		detail     TEXT NOT NULL DEFAULT '{}'
	)`); err != nil {
		return fmt.Errorf("create hub_migrations: %w", err)
	}
	for _, m := range migrations {
		var n int
		if err := db.QueryRow(`SELECT COUNT(*) FROM hub_migrations WHERE id = ?`, m.ID).Scan(&n); err != nil {
			return fmt.Errorf("read hub_migrations: %w", err)
		}
		if n > 0 {
			continue
		}
		tx, err := db.Begin()
		if err != nil {
			return err
		}
		done, err := m.Run(dialectOf(db), tx)
		if err != nil {
			tx.Rollback()
			return fmt.Errorf("migration %d (%s): %w", m.ID, m.Name, err)
		}
		detail, _ := json.Marshal(done)
		if _, err := tx.Exec(`INSERT INTO hub_migrations (id, name, applied_at, detail) VALUES (?, ?, ?, ?)`,
			m.ID, m.Name, fmtTime(time.Now()), string(detail)); err != nil {
			tx.Rollback()
			return fmt.Errorf("record migration %d: %w", m.ID, err)
		}
		if err := tx.Commit(); err != nil {
			return fmt.Errorf("migration %d (%s): %w", m.ID, m.Name, err)
		}
		log.Printf("store: migration %d (%s) applied: %s", m.ID, m.Name, detail)
	}
	return nil
}

// Migration is one applied numbered migration, as hub_migrations holds it.
type Migration struct {
	ID        int
	Name      string
	AppliedAt string
	Detail    string
}

// Migrations lists the numbered migrations this database has run.
func (s *Store) Migrations() ([]Migration, error) {
	rows, err := s.read.Query(`SELECT id, name, applied_at, detail FROM hub_migrations ORDER BY id`)
	if err != nil {
		return nil, fmt.Errorf("list migrations: %w", err)
	}
	defer rows.Close()
	var out []Migration
	for rows.Next() {
		var m Migration
		if err := rows.Scan(&m.ID, &m.Name, &m.AppliedAt, &m.Detail); err != nil {
			return nil, err
		}
		out = append(out, m)
	}
	return out, rows.Err()
}

// hubUsersPrincipal re-keys the people list on the principal
// (claude-fleet#3603): a database from before has hub_users keyed on
// github_id, and every row becomes principal_id gh:<github_id> -- the same
// string every other table already names that person by, so nothing else
// moves -- plus a github identity row. A database schema.sql created in the
// new shape only gets the identity rows (none: nobody has signed in yet).
func hubUsersPrincipal(d dialect, tx *sql.Tx) (map[string]int64, error) {
	done := map[string]int64{}
	cols, err := d.columns(tx, "hub_users")
	if err != nil {
		return nil, err
	}
	rekeyed := false
	for _, c := range cols {
		if c.name == "principal_id" {
			rekeyed = true
		}
	}
	if !rekeyed {
		if _, err := tx.Exec(d.ddl(`CREATE TABLE hub_users_v2 (
  principal_id  TEXT PRIMARY KEY,
  github_id     INTEGER,
  login         TEXT NOT NULL,
  role          TEXT NOT NULL,
  machine_login TEXT NOT NULL DEFAULT '',
  added_by      TEXT NOT NULL DEFAULT '',
  added_at      TEXT NOT NULL,
  last_seen     TEXT
)`)); err != nil {
			return nil, fmt.Errorf("create hub_users_v2: %w", err)
		}
		res, err := tx.Exec(`INSERT INTO hub_users_v2 (principal_id, github_id, login, role, machine_login, added_by, added_at, last_seen)
			SELECT 'gh:' || CAST(github_id AS TEXT), github_id, login, role, machine_login, added_by, added_at, last_seen FROM hub_users`)
		if err != nil {
			return nil, fmt.Errorf("copy hub_users: %w", err)
		}
		done["hub_users.rekeyed"], _ = res.RowsAffected()
		if _, err := tx.Exec(`DROP TABLE hub_users`); err != nil {
			return nil, fmt.Errorf("drop old hub_users: %w", err)
		}
		if _, err := tx.Exec(`ALTER TABLE hub_users_v2 RENAME TO hub_users`); err != nil {
			return nil, fmt.Errorf("rename hub_users_v2: %w", err)
		}
	}
	if _, err := tx.Exec(`CREATE UNIQUE INDEX IF NOT EXISTS idx_hub_users_github ON hub_users(github_id)`); err != nil {
		return nil, fmt.Errorf("index hub_users.github_id: %w", err)
	}
	res, err := tx.Exec(d.insertIgnore(`INSERT OR IGNORE INTO hub_identities (kind, subject, principal_id, verified_at, added_by)
		SELECT 'github', CAST(github_id AS TEXT), principal_id, COALESCE(last_seen, added_at), 'migration 2' FROM hub_users
		WHERE github_id IS NOT NULL`))
	if err != nil {
		return nil, fmt.Errorf("github identities: %w", err)
	}
	done["hub_identities.github"], _ = res.RowsAffected()
	return done, nil
}
