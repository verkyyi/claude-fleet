package store

import (
	"bytes"
	"context"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/shared/model"
)

// credMoveRig is a hub's database with one row of every kind the move
// carries, and an empty target beside it — both opened as `ccquota credgate
// migrate` opens them.
func credMoveRig(t *testing.T) (hubPath, corePath string, hub *Store) {
	t.Helper()
	dir := t.TempDir()
	hubPath, corePath = filepath.Join(dir, "hub.db"), filepath.Join(dir, "core.db")
	hub = openTestPath(t, hubPath)
	if err := hub.EnsureNodes(); err != nil {
		t.Fatal(err)
	}
	now := time.Now().UTC().Truncate(time.Second)
	must := func(err error) {
		t.Helper()
		if err != nil {
			t.Fatal(err)
		}
	}
	if _, err := hub.InstallVaultKey(VaultKey{KMSKeyID: "alias/vault", Wrapped: "wrapped-1", CreatedAt: now}, nil); err != nil {
		t.Fatal(err)
	}
	must(hub.PutCredential(PoolPrincipal, "claude", "a1", []byte{1, 2, 3, 0, 255}, "oauth", nil, now))
	must(hub.PutCredential("gh:7", "codex", "own", []byte("sealed"), "oauth", nil, now))
	for _, id := range []string{"p1", "p2"} {
		must(hub.AddSessionCred(SessionCred{ID: id, PrincipalID: "gh:7", WorkerID: "w-" + id, Machine: "m1", EndpointID: "e1",
			Providers: []string{"claude"}, IssuedAt: now, ExpiresAt: now.Add(time.Hour)}))
	}
	must(hub.Revoke("m2", "", "lost", now))
	for i := 0; i < 3; i++ {
		must(hub.AddPoolUsage(PoolUsage{Principal: "gh:7", WorkerID: "w-p1", Account: "a1", Provider: "claude", Model: "m",
			In: int64(10 + i), Requests: 1, At: now}))
	}
	if _, err := hub.SetSessionBind(SessionBind{WorkerID: "w-p1", Provider: "claude", Owner: PoolPrincipal, Account: "a1"}, now); err != nil {
		t.Fatal(err)
	}
	must(hub.AddCredAudit(CredAudit{At: now, Action: "lease", PrincipalID: PoolPrincipal, Provider: "claude", Account: "a1", EndpointID: "e1"}))
	must(hub.AddCredAudit(CredAudit{At: now, Action: "lease", PrincipalID: PoolPrincipal, Provider: "claude", Account: "a1", EndpointID: "e1"}))
	must(hub.SaveCredentialQuotaRead("cred-a1", now, ""))
	must(hub.InsertQuota(model.QuotaSnapshot{AccountUUID: "cred-a1", Source: "codex", ProfileID: "hub", EndpointID: "hub",
		ObservedAt: now}))
	must(hub.InsertQuota(model.QuotaSnapshot{AccountUUID: "someone-else", Source: "codex", ProfileID: "c", EndpointID: "x",
		ObservedAt: now}))
	return hubPath, corePath, hub
}

func credMoveRun(t *testing.T, from, to string, o CredMoveOptions) (*CredMoveReport, string) {
	t.Helper()
	src, err := OpenMoveEnd(from, true)
	if err != nil {
		t.Fatal(err)
	}
	defer src.Close()
	dst, err := OpenMoveEnd(to, false)
	if err != nil {
		t.Fatal(err)
	}
	defer dst.Close()
	var out bytes.Buffer
	o.Out = &out
	rep, err := CredMove(context.Background(), src, dst, o)
	if err != nil {
		t.Fatalf("move: %v\n%s", err, out.String())
	}
	return rep, out.String()
}

func credMoveTable(t *testing.T, rep *CredMoveReport, table string) CredMoveTable {
	t.Helper()
	for _, x := range rep.Tables {
		if x.Table == table {
			return x
		}
	}
	t.Fatalf("no %s in the report", table)
	return CredMoveTable{}
}

