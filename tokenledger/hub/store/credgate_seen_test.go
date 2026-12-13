package store

import (
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

// TestCredgateSeenMigration (CRED-GATEWAY.md §7 ⑤b): the replay table's
// migration is one CREATE TABLE IF NOT EXISTS of one new table and one
// CREATE INDEX IF NOT EXISTS on it, runs twice
// without a change, and leaves every other table — its columns, keys and
// nullability — exactly as it was. SQLite here; Postgres in the
// tokenledger-pg leg (CCQUOTA_DB_URL), the same test.
func TestCredgateSeenMigration(t *testing.T) {
	var stmts []string
	for _, part := range strings.Split(credgateSeenSchema, ";") {
		if strings.TrimSpace(part) != "" {
			stmts = append(stmts, part)
		}
	}
	if len(stmts) != 2 || !regexp.MustCompile(`^\s*CREATE TABLE IF NOT EXISTS credgate_seen \(`).MatchString(stmts[0]) ||
		!regexp.MustCompile(`^\s*CREATE INDEX IF NOT EXISTS credgate_seen_\w+ ON credgate_seen `).MatchString(stmts[1]) {
		t.Fatalf("the migration is not one CREATE TABLE IF NOT EXISTS credgate_seen and one index on it:\n%s", credgateSeenSchema)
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
// row is past; namespaces are apart; the live rows are counted per
// namespace; marks keep the later until; prune drops the past and says how
// many went from each namespace.
func TestCredgateSeenSpend(t *testing.T) {
	s := newStore(t)
	if err := s.ensureCredgateSeen(); err != nil {
		t.Fatal(err)
	}
	t0 := time.Date(2026, 12, 8, 10, 0, 0, 0, time.UTC)
	until := t0.Add(4 * time.Minute)
	ok, err := s.SpendCredgateSeen("jti:hub", "j1", until, t0)
	if err != nil || !ok {
		t.Fatalf("first spend: %v %v", ok, err)
	}
	if ok, err := s.SpendCredgateSeen("jti:hub", "j1", until, t0.Add(time.Minute)); err != nil || ok {
		t.Fatalf("a live key spent twice: %v %v", ok, err)
	}
	// another caller's nonce of the same text is its own
	if ok, err := s.SpendCredgateSeen("jti:proxy", "j1", until, t0); err != nil || !ok {
		t.Fatalf("another namespace: %v %v", ok, err)
	}
	// past its until (not yet pruned): spent again
	if ok, err := s.SpendCredgateSeen("jti:hub", "j1", t0.Add(10*time.Minute), until); err != nil || !ok {
		t.Fatalf("a past key: %v %v", ok, err)
	}
	for i := 0; i < 3; i++ {
		if ok, err := s.SpendCredgateSeen("jti:a_b", fmt.Sprintf("f%d", i), until, t0); err != nil || !ok {
			t.Fatalf("spend %d: %v %v", i, ok, err)
		}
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
	// the live rows per namespace (a "_" in the prefix is a letter, not a wildcard)
	counts, err := s.CredgateSeenCounts("jti:", t0.Add(time.Minute))
	if err != nil || fmt.Sprint(counts) != "map[jti:a_b:3 jti:hub:1 jti:proxy:1]" {
		t.Fatalf("counts: %v %v", counts, err)
	}
	if c, err := s.CredgateSeenCounts("jti:a_", t0); err != nil || fmt.Sprint(c) != "map[jti:a_b:3]" {
		t.Fatalf("counts under jti:a_: %v %v", c, err)
	}
	gone, err := s.PruneCredgateSeen(t0.Add(2 * time.Hour))
	if err != nil || fmt.Sprint(gone) != "map[jti:a_b:3 jti:hub:1 jti:proxy:1 pass:p1:1]" {
		t.Fatalf("prune: %v %v", gone, err)
	}
	if ok, _ := s.CredgateSeen("pass:p1", "a", t0); ok {
		t.Fatal("a pruned mark reads seen")
	}
}

// TestCredgateSeenNUL: a namespace or key with a NUL byte is refused on
// write, on both databases and with the same words — Postgres cannot hold it
// in TEXT (SQLSTATE 08P01), so SQLite refuses it too and its tests see what
// Postgres would do. A read of such a key answers «not seen» on Postgres
// without asking (no row can be there); SQLite still reads a row written
// before the refusal (the usage marks' first, NUL-joined spelling).
func TestCredgateSeenNUL(t *testing.T) {
	s := newStore(t)
	if err := s.ensureCredgateSeen(); err != nil {
		t.Fatal(err)
	}
	t0 := time.Date(2026, 12, 13, 12, 0, 0, 0, time.UTC)
	until := t0.Add(time.Hour)
	for _, kv := range [][2]string{{"pass:p1", "acct\x00codex\x00gh:1\x00a"}, {"pass:\x00", "k"}} {
		if err := s.MarkCredgateSeen(kv[0], kv[1], until); err == nil || !strings.Contains(err.Error(), "NUL") {
			t.Errorf("mark %q/%q: %v; want refused for its NUL", kv[0], kv[1], err)
		}
		if _, err := s.SpendCredgateSeen(kv[0], kv[1], until, t0); err == nil || !strings.Contains(err.Error(), "NUL") {
			t.Errorf("spend %q/%q: %v; want refused for its NUL", kv[0], kv[1], err)
		}
	}
	legacy := "acct\x00codex\x00gh:1\x00a"
	if !s.d.pg() {
		if _, err := s.write.Exec(`INSERT INTO credgate_seen (ns, k, until) VALUES (?, ?, ?)`, "pass:p1", legacy, cgTime(until)); err != nil {
			t.Fatal(err)
		}
	}
	ok, err := s.CredgateSeen("pass:p1", legacy, t0)
	if err != nil || ok != !s.d.pg() {
		t.Fatalf("read a NUL key on %s: %v %v; want %v, no error", s.d, ok, err, !s.d.pg())
	}
	if err := s.MarkCredgateSeen("pass:p1", "acct:codex:gh%3A1:a", until); err != nil {
		t.Fatal(err)
	}
	if ok, err := s.CredgateSeen("pass:p1", "acct:codex:gh%3A1:a", t0); err != nil || !ok {
		t.Fatalf("an escaped key: %v %v", ok, err)
	}
}

// TestCredgateSeenConcurrentSpend: one key spent at once from many
// goroutines — on one store, and on two stores each with its own connections
// to one database (two core replicas) — is fresh exactly once.
func TestCredgateSeenConcurrentSpend(t *testing.T) {
	path := filepath.Join(t.TempDir(), "test.db")
	if os.Getenv(envDBURL) == "" {
		files, err := sqliteTemplate("base", nil)
		if err != nil {
			t.Fatal(err)
		}
		for suffix, raw := range files {
			if err := os.WriteFile(path+suffix, raw, 0o600); err != nil {
				t.Fatal(err)
			}
		}
	} else if _, err := PGTemplate(path, "base", nil); err != nil {
		t.Fatal(err)
	}
	a := openTestPath(t, path)
	if err := a.ensureCredgateSeen(); err != nil {
		t.Fatal(err)
	}
	b := openTestPath(t, path)
	if a.write == b.write {
		t.Fatal("the two stores share their connections")
	}
	t0 := time.Date(2026, 12, 8, 10, 0, 0, 0, time.UTC)
	for round, key := range []string{"same-store", "two-stores"} {
		var wins atomic.Int32
		var wg sync.WaitGroup
		for i := 0; i < 16; i++ {
			st := a
			if round == 1 && i%2 == 1 {
				st = b
			}
			wg.Add(1)
			go func() {
				defer wg.Done()
				ok, err := st.SpendCredgateSeen("jti:hub", key, t0.Add(time.Hour), t0)
				if err != nil {
					t.Error(err)
				}
				if ok {
					wins.Add(1)
				}
			}()
		}
		wg.Wait()
		if wins.Load() != 1 {
			t.Fatalf("%s: %d spends of one key won, want 1", key, wins.Load())
		}
	}
	// spent on one replica: refused on the other
	if ok, err := a.SpendCredgateSeen("jti:hub", "replica", t0.Add(time.Hour), t0); err != nil || !ok {
		t.Fatalf("on A: %v %v", ok, err)
	}
	if ok, err := b.SpendCredgateSeen("jti:hub", "replica", t0.Add(time.Hour), t0); err != nil || ok {
		t.Fatalf("the same key on B: %v %v; want spent", ok, err)
	}
}
