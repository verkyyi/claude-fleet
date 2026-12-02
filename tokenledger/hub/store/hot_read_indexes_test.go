package store

import (
	"fmt"
	"strings"
	"testing"
	"time"
)

// explainPlan is the query plan of q on either engine, one line a step.
func explainPlan(t *testing.T, s *Store, q string, args ...any) string {
	t.Helper()
	prefix := "EXPLAIN QUERY PLAN "
	if s.d == postgresDialect {
		prefix = "EXPLAIN "
	}
	rows, err := s.read.Query(prefix+q, args...)
	if err != nil {
		t.Fatal(err)
	}
	defer rows.Close()
	var plan strings.Builder
	for rows.Next() {
		var line string
		if s.d == postgresDialect {
			err = rows.Scan(&line)
		} else {
			var a, b, c int
			err = rows.Scan(&a, &b, &c, &line)
		}
		if err != nil {
			t.Fatal(err)
		}
		plan.WriteString(line + "\n")
	}
	if err := rows.Err(); err != nil {
		t.Fatal(err)
	}
	return plan.String()
}

// The two "newest matching reading" lookups on limit_snapshots ride an index
// that starts at the match, instead of walking the account's whole history
// newest first (claude-fleet#5749): the hub's own reading among thousands of
// node readings, and the newest reading that carries a seven-day reset.
func TestLimitSnapshotLookupsAreIndexed(t *testing.T) {
	s := newStore(t)
	base := time.Date(2026, 11, 1, 0, 0, 0, 0, time.UTC)
	reset := base.Add(7 * 24 * time.Hour)
	tx, err := s.write.Begin()
	if err != nil {
		t.Fatal(err)
	}
	ins := func(acct, ep string, at time.Time, reset *time.Time) {
		var r any
		if reset != nil {
			r = fmtTime(*reset)
		}
		if _, err := tx.Exec(`INSERT INTO limit_snapshots (account_uuid, endpoint_id, observed_at, seven_day_resets_at) VALUES (?, ?, ?, ?)`,
			acct, ep, fmtTime(at), r); err != nil {
			t.Fatal(err)
		}
	}
	ins("acct-a", "hub", base, &reset) // the hub's one old reading, with a reset
	for i := 1; i <= 3000; i++ {        // then node readings without one
		ins("acct-a", "node", base.Add(time.Duration(i)*time.Minute), nil)
	}
	for a := 0; a < 20; a++ {
		for i := 0; i < 50; i++ {
			ins(fmt.Sprintf("acct-%02d", a), "node", base.Add(time.Duration(i)*time.Minute), &reset)
		}
	}
	if err := tx.Commit(); err != nil {
		t.Fatal(err)
	}
	if _, err := s.write.Exec(`ANALYZE limit_snapshots`); err != nil {
		t.Fatal(err)
	}

	// the answers are what they were
	hub, err := s.LatestLimitsFrom("acct-a", "hub")
	if err != nil || hub == nil || !hub.ObservedAt.Equal(base) {
		t.Fatalf("hub reading: %+v %v", hub, err)
	}
	any, err := s.LatestLimits("acct-a")
	if err != nil || any == nil || !any.ObservedAt.Equal(base.Add(3000*time.Minute)) {
		t.Fatalf("newest reading: %+v %v", any, err)
	}

	plan := explainPlan(t, s, `SELECT observed_at FROM limit_snapshots WHERE account_uuid = ? AND endpoint_id = ? ORDER BY observed_at DESC LIMIT 1`, "acct-a", "hub")
	t.Log(plan)
	if !strings.Contains(plan, "idx_snapshots_account_endpoint_time") {
		t.Fatalf("one endpoint's newest reading is not looked up by (account, endpoint):\n%s", plan)
	}
	plan = explainPlan(t, s, `SELECT seven_day_resets_at FROM limit_snapshots l WHERE l.account_uuid = ? AND l.seven_day_resets_at IS NOT NULL ORDER BY l.observed_at DESC LIMIT 1`, "acct-a")
	t.Log(plan)
	if !strings.Contains(plan, "idx_snapshots_account_reset_time") {
		t.Fatalf("the newest reading with a reset is not looked up by its own index:\n%s", plan)
	}
}

// A person's budget sums are answered from pool_usage_principal_at_sums alone
// (claude-fleet#5749): no table row is fetched for them.
func TestPoolUsageBudgetSumsAreIndexOnly(t *testing.T) {
	s := newStoreFrom(t, "fleet", (*Store).EnsureNodes)
	now := time.Now().UTC()
	tx, err := s.write.Begin()
	if err != nil {
		t.Fatal(err)
	}
	for p := 0; p < 30; p++ {
		for i := 0; i < 200; i++ {
			if _, err := tx.Exec(`INSERT INTO pool_usage (principal, provider, model, tokens_in, tokens_out, at_unix) VALUES (?, 'claude', 'opus', 10, 5, ?)`,
				fmt.Sprintf("gh:%d", p), now.Add(-time.Duration(i)*time.Hour).Unix()); err != nil {
				t.Fatal(err)
			}
		}
	}
	if err := tx.Commit(); err != nil {
		t.Fatal(err)
	}
	analyze := `ANALYZE pool_usage`
	if s.d == postgresDialect {
		analyze = `VACUUM ANALYZE pool_usage` // the visibility map an index-only scan reads
	}
	if _, err := s.write.Exec(analyze); err != nil {
		t.Fatal(err)
	}
	since := now.Add(-7 * 24 * time.Hour)
	rows, err := s.PersonUsageSince("gh:3", since)
	if err != nil || len(rows) == 0 {
		t.Fatalf("PersonUsageSince: %v %v", rows, err)
	}
	var tok int64
	for _, r := range rows {
		tok += r.Tokens
	}
	if want := int64(15 * 169); tok != want { // hours 0..168 are in the week
		t.Fatalf("tokens %d, want %d", tok, want)
	}
	w := int64(PersonUsageBucket / time.Second)
	for _, q := range []string{
		fmt.Sprintf(`SELECT principal, at_unix / %d, SUM(tokens_in + cache_write + tokens_out), SUM(requests)
			FROM pool_usage WHERE at_unix >= ? AND principal = ? GROUP BY principal, at_unix / %d`, w, w),
		`SELECT provider, model, SUM(tokens_in), SUM(cache_write), SUM(cache_read), SUM(tokens_out)
			FROM pool_usage WHERE principal = ? AND at_unix >= ? GROUP BY provider, model`,
	} {
		args := []any{since.Unix(), "gh:3"}
		if strings.HasPrefix(strings.TrimSpace(q), "SELECT provider") {
			args = []any{"gh:3", since.Unix()}
		}
		plan := explainPlan(t, s, q, args...)
		t.Log(plan)
		if s.d == postgresDialect {
			if !strings.Contains(plan, "Index Only Scan using pool_usage_principal_at_sums") {
				t.Fatalf("budget sum reads table rows:\n%s", plan)
			}
		} else if !strings.Contains(plan, "COVERING INDEX pool_usage_principal_at_sums") {
			t.Fatalf("budget sum reads table rows:\n%s", plan)
		}
	}
}
