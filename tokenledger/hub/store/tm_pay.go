package store

import (
	"database/sql"
	"errors"
	"time"
)

// Tokenman's 收银: orders paid through WeChat Pay (tm_pay_orders) and the
// token grants they buy (tm_token_grants), drawn down by tm_usage_cursor — the
// last pool_usage row already counted against a person's grants. Usage before
// a person's first grant is never charged: the cursor starts at the table's
// newest row when the first grant is written.

const tmPaySchema = `
CREATE TABLE IF NOT EXISTS tm_pay_orders (
  id          TEXT PRIMARY KEY,
  person      TEXT NOT NULL,
  product     TEXT NOT NULL,
  amount_fen  INTEGER NOT NULL,
  status      TEXT NOT NULL,
  code_url    TEXT NOT NULL DEFAULT '',
  wx_txn      TEXT NOT NULL DEFAULT '',
  trade_state TEXT NOT NULL DEFAULT '',
  created_at  INTEGER NOT NULL,
  expires_at  INTEGER NOT NULL,
  paid_at     INTEGER NOT NULL DEFAULT 0,
  closed_at   INTEGER NOT NULL DEFAULT 0,
  queried_at  INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX IF NOT EXISTS tm_pay_orders_person ON tm_pay_orders(person, created_at);
CREATE INDEX IF NOT EXISTS tm_pay_orders_status ON tm_pay_orders(status, created_at);
CREATE TABLE IF NOT EXISTS tm_token_grants (
  id         TEXT PRIMARY KEY,
  person     TEXT NOT NULL,
  order_id   TEXT NOT NULL DEFAULT '',
  kind       TEXT NOT NULL,
  tokens     INTEGER NOT NULL,
  used       INTEGER NOT NULL DEFAULT 0,
  starts_at  INTEGER NOT NULL,
  expires_at INTEGER NOT NULL,
  created_at INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS tm_token_grants_person ON tm_token_grants(person, expires_at);
CREATE TABLE IF NOT EXISTS tm_usage_cursor (
  person  TEXT PRIMARY KEY,
  last_id INTEGER NOT NULL,
  last_at INTEGER NOT NULL
);
`

func (s *Store) ensureTmPay() error {
	_, err := s.write.Exec(s.d.ddl(tmPaySchema))
	return err
}

// Order states.
const (
	TmOrderCreated = "created"
	TmOrderPaid    = "paid"
	TmOrderClosed  = "closed"
)

// Grant kinds.
const (
	TmGrantPlan  = "plan"
	TmGrantAddon = "addon"
	TmGrantAdmin = "admin" // given by an admin, no order
)

// TmOrder is one row of tm_pay_orders.
type TmOrder struct {
	ID, Person, Product, Status, CodeURL, WxTxn, TradeState string
	AmountFen                                               int64
	Created, Expires, PaidAt, ClosedAt, QueriedAt           time.Time
}

// TmGrant is one row of tm_token_grants.
type TmGrant struct {
	ID, Person, OrderID, Kind string
	Tokens, Used              int64
	Starts, Expires, Created  time.Time
}

const tmOrderCols = `id, person, product, amount_fen, status, code_url, wx_txn, trade_state, created_at, expires_at, paid_at, closed_at, queried_at`

func scanTmOrder(row interface{ Scan(...any) error }) (*TmOrder, error) {
	var o TmOrder
	var c, e, p, cl, q int64
	if err := row.Scan(&o.ID, &o.Person, &o.Product, &o.AmountFen, &o.Status, &o.CodeURL, &o.WxTxn, &o.TradeState,
		&c, &e, &p, &cl, &q); err != nil {
		return nil, err
	}
	o.Created, o.Expires, o.PaidAt, o.ClosedAt, o.QueriedAt = unixOrZero(c), unixOrZero(e), unixOrZero(p), unixOrZero(cl), unixOrZero(q)
	return &o, nil
}