func countRows(t *testing.T, st *Store, q string, args ...any) int {
	t.Helper()
	var n int
	if err := st.write.QueryRow(q, args...).Scan(&n); err != nil {
		t.Fatal(err)
	}
	return n
}

// TestCredMoveDryRunThenMove: a dry run says what would move and writes
// nothing; the move copies every table, checks itself, and a second run
// copies nothing (idempotent).
func TestCredMoveDryRunThenMove(t *testing.T) {
	hubPath, corePath, _ := credMoveRig(t)
	rep, out := credMoveRun(t, hubPath, corePath, CredMoveOptions{DryRun: true})
	if !rep.OK() {
		t.Fatalf("dry run failed: %v\n%s", rep.Failed, out)
	}
	if x := credMoveTable(t, rep, "fleet_credentials"); x.Insert != 2 || x.Checked {
		t.Fatalf("dry run fleet_credentials: %+v", x)
	}
	if x := credMoveTable(t, rep, "pool_usage"); x.Insert != 3 {
		t.Fatalf("dry run pool_usage: %+v", x)
	}
	core, err := OpenMoveEnd(corePath, false)
	if err != nil {
		t.Fatal(err)
	}
	if n := countRows(t, core, `SELECT COUNT(*) FROM fleet_credentials`); n != 0 {
		t.Fatalf("a dry run wrote %d sources", n)
	}
	core.Close()

	rep, out = credMoveRun(t, hubPath, corePath, CredMoveOptions{})
	if !rep.OK() {
		t.Fatalf("move failed: %v\n%s", rep.Failed, out)
	}
	want := map[string]int64{"fleet_cred_key": 1, "fleet_credentials": 2, "fleet_session_creds": 2, "fleet_cred_revocations": 1,
		"pool_usage": 3, "fleet_session_binds": 1, "fleet_cred_audit": 2, "fleet_credential_quota": 1, "quota_snapshots": 1}
	for table, n := range want {
		x := credMoveTable(t, rep, table)
		if x.Insert != n || !x.Checked || x.After != n || x.Residual != 0 || x.SampleBad != 0 {
			t.Fatalf("%s: %+v\n%s", table, x, out)
		}
	}
	if !strings.Contains(out, "check: target rows 2") {
		t.Fatalf("no check line:\n%s", out)
	}
	core, err = OpenMoveEnd(corePath, false)
	if err != nil {
		t.Fatal(err)
	}
	c, err := core.Credential(PoolPrincipal, "claude", "a1")
	if err != nil || !bytes.Equal(c.SecretSealed, []byte{1, 2, 3, 0, 255}) {
		t.Fatalf("the ciphertext did not move as it is: %+v %v", c, err)
	}
	if k, err := core.VaultKey(); err != nil || k.Wrapped != "wrapped-1" {
		t.Fatalf("the data key: %+v %v", k, err)
	}
	if after, _ := core.PoolUsageAfter(0, 10); len(after) != 3 || after[0].ID != 1 {
		t.Fatalf("the ledger did not keep its ids: %+v", after)
	}
	core.Close()

	rep, out = credMoveRun(t, hubPath, corePath, CredMoveOptions{})
	for _, x := range rep.Tables {
		if x.Insert+x.Update+x.Delete != 0 {
			t.Fatalf("a second run moved %s again: %+v\n%s", x.Table, x, out)
		}
	}
	if !rep.OK() {
		t.Fatal(rep.Failed)
	}
}

