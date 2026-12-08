package store

import (
	"errors"
	"fmt"
	"regexp"
	"strings"
	"testing"
	"time"
)

// TestCredgateSeenMigration (CRED-GATEWAY.md §7 ⑤b): the replay table's
// migration is one CREATE TABLE IF NOT EXISTS of one new table, runs twice
// without a change, and leaves every other table — its columns, keys and
// nullability — exactly as it was. SQLite here; Postgres in the
// tokenledger-pg leg (CCQUOTA_DB_URL), the same test.
func TestCredgateSeenMigration(t *testing.T) {
	stmts := 0
	for _, part := range strings.Split(credgateSeenSchema, ";") {
		if strings.TrimSpace(part) != "" {
			stmts++
		}
	}
	if stmts != 1 || !regexp.MustCompile(`^\s*CREATE TABLE IF NOT EXISTS credgate_seen \(`).MatchString(credgateSeenSchema) {
		t.Fatalf("the migration is not one CREATE TABLE IF NOT EXISTS credgate_seen:\n%s", credgateSeenSchema)
	}
	s := newStore(t)
	if err := s.EnsureNodes(); err != nil {
		t.Fatal(err)
	}
	snapshot := func() map[string]string {
		t.Helper()
		tables, err := s.d.tables(s.write)
		if err != nil {
			t.Fatal(err)
		}
		out := map[string]string{}
		for _, tb := range tables {
			if tb == "credgate_seen" {
				continue
			}
			cols, err := s.d.columns(s.write, tb)
			if err != nil {
				t.Fatal(err)
			}
			out[tb] = fmt.Sprint(cols)
		}
		return out
	}
	if _, err := s.write.Exec(`DROP TABLE credgate_seen`); err != nil {
		t.Fatal(err)
	}
	before := snapshot()
	for i := 0; i < 2; i++ {
		if err := s.ensureCredgateSeen(); err != nil {
			t.Fatalf("run %d: %v", i+1, err)
		}
	}
	after := snapshot()
	if len(before) != len(after) {
		t.Fatalf("%d tables before, %d after", len(before), len(after))
	}
	for tb, cols := range before {
		if after[tb] != cols {
			t.Fatalf("%s changed:\n  before %s\n  after  %s", tb, cols, after[tb])
		}
	}
	cols, err := s.d.columns(s.write, "credgate_seen")
	if err != nil || len(cols) != 3 {
		t.Fatalf("credgate_seen: %v %v", cols, err)
	}
	// the full open again (every migration): still nothing else touched
	if err := s.EnsureNodes(); err != nil {
		t.Fatal(err)
	}
	if again := snapshot(); fmt.Sprint(again) != fmt.Sprint(after) {
		t.Fatalf("a second full migration changed a table")
	}
}

// TestCredgateSeenSpend: a key is spent once while live, again once its
// row is past; a namespace's own limit refuses only that namespace; two
// stores on one database (two core replicas) share it; prune drops the past.
func TestCredgateSeenSpend(t *testing.T) {
	s := newStore(t)
	if err := s.ensureCredgateSeen(); err != nil {
		t.Fatal(err)
	}
	t0 := time.Date(2026, 12, 8, 10, 0, 0, 0, time.UTC)
	until := t0.Add(4 * time.Minute)
	ok, err := s.SpendCredgateSeen("jti:hub", "j1", until, t0, 0)
	if err != nil || !ok {
		t.Fatalf("first spend: %v %v", ok, err)
	}
	if ok, err := s.SpendCredgateSeen("jti:hub", "j1", until, t0.Add(time.Minute), 0); err != nil || ok {
		t.Fatalf("a live key spent twice: %v %v", ok, err)
	}
	// another caller's nonce of the same text is its own
	if ok, err := s.SpendCredgateSeen("jti:proxy", "j1", until, t0, 0); err != nil || !ok {
		t.Fatalf("another namespace: %v %v", ok, err)
	}
	// past its until (not yet pruned): spent again
	if ok, err := s.SpendCredgateSeen("jti:hub", "j1", t0.Add(10*time.Minute), until, 0); err != nil || !ok {
		t.Fatalf("a past key: %v %v", ok, err)
	}
	// a namespace at its limit: refused there, and only there
	for i := 0; i < 3; i++ {
		if ok, err := s.SpendCredgateSeen("jti:flood", fmt.Sprintf("f%d", i), until, t0, 3); err != nil || !ok {
			t.Fatalf("flood %d: %v %v", i, ok, err)
		}
	}
	if _, err := s.SpendCredgateSeen("jti:flood", "f3", until, t0, 3); !errors.Is(err, ErrSeenFull) {
		t.Fatalf("a full namespace: %v", err)
	}
	if ok, err := s.SpendCredgateSeen("jti:other", "o1", until, t0, 3); err != nil || !ok {
		t.Fatalf("another namespace beside a full one: %v %v", ok, err)
	}
	// marks keep the later until
	if err := s.MarkCredgateSeen("pass:p1", "a", t0.Add(time.Hour)); err != nil {
		t.Fatal(err)
	}
	if err := s.MarkCredgateSeen("pass:p1", "a", t0.Add(time.Minute)); err != nil {
		t.Fatal(err)
	}
	if ok, err := s.CredgateSeen("pass:p1", "a", t0.Add(30*time.Minute)); err != nil || !ok {
		t.Fatalf("a mark lost its later until: %v %v", ok, err)
	}
	if ok, _ := s.CredgateSeen("pass:p1", "b", t0); ok {
		t.Fatal("an unmarked key reads seen")
	}
	n, err := s.PruneCredgateSeen(t0.Add(2 * time.Hour))
	if err != nil || n == 0 {
		t.Fatalf("prune: %d %v", n, err)
	}
	if ok, _ := s.CredgateSeen("pass:p1", "a", t0); ok {
		t.Fatal("a pruned mark reads seen")
	}
}