// AddTmOrder writes a new order.
func (s *Store) AddTmOrder(o TmOrder) error {
	_, err := s.write.Exec(`INSERT INTO tm_pay_orders (`+tmOrderCols+`) VALUES (?, ?, ?, ?, ?, ?, '', '', ?, ?, 0, 0, 0)`,
		o.ID, o.Person, o.Product, o.AmountFen, o.Status, o.CodeURL, o.Created.Unix(), o.Expires.Unix())
	return err
}

// SetTmOrderCode records WeChat's code_url for an order.
func (s *Store) SetTmOrderCode(id, codeURL string) error {
	_, err := s.write.Exec(`UPDATE tm_pay_orders SET code_url = ? WHERE id = ?`, codeURL, id)
	return err
}

// TouchTmOrder records that WeChat was asked about an order at t.
func (s *Store) TouchTmOrder(id string, t time.Time) error {
	_, err := s.write.Exec(`UPDATE tm_pay_orders SET queried_at = ? WHERE id = ?`, t.Unix(), id)
	return err
}

// CloseTmOrder marks a still-open order closed (tradeState: WeChat's word, or ours).
func (s *Store) CloseTmOrder(id, tradeState string, t time.Time) error {
	_, err := s.write.Exec(`UPDATE tm_pay_orders SET status = ?, trade_state = ?, closed_at = ? WHERE id = ? AND status = ?`,
		TmOrderClosed, tradeState, t.Unix(), id, TmOrderCreated)
	return err
}

// TmOrder is one order; nil when there is none.
func (s *Store) TmOrder(id string) (*TmOrder, error) {
	o, err := scanTmOrder(s.write.QueryRow(`SELECT `+tmOrderCols+` FROM tm_pay_orders WHERE id = ?`, id))
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	return o, err
}