// TestCredMoveKeepsNewerTarget: a row the target holds newer is left; the
// same age with different content is a conflict — reported, kept, failed.
func TestCredMoveKeepsNewerTarget(t *testing.T) {
	hubPath, corePath, hub := credMoveRig(t)
	if rep, out := credMoveRun(t, hubPath, corePath, CredMoveOptions{}); !rep.OK() {
		t.Fatalf("%v\n%s", rep.Failed, out)
	}
	core := openMoveTarget(t, corePath)
	later := time.Now().Add(time.Minute)
	// the core rotated the source (version 2) after the copy
	if err := core.PutCredential(PoolPrincipal, "claude", "a1", []byte("core-new"), "oauth", nil, later); err != nil {
		t.Fatal(err)
	}
	// the core renewed p1; the hub revoked it
	if _, err := core.RenewSessionCred("p1", later.Add(2*time.Hour), later, time.Time{}); err != nil {
		t.Fatal(err)
	}
	if _, err := hub.RevokeSessionCred("p1", "admin", "gone", later); err != nil {
		t.Fatal(err)
	}
	// both changed the own source once: same version, different content
	if err := hub.PutCredential("gh:7", "codex", "own", []byte("hub-side"), "oauth", nil, later); err != nil {
		t.Fatal(err)
	}
	if err := core.PutCredential("gh:7", "codex", "own", []byte("core-side"), "oauth", nil, later); err != nil {
		t.Fatal(err)
	}
	rep, out := credMoveRun(t, hubPath, corePath, CredMoveOptions{})
	if x := credMoveTable(t, rep, "fleet_credentials"); x.KeptNewer != 1 || x.Conflicts != 1 || x.Update != 0 ||
		len(x.ConflictKeys) != 1 || x.ConflictKeys[0] != "gh:7/codex/own" {
		t.Fatalf("fleet_credentials: %+v\n%s", x, out)
	}
	if rep.OK() || rep.Failed[0] != "fleet_credentials" {
		t.Fatalf("a conflict passed: %v", rep.Failed)
	}
	if c, _ := core.Credential(PoolPrincipal, "claude", "a1"); string(c.SecretSealed) != "core-new" {
		t.Fatal("the core's newer source was overwritten")
	}
	if c, _ := core.Credential("gh:7", "codex", "own"); string(c.SecretSealed) != "core-side" {
		t.Fatal("a conflicting row was overwritten")
	}
	p, err := core.SessionCredByID("p1")
	if err != nil || p.RevokedAt == nil || p.RevokedBy != "admin" || !p.ExpiresAt.After(later.Add(time.Hour)) {
		t.Fatalf("the pass was not merged (core's renewal + hub's revocation): %+v %v", p, err)
	}
}

// TestCredMovePrune: a source deleted or a revocation lifted on the source
// since the last run is counted, and deleted only with Prune.
func TestCredMovePrune(t *testing.T) {
	hubPath, corePath, hub := credMoveRig(t)
	if rep, _ := credMoveRun(t, hubPath, corePath, CredMoveOptions{}); !rep.OK() {
		t.Fatal(rep.Failed)
	}
	if err := hub.DeleteCredential("gh:7", "codex", "own"); err != nil {
		t.Fatal(err)
	}
	if _, err := hub.Unrevoke("m2", ""); err != nil {
		t.Fatal(err)
	}
	rep, out := credMoveRun(t, hubPath, corePath, CredMoveOptions{DryRun: true})
	if x := credMoveTable(t, rep, "fleet_credentials"); x.OnlyTarget != 1 || x.Delete != 1 {
		t.Fatalf("%+v\n%s", x, out)
	}
	if !strings.Contains(out, "only-target 1") {
		t.Fatalf("not said:\n%s", out)
	}
	rep, _ = credMoveRun(t, hubPath, corePath, CredMoveOptions{})
	core := openMoveTarget(t, corePath)
	if n := countRows(t, core, `SELECT COUNT(*) FROM fleet_credentials`); n != 2 || !rep.OK() {
		t.Fatalf("deleted without --prune: %d %v", n, rep.Failed)
	}
	rep, out = credMoveRun(t, hubPath, corePath, CredMoveOptions{Prune: true})
	if !rep.OK() || credMoveTable(t, rep, "fleet_cred_revocations").Delete != 1 {
		t.Fatalf("%v\n%s", rep.Failed, out)
	}
	if n := countRows(t, core, `SELECT COUNT(*) FROM fleet_credentials`); n != 1 {
		t.Fatalf("pruned to %d", n)
	}
	if n := countRows(t, core, `SELECT COUNT(*) FROM fleet_cred_revocations`); n != 0 {
		t.Fatalf("the lifted revocation stayed")
	}
	// the core's own rows of the other tables are never pruned
	if n := countRows(t, core, `SELECT COUNT(*) FROM pool_usage`); n != 3 {
		t.Fatalf("pool_usage %d", n)
	}
}

// TestCredMoveLedgerIDs: the ledger keeps one id space with the hub's
// mirror: rows the target has under their ids are not copied again, an id
// holding a different row is a conflict, the target's own later rows stay.
func TestCredMoveLedgerIDs(t *testing.T) {
	hubPath, corePath, hub := credMoveRig(t)
	if rep, _ := credMoveRun(t, hubPath, corePath, CredMoveOptions{}); !rep.OK() {
		t.Fatal(rep.Failed)
	}
	core := openMoveTarget(t, corePath)
	now := time.Now()
	// the core's own next row takes id 4; the hub writes its own 4 too
	if err := core.AddPoolUsage(PoolUsage{Principal: "gh:7", Provider: "claude", Requests: 1, In: 99, At: now}); err != nil {
		t.Fatal(err)
	}
	if err := hub.AddPoolUsage(PoolUsage{Principal: "gh:7", Provider: "claude", Requests: 1, In: 5, At: now}); err != nil {
		t.Fatal(err)
	}
	rep, out := credMoveRun(t, hubPath, corePath, CredMoveOptions{})
	x := credMoveTable(t, rep, "pool_usage")
	if x.Conflicts != 1 || x.Insert != 0 || rep.OK() || x.ConflictKeys[0] != "4" {
		t.Fatalf("an id clash: %+v %v\n%s", x, rep.Failed, out)
	}
	// the hub mirrors the core's row 4 (CredgateLedgerTick), drops its own:
	// one id space again
	if _, err := hub.write.Exec(`DELETE FROM pool_usage WHERE id = 4`); err != nil {
		t.Fatal(err)
	}
	rows, _ := core.PoolUsageAfter(3, 10)
	if _, err := hub.MirrorPoolUsage(rows); err != nil {
		t.Fatal(err)
	}
	if err := hub.AddPoolUsage(PoolUsage{Principal: "gh:7", Provider: "claude", Requests: 1, In: 6, At: now}); err != nil {
		t.Fatal(err)
	}
	rep, out = credMoveRun(t, hubPath, corePath, CredMoveOptions{})
	if x := credMoveTable(t, rep, "pool_usage"); x.Insert != 1 || x.Conflicts != 0 || !rep.OK() {
		t.Fatalf("%+v\n%s", x, out)
	}
	// and the target's next row does not take an id already used
	if err := core.AddPoolUsage(PoolUsage{Principal: "gh:7", Provider: "claude", Requests: 1, In: 7, At: now}); err != nil {
		t.Fatal(err)
	}
	if after, _ := core.PoolUsageAfter(5, 10); len(after) != 1 || after[0].ID != 6 || after[0].In != 7 {
		t.Fatalf("the next id: %+v", after)
	}
}

// TestCredMoveDataKey: a core started before the move made a data key of its
// own that seals nothing — the source's replaces it (and the report says to
// restart the core); a target whose key seals sources is a conflict.
func TestCredMoveDataKey(t *testing.T) {
	hubPath, corePath, _ := credMoveRig(t)
	core := openMoveTarget(t, corePath)
	if _, err := core.InstallVaultKey(VaultKey{KMSKeyID: "alias/vault", Wrapped: "core-own", CreatedAt: time.Now()}, nil); err != nil {
		t.Fatal(err)
	}
	rep, out := credMoveRun(t, hubPath, corePath, CredMoveOptions{})
	if !rep.OK() || !rep.KeyReplaced || !strings.Contains(out, "restart the core") {
		t.Fatalf("%v %v\n%s", rep.Failed, rep.KeyReplaced, out)
	}
	if k, _ := core.VaultKey(); k.Wrapped != "wrapped-1" {
		t.Fatalf("the core kept its own key: %+v", k)
	}

	hubPath2, corePath2, _ := credMoveRig(t)
	core2 := openMoveTarget(t, corePath2)
	if _, err := core2.InstallVaultKey(VaultKey{KMSKeyID: "alias/other", Wrapped: "core-own", CreatedAt: time.Now()}, nil); err != nil {
		t.Fatal(err)
	}
	if err := core2.PutCredential(PoolPrincipal, "claude", "z", []byte("x"), "oauth", nil, time.Now()); err != nil {
		t.Fatal(err)
	}
	rep, out = credMoveRun(t, hubPath2, corePath2, CredMoveOptions{})
	if rep.OK() || credMoveTable(t, rep, "fleet_cred_key").Conflicts != 1 || rep.KeyReplaced {
		t.Fatalf("two data keys: %v\n%s", rep.Failed, out)
	}
	if k, _ := core2.VaultKey(); k.Wrapped != "core-own" {
		t.Fatal("a data key that seals sources was replaced")
	}
}