// TmOrders lists orders newest first: one person's, or everyone's (person "").
func (s *Store) TmOrders(person string, limit int) ([]TmOrder, error) {
	q, args := `SELECT `+tmOrderCols+` FROM tm_pay_orders`, []any{}
	if person != "" {
		q += ` WHERE person = ?`
		args = append(args, person)
	}
	rows, err := s.write.Query(q+` ORDER BY created_at DESC, id DESC LIMIT ?`, append(args, limit)...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []TmOrder
	for rows.Next() {
		o, err := scanTmOrder(rows)
		if err != nil {
			return nil, err
		}
		out = append(out, *o)
	}
	return out, rows.Err()
}

// StaleTmOrders are open orders created before cut, oldest first.
func (s *Store) StaleTmOrders(cut time.Time, limit int) ([]TmOrder, error) {
	rows, err := s.write.Query(`SELECT `+tmOrderCols+` FROM tm_pay_orders WHERE status = ? AND created_at < ?
		ORDER BY created_at LIMIT ?`, TmOrderCreated, cut.Unix(), limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []TmOrder
	for rows.Next() {
		o, err := scanTmOrder(rows)
		if err != nil {
			return nil, err
		}
		out = append(out, *o)
	}
	return out, rows.Err()
}

// TmPlanEnd is when person's plan grants end (zero: none ever).
func (s *Store) TmPlanEnd(person string) (time.Time, error) {
	var end sql.NullInt64
	err := s.write.QueryRow(`SELECT MAX(expires_at) FROM tm_token_grants WHERE person = ? AND kind = ?`, person, TmGrantPlan).Scan(&end)
	if err != nil || !end.Valid {
		return time.Time{}, err
	}
	return time.Unix(end.Int64, 0), nil
}

// TmPaid is one paid order's grants, as PayTmOrder writes them.
type TmPaid struct {
	// PlanEnd > zero: every plan grant still running moves its end there.
	PlanEnd time.Time
	Grants  []TmGrant
}

// PayTmOrder marks an order paid and writes its grants in one transaction —
// once: false when it was paid already (or is unknown). compute is handed the
// person's current plan end (read inside the transaction) and returns what to
// grant. A closed order is paid too: WeChat took the money after we gave up.
func (s *Store) PayTmOrder(id, wxTxn, tradeState string, at time.Time, compute func(o TmOrder, planEnd time.Time) TmPaid) (bool, error) {
	tx, err := s.write.Begin()
	if err != nil {
		return false, err
	}
	defer tx.Rollback()
	res, err := tx.Exec(`UPDATE tm_pay_orders SET status = ?, wx_txn = ?, trade_state = ?, paid_at = ?
		WHERE id = ? AND status IN (?, ?)`, TmOrderPaid, wxTxn, tradeState, at.Unix(), id, TmOrderCreated, TmOrderClosed)
	if err != nil {
		return false, err
	}
	if n, _ := res.RowsAffected(); n != 1 {
		return false, nil
	}
	o, err := scanTmOrder(tx.QueryRow(`SELECT `+tmOrderCols+` FROM tm_pay_orders WHERE id = ?`, id))
	if err != nil {
		return false, err
	}
	var end sql.NullInt64
	if err := tx.QueryRow(`SELECT MAX(expires_at) FROM tm_token_grants WHERE person = ? AND kind = ?`, o.Person, TmGrantPlan).Scan(&end); err != nil {
		return false, err
	}
	var planEnd time.Time
	if end.Valid {
		planEnd = time.Unix(end.Int64, 0)
	}
	paid := compute(*o, planEnd)
	if err := writeTmGrants(tx, o.Person, paid, at); err != nil {
		return false, err
	}
	return true, tx.Commit()
}

// AddTmGrants writes grants with no order (an admin's), the cursor alike.
func (s *Store) AddTmGrants(person string, paid TmPaid, at time.Time) error {
	tx, err := s.write.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if err := writeTmGrants(tx, person, paid, at); err != nil {
		return err
	}
	return tx.Commit()
}

func writeTmGrants(tx *sql.Tx, person string, paid TmPaid, at time.Time) error {
	if !paid.PlanEnd.IsZero() {
		if _, err := tx.Exec(`UPDATE tm_token_grants SET expires_at = ? WHERE person = ? AND kind = ? AND expires_at > ?`,
			paid.PlanEnd.Unix(), person, TmGrantPlan, at.Unix()); err != nil {
			return err
		}
	}
	for _, g := range paid.Grants {
		if _, err := tx.Exec(`INSERT INTO tm_token_grants (id, person, order_id, kind, tokens, used, starts_at, expires_at, created_at)
			VALUES (?, ?, ?, ?, ?, 0, ?, ?, ?)`, g.ID, person, g.OrderID, g.Kind, g.Tokens, g.Starts.Unix(), g.Expires.Unix(), at.Unix()); err != nil {
			return err
		}
	}
	// the first grant starts the count: nothing before it is charged
	var last int64
	if err := tx.QueryRow(`SELECT COALESCE(MAX(id), 0) FROM pool_usage`).Scan(&last); err != nil {
		return err
	}
	var have int
	if err := tx.QueryRow(`SELECT COUNT(*) FROM tm_usage_cursor WHERE person = ?`, person).Scan(&have); err != nil {
		return err
	}
	if have == 0 {
		if _, err := tx.Exec(`INSERT INTO tm_usage_cursor (person, last_id, last_at) VALUES (?, ?, ?)`, person, last, at.Unix()); err != nil {
			return err
		}
	}
	return nil
}

// TmGrants lists person's grants, soonest end first.
func (s *Store) TmGrants(person string) ([]TmGrant, error) {
	rows, err := s.write.Query(`SELECT id, person, order_id, kind, tokens, used, starts_at, expires_at, created_at
		FROM tm_token_grants WHERE person = ? ORDER BY expires_at, starts_at, id`, person)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []TmGrant
	for rows.Next() {
		var g TmGrant
		var st, ex, cr int64
		if err := rows.Scan(&g.ID, &g.Person, &g.OrderID, &g.Kind, &g.Tokens, &g.Used, &st, &ex, &cr); err != nil {
			return nil, err
		}
		g.Starts, g.Expires, g.Created = time.Unix(st, 0), time.Unix(ex, 0), time.Unix(cr, 0)
		out = append(out, g)
	}
	return out, rows.Err()
}

// TmCustomer says whether person has ever had a grant.
func (s *Store) TmCustomer(person string) (bool, error) {
	var n int
	err := s.write.QueryRow(`SELECT COUNT(*) FROM tm_usage_cursor WHERE person = ?`, person).Scan(&n)
	return n > 0, err
}

// TmCustomers lists every person with a grant.
func (s *Store) TmCustomers() ([]string, error) {
	rows, err := s.write.Query(`SELECT person FROM tm_usage_cursor ORDER BY person`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []string
	for rows.Next() {
		var p string
		if err := rows.Scan(&p); err != nil {
			return nil, err
		}
		out = append(out, p)
	}
	return out, rows.Err()
}

// tmLateRows is how far behind the cursor a usage row's own time may be and
// still be counted: a node reports its usage in batches.
const tmLateRows = int64(3600)

// TmPendingTokens is person's tokens not yet drawn from their grants.
func (s *Store) TmPendingTokens(person string) (int64, error) {
	var last, lastAt int64
	err := s.write.QueryRow(`SELECT last_id, last_at FROM tm_usage_cursor WHERE person = ?`, person).Scan(&last, &lastAt)
	if errors.Is(err, sql.ErrNoRows) {
		return 0, nil
	}
	if err != nil {
		return 0, err
	}
	var n int64
	err = s.write.QueryRow(`SELECT COALESCE(SUM(tokens_in + cache_write + tokens_out), 0) FROM pool_usage
		WHERE principal = ? AND at_unix >= ? AND id > ?`, person, lastAt-tmLateRows, last).Scan(&n)
	return n, err
}

// DrainTmUsage draws person's new usage from their grants running at now,
// soonest end first, and moves the cursor past it; what no grant holds is
// dropped (they are refused by then). It returns the tokens drawn.
func (s *Store) DrainTmUsage(person string, now time.Time) (int64, error) {
	tx, err := s.write.Begin()
	if err != nil {
		return 0, err
	}
	defer tx.Rollback()
	var last, lastAt int64
	if err := tx.QueryRow(`SELECT last_id, last_at FROM tm_usage_cursor WHERE person = ?`, person).Scan(&last, &lastAt); err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return 0, nil
		}
		return 0, err
	}
	var n, maxID, maxAt sql.NullInt64
	if err := tx.QueryRow(`SELECT SUM(tokens_in + cache_write + tokens_out), MAX(id), MAX(at_unix) FROM pool_usage
		WHERE principal = ? AND at_unix >= ? AND id > ?`, person, lastAt-tmLateRows, last).Scan(&n, &maxID, &maxAt); err != nil {
		return 0, err
	}
	if !maxID.Valid {
		return 0, nil
	}
	left := n.Int64
	rows, err := tx.Query(`SELECT id, tokens - used FROM tm_token_grants WHERE person = ? AND starts_at <= ? AND expires_at > ? AND used < tokens
		ORDER BY expires_at, starts_at, id`, person, now.Unix(), now.Unix())
	if err != nil {
		return 0, err
	}
	type take struct {
		id string
		n  int64
	}
	var takes []take
	for rows.Next() && left > 0 {
		var id string
		var room int64
		if err := rows.Scan(&id, &room); err != nil {
			rows.Close()
			return 0, err
		}
		t := min(room, left)
		takes = append(takes, take{id, t})
		left -= t
	}
	rows.Close()
	for _, t := range takes {
		if _, err := tx.Exec(`UPDATE tm_token_grants SET used = used + ? WHERE id = ?`, t.n, t.id); err != nil {
			return 0, err
		}
	}
	at := max(lastAt, maxAt.Int64)
	if _, err := tx.Exec(`UPDATE tm_usage_cursor SET last_id = ?, last_at = ? WHERE person = ?`, maxID.Int64, at, person); err != nil {
		return 0, err
	}
	return n.Int64, tx.Commit()
}