// TestCredMoveContentAndReadings: an audit row the target has as often is
// not copied again (two identical rows stay two); only the readings of a
// source's identity move.
func TestCredMoveContentAndReadings(t *testing.T) {
	hubPath, corePath, hub := credMoveRig(t)
	if rep, _ := credMoveRun(t, hubPath, corePath, CredMoveOptions{}); !rep.OK() {
		t.Fatal(rep.Failed)
	}
	at := time.Now().UTC().Truncate(time.Second)
	if err := hub.AddCredAudit(CredAudit{At: at.Add(-time.Hour), Action: "lease", PrincipalID: PoolPrincipal, Provider: "claude", Account: "a1", EndpointID: "e1"}); err != nil {
		t.Fatal(err)
	}
	rep, out := credMoveRun(t, hubPath, corePath, CredMoveOptions{})
	if x := credMoveTable(t, rep, "fleet_cred_audit"); x.Insert != 1 || x.After != 3 || !rep.OK() {
		t.Fatalf("%+v\n%s", x, out)
	}
	core := openMoveTarget(t, corePath)
	if n := countRows(t, core, `SELECT COUNT(*) FROM quota_snapshots WHERE account_uuid = 'someone-else'`); n != 0 {
		t.Fatal("a reading of no source moved")
	}
	// --audit-since: only the newer audit rows are looked at
	rep, _ = credMoveRun(t, hubPath, corePath, CredMoveOptions{AuditSince: at.Add(-time.Minute), DryRun: true})
	if x := credMoveTable(t, rep, "fleet_cred_audit"); x.Source != 2 {
		t.Fatalf("audit since: %+v", x)
	}
}

// TestCredMoveSourceUntouched: the source is opened read-only, never
// migrated, never written; a missing source is refused, not created.
func TestCredMoveSourceUntouched(t *testing.T) {
	hubPath, corePath, hub := credMoveRig(t)
	before := countRows(t, hub, `SELECT COUNT(*) FROM fleet_credentials`)
	if rep, _ := credMoveRun(t, hubPath, corePath, CredMoveOptions{}); !rep.OK() {
		t.Fatal(rep.Failed)
	}
	src, err := OpenMoveEnd(hubPath, true)
	if err != nil {
		t.Fatal(err)
	}
	defer src.Close()
	if _, err := src.write.Exec(`DELETE FROM fleet_credentials`); err == nil {
		t.Fatal("the source is writable")
	}
	if n := countRows(t, hub, `SELECT COUNT(*) FROM fleet_credentials`); n != before {
		t.Fatal("the source changed")
	}
	if _, err := OpenMoveEnd(filepath.Join(t.TempDir(), "nope.db"), true); err == nil && pgLegNow == nil {
		t.Fatal("a missing source was opened")
	}
}

func openMoveTarget(t *testing.T, path string) *Store {
	t.Helper()
	st, err := OpenMoveEnd(path, false)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { st.Close() })
	return st
}

// TestCredMoveTablesNoDocs: the move writes none of the tables the pushed
// documents are made from (its exemption in TestCredDocsWritesWakeThePusher
// rests on it) — they are the hub's, and stay the hub's.
func TestCredMoveTablesNoDocs(t *testing.T) {
	docs := map[string]bool{}
	for _, d := range CredDocTables {
		docs[d] = true
	}
	for _, m := range CredMoveTables() {
		if docs[m] {
			t.Fatalf("%s is moved and read by the pushed documents", m)
		}
	}
}
