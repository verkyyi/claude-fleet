package store

import (
	"bytes"
	"context"
	"database/sql"
	"errors"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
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
	src, err := OpenMoveEnd(from, MoveSource)
	if err != nil {
		t.Fatal(err)
	}
	defer src.Close()
	dst, err := OpenMoveEnd(to, MoveTarget)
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
	core, err := OpenMoveEnd(corePath, MoveTarget)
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
	core, err = OpenMoveEnd(corePath, MoveTarget)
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
	// a key of its own, sealing nothing: refused unless --replace-core-key
	// (final review N4) — nothing written, the reason said
	rep, out := credMoveRun(t, hubPath, corePath, CredMoveOptions{})
	if rep.OK() || !rep.KeyReplaceRefused || rep.KeyReplaced || !strings.Contains(out, "--replace-core-key") {
		t.Fatalf("%v %v\n%s", rep.Failed, rep.KeyReplaceRefused, out)
	}
	if k, _ := core.VaultKey(); k.Wrapped != "core-own" {
		t.Fatalf("replaced without --replace-core-key: %+v", k)
	}
	if n := countRows(t, core, `SELECT COUNT(*) FROM fleet_session_creds`); n != 0 {
		t.Fatalf("passes written: %d", n)
	}
	// a dry run says so and still reports every table
	rep, out = credMoveRun(t, hubPath, corePath, CredMoveOptions{DryRun: true})
	if rep.OK() || !rep.KeyReplaceRefused || len(rep.Tables) != len(CredMoveTables()) {
		t.Fatalf("dry run: %v %d\n%s", rep.Failed, len(rep.Tables), out)
	}
	rep, out = credMoveRun(t, hubPath, corePath, CredMoveOptions{ReplaceKey: true})
	if !rep.OK() || !rep.KeyReplaced || !strings.Contains(out, "restart the core") || !strings.Contains(out, "same KMS key") {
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
	rep, out = credMoveRun(t, hubPath2, corePath2, CredMoveOptions{ReplaceKey: true})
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
	src, err := OpenMoveEnd(hubPath, MoveSource)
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
	if _, err := OpenMoveEnd(filepath.Join(t.TempDir(), "nope.db"), MoveSource); err == nil && pgLegNow == nil {
		t.Fatal("a missing source was opened")
	}
}

func openMoveTarget(t *testing.T, path string) *Store {
	t.Helper()
	st, err := OpenMoveEnd(path, MoveTarget)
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

// TestCredMoveRestoredSource (review H1): a source deleted and stored again
// starts over at version 1 — it is still the newer one, whichever side did
// it, and the old row's higher version does not win.
func TestCredMoveRestoredSource(t *testing.T) {
	for _, back := range []bool{false, true} {
		hubPath, corePath, hub := credMoveRig(t)
		t0 := time.Now().UTC().Truncate(time.Second)
		for i := 0; i < 6; i++ { // the hub's copy goes to version 7
			if err := hub.PutCredential("gh:7", "codex", "own", []byte("old"), "oauth", nil, t0); err != nil {
				t.Fatal(err)
			}
		}
		if rep, out := credMoveRun(t, hubPath, corePath, CredMoveOptions{}); !rep.OK() {
			t.Fatalf("%v\n%s", rep.Failed, out)
		}
		core := openMoveTarget(t, corePath)
		// one side deletes the source and stores a new token for it
		redo, other := core, hub
		from, to := corePath, hubPath
		if !back {
			redo, other, from, to = hub, core, hubPath, corePath
		}
		if err := redo.DeleteCredential("gh:7", "codex", "own"); err != nil {
			t.Fatal(err)
		}
		if err := redo.PutCredential("gh:7", "codex", "own", []byte("new"), "oauth", nil, t0.Add(time.Hour)); err != nil {
			t.Fatal(err)
		}
		rep, out := credMoveRun(t, from, to, CredMoveOptions{})
		if x := credMoveTable(t, rep, "fleet_credentials"); x.Update != 1 || x.KeptNewer != 0 || !rep.OK() {
			t.Fatalf("back=%v: %+v %v\n%s", back, x, rep.Failed, out)
		}
		if c, err := other.Credential("gh:7", "codex", "own"); err != nil || string(c.SecretSealed) != "new" || c.Version != 1 {
			t.Fatalf("back=%v: the old token won: %+v %v", back, c, err)
		}
	}
}

// TestCredMoveKeyConflictWritesNothing (review H2): two data keys, the
// target's sealing sources — no sealed row (nor anything else) is written.
func TestCredMoveKeyConflictWritesNothing(t *testing.T) {
	hubPath, corePath, _ := credMoveRig(t)
	core := openMoveTarget(t, corePath)
	if _, err := core.InstallVaultKey(VaultKey{KMSKeyID: "alias/other", Wrapped: "core-own", CreatedAt: time.Now()}, nil); err != nil {
		t.Fatal(err)
	}
	if err := core.PutCredential(PoolPrincipal, "claude", "z", []byte("x"), "oauth", nil, time.Now()); err != nil {
		t.Fatal(err)
	}
	rep, out := credMoveRun(t, hubPath, corePath, CredMoveOptions{})
	if rep.OK() || !rep.KeyConflict || len(rep.Tables) != 1 || !strings.Contains(out, "nothing was moved") {
		t.Fatalf("%v %v\n%s", rep.Failed, rep.KeyConflict, out)
	}
	if n := countRows(t, core, `SELECT COUNT(*) FROM fleet_credentials`); n != 1 {
		t.Fatalf("sources written under another data key: %d", n)
	}
	if n := countRows(t, core, `SELECT COUNT(*) FROM fleet_session_creds`); n != 0 {
		t.Fatalf("passes written: %d", n)
	}
	// a dry run reports every table and still fails
	rep, _ = credMoveRun(t, hubPath, corePath, CredMoveOptions{DryRun: true})
	if rep.OK() || len(rep.Tables) != len(CredMoveTables()) {
		t.Fatalf("dry run: %v %d", rep.Failed, len(rep.Tables))
	}
}

// TestCredMoveDataKeySameSecond: the target's own key was made in the same
// second as the source's — another key all the same (its ciphertext
// differs), so it is refused without --replace-core-key, not taken as the
// source's.
func TestCredMoveDataKeySameSecond(t *testing.T) {
	hubPath, corePath, hub := credMoveRig(t)
	hk, err := hub.VaultKey()
	if err != nil {
		t.Fatal(err)
	}
	core := openMoveTarget(t, corePath)
	if _, err := core.InstallVaultKey(VaultKey{KMSKeyID: hk.KMSKeyID, Wrapped: "core-own", CreatedAt: hk.CreatedAt}, nil); err != nil {
		t.Fatal(err)
	}
	rep, out := credMoveRun(t, hubPath, corePath, CredMoveOptions{})
	if rep.OK() || !rep.KeyReplaceRefused {
		t.Fatalf("a different key made in the same second taken as the source's: %v\n%s", rep.Failed, out)
	}
	if k, _ := core.VaultKey(); k.Wrapped != "core-own" {
		t.Fatalf("replaced without --replace-core-key: %+v", k)
	}
}

// TestCredMoveDataKeyRewrapped: the same data key re-wrapped later (another
// KMS key) is the newer one, not a conflict.
func TestCredMoveDataKeyRewrapped(t *testing.T) {
	hubPath, corePath, hub := credMoveRig(t)
	if rep, _ := credMoveRun(t, hubPath, corePath, CredMoveOptions{}); !rep.OK() {
		t.Fatal(rep.Failed)
	}
	if err := hub.RewrapVaultKey("alias/rotated", "wrapped-2", time.Now()); err != nil {
		t.Fatal(err)
	}
	rep, out := credMoveRun(t, hubPath, corePath, CredMoveOptions{})
	if x := credMoveTable(t, rep, "fleet_cred_key"); x.Update != 1 || !rep.OK() {
		t.Fatalf("%+v\n%s", x, out)
	}
	if k, _ := openMoveTarget(t, corePath).VaultKey(); k.Wrapped != "wrapped-2" || k.KMSKeyID != "alias/rotated" {
		t.Fatalf("%+v", k)
	}
}

// TestCredMoveComparesWhatItRead (review H3): a row the target writes between
// the read and the write — a refresh of a source, a renewal of a pass — is
// left as the target has it, counted, and the run fails; nothing older
// overwrites it. A key taken meanwhile is not inserted over.
func TestCredMoveComparesWhatItRead(t *testing.T) {
	hubPath, corePath, hub := credMoveRig(t)
	if rep, _ := credMoveRun(t, hubPath, corePath, CredMoveOptions{}); !rep.OK() {
		t.Fatal(rep.Failed)
	}
	core := openMoveTarget(t, corePath)
	later := time.Now().Add(time.Minute)
	// the source moves on: a new version to copy
	if err := hub.PutCredential(PoolPrincipal, "claude", "a1", []byte("hub-v2"), "oauth", nil, later); err != nil {
		t.Fatal(err)
	}
	if err := hub.PutCredential("gh:8", "claude", "fresh", []byte("hub"), "oauth", nil, later); err != nil {
		t.Fatal(err)
	}
	o := CredMoveOptions{beforeWrite: func(table string) {
		if table != "fleet_credentials" {
			return
		}
		// … and the target refreshes a1 (version 2 too) and takes "fresh"
		// between the plan and the write
		if err := core.RewriteSecret(PoolPrincipal, "claude", "a1", 1, []byte("core-refreshed"), later.Add(time.Second)); err != nil {
			t.Fatal(err)
		}
		if err := core.PutCredential("gh:8", "claude", "fresh", []byte("core"), "oauth", nil, later); err != nil {
			t.Fatal(err)
		}
	}}
	rep, out := credMoveRun(t, hubPath, corePath, o)
	x := credMoveTable(t, rep, "fleet_credentials")
	if x.Changed != 2 || rep.OK() || !strings.Contains(out, "changed meanwhile 2") {
		t.Fatalf("%+v %v\n%s", x, rep.Failed, out)
	}
	if c, _ := core.Credential(PoolPrincipal, "claude", "a1"); string(c.SecretSealed) != "core-refreshed" {
		t.Fatalf("the target's refresh was overwritten: %q", c.SecretSealed)
	}
	if c, _ := core.Credential("gh:8", "claude", "fresh"); string(c.SecretSealed) != "core" {
		t.Fatalf("a row inserted over: %q", c.SecretSealed)
	}
}

// TestCredMovePruneLimit: a prune deleting more than the limit writes
// nothing of that table unless forced.
func TestCredMovePruneLimit(t *testing.T) {
	hubPath, corePath, hub := credMoveRig(t)
	now := time.Now()
	for i := 0; i < 55; i++ {
		if err := hub.PutCredential("gh:9", "claude", "acct"+strconv.Itoa(i), []byte("x"), "oauth", nil, now); err != nil {
			t.Fatal(err)
		}
	}
	if rep, _ := credMoveRun(t, hubPath, corePath, CredMoveOptions{}); !rep.OK() {
		t.Fatal(rep.Failed)
	}
	if _, err := hub.write.Exec(`DELETE FROM fleet_credentials WHERE principal_id = 'gh:9'`); err != nil {
		t.Fatal(err)
	}
	core := openMoveTarget(t, corePath)
	rep, out := credMoveRun(t, hubPath, corePath, CredMoveOptions{Prune: true})
	if x := credMoveTable(t, rep, "fleet_credentials"); !x.PruneRefused || rep.OK() || !strings.Contains(out, "prune refused: 55") {
		t.Fatalf("%+v\n%s", x, out)
	}
	if n := countRows(t, core, `SELECT COUNT(*) FROM fleet_credentials`); n != 57 {
		t.Fatalf("pruned anyway: %d", n)
	}
	rep, out = credMoveRun(t, hubPath, corePath, CredMoveOptions{Prune: true, Force: true})
	if !rep.OK() {
		t.Fatalf("%v\n%s", rep.Failed, out)
	}
	if n := countRows(t, core, `SELECT COUNT(*) FROM fleet_credentials`); n != 2 {
		t.Fatalf("forced prune left %d", n)
	}
}

// TestCredMoveSourceLive: the first pass runs while the hub serves; rows it
// writes after the read are reported by the check, not failed on.
func TestCredMoveSourceLive(t *testing.T) {
	for _, live := range []bool{false, true} {
		hubPath, corePath, hub := credMoveRig(t)
		n := 0
		o := CredMoveOptions{SourceLive: live, beforeCheck: func(table string) {
			if table != "pool_usage" {
				return
			}
			n++
			if err := hub.AddPoolUsage(PoolUsage{Principal: "gh:7", Provider: "claude", Requests: 1, In: int64(n), At: time.Now()}); err != nil {
				t.Fatal(err)
			}
		}}
		rep, out := credMoveRun(t, hubPath, corePath, o)
		if rep.OK() != live || (live && !strings.Contains(out, "source live: 1 row(s) moved on")) {
			t.Fatalf("live=%v: %v\n%s", live, rep.Failed, out)
		}
	}
}

// TestCredMoveTargetExisting: going back, the hub's database must exist and
// is opened with no schema pass.
func TestCredMoveTargetExisting(t *testing.T) {
	// a path names its own database on the Postgres leg; a missing file is SQLite's
	if _, err := OpenMoveEnd(filepath.Join(t.TempDir(), "nope.db"), MoveTargetExisting); err == nil && pgLegNow == nil {
		t.Fatal("a missing hub database was created")
	}
	hubPath, _, _ := credMoveRig(t)
	st, err := OpenMoveEnd(hubPath, MoveTargetExisting)
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	if _, err := st.write.Exec(`UPDATE fleet_cred_revocations SET reason = reason`); err != nil {
		t.Fatalf("not writable: %v", err)
	}
}

// TestMoveIdentity: two spellings of one database are one; two are two.
func TestMoveIdentity(t *testing.T) {
	hubPath, corePath, _ := credMoveRig(t)
	core := openMoveTarget(t, corePath)
	// another spelling: a symlink to the file on SQLite; on the Postgres leg a
	// second connection to the same database
	link := hubPath
	if pgLegNow == nil {
		link = filepath.Join(t.TempDir(), "link.db")
		if err := os.Symlink(hubPath, link); err != nil {
			t.Fatal(err)
		}
	}
	a, b := openMoveTarget(t, hubPath), openMoveTarget(t, link)
	ctx := context.Background()
	ia, _ := a.MoveIdentity(ctx)
	ib, _ := b.MoveIdentity(ctx)
	ic, _ := core.MoveIdentity(ctx)
	if ia == "" || ia != ib || ia == ic {
		t.Fatalf("identities: %q %q %q", ia, ib, ic)
	}
}

// TestCredMoveTablesClassified: every table a method of corestore.Store
// writes (the core's storage contract, read off this package's source by
// coreWrittenTables) is either moved or named here with why not — a table
// the core starts writing is not left behind at a switch by omission.
func TestCredMoveTablesClassified(t *testing.T) {
	notMoved := map[string]string{
		"credgate_callers": "the core's own (its callers, never the hub's)", "credgate_caller_keys": "the core's own",
		"credgate_events":    "the core's own (its event log)",
		"credgate_doc_floor": "the core's own (a hub sets it again on its next pass)",
	}
	moved := map[string]bool{}
	for _, m := range CredMoveTables() {
		moved[m] = true
	}
	written := coreWrittenTables(t)
	if len(written) < 10 {
		t.Fatalf("only %d tables found written — is the source walk broken?", len(written))
	}
	for tb, by := range written {
		if moved[tb] == (notMoved[tb] != "") {
			t.Errorf("%s (written by %s): moved=%v, listed as not moved=%q — classify it once", tb, strings.Join(by, ", "), moved[tb], notMoved[tb])
		}
	}
	for tb := range notMoved {
		if written[tb] == nil {
			t.Errorf("%s is listed as not moved but no core method writes it — drop it from the list", tb)
		}
	}
	// every moved table is one a hub database has
	_, _, hub := credMoveRig(t)
	for tb := range moved {
		if ok, err := hub.d.tableExists(hub.write, tb); err != nil || !ok {
			t.Errorf("%s is moved but a hub database has no such table (%v)", tb, err)
		}
	}
}

// TestCredMoveKeySourceMismatch (second review M1): while the target seals
// sources, one side with a data key row (KMS) and the other with none (a key
// from the environment) is a key conflict — both ways — and nothing moves.
func TestCredMoveKeySourceMismatch(t *testing.T) {
	t.Run("source has the row", func(t *testing.T) {
		hubPath, corePath, _ := credMoveRig(t)
		core := openMoveTarget(t, corePath)
		if err := core.PutCredential(PoolPrincipal, "claude", "z", []byte("x"), "oauth", nil, time.Now()); err != nil {
			t.Fatal(err)
		}
		rep, out := credMoveRun(t, hubPath, corePath, CredMoveOptions{})
		if rep.OK() || !rep.KeyConflict || !strings.Contains(out, "nothing was moved") {
			t.Fatalf("%v\n%s", rep.Failed, out)
		}
		if n := countRows(t, core, `SELECT COUNT(*) FROM fleet_credentials`); n != 1 {
			t.Fatalf("sources written: %d", n)
		}
		if n := countRows(t, core, `SELECT COUNT(*) FROM fleet_cred_key`); n != 0 {
			t.Fatalf("data key written: %d", n)
		}
	})
	t.Run("target has the row", func(t *testing.T) {
		hubPath, corePath, hub := credMoveRig(t)
		if _, err := hub.write.Exec(`DELETE FROM fleet_cred_key`); err != nil {
			t.Fatal(err)
		}
		core := openMoveTarget(t, corePath)
		if _, err := core.InstallVaultKey(VaultKey{KMSKeyID: "alias/core", Wrapped: "core-own", CreatedAt: time.Now()}, nil); err != nil {
			t.Fatal(err)
		}
		if err := core.PutCredential(PoolPrincipal, "claude", "z", []byte("x"), "oauth", nil, time.Now()); err != nil {
			t.Fatal(err)
		}
		rep, out := credMoveRun(t, hubPath, corePath, CredMoveOptions{})
		if rep.OK() || !rep.KeyConflict {
			t.Fatalf("%v\n%s", rep.Failed, out)
		}
		if n := countRows(t, core, `SELECT COUNT(*) FROM fleet_session_creds`); n != 0 {
			t.Fatalf("passes written: %d", n)
		}
	})
	// a target that seals nothing yet takes the source's key as before
	hubPath, corePath, _ := credMoveRig(t)
	if rep, out := credMoveRun(t, hubPath, corePath, CredMoveOptions{}); !rep.OK() || rep.KeyConflict {
		t.Fatalf("%v\n%s", rep.Failed, out)
	}
}

// TestCredMovePruneSmallTable (second review M2): the prune limit holds on a
// small table, and a source with no source at all prunes nothing.
func TestCredMovePruneSmallTable(t *testing.T) {
	hubPath, corePath, hub := credMoveRig(t)
	now := time.Now()
	for _, a := range []string{"b1", "b2"} {
		if err := hub.PutCredential("gh:9", "claude", a, []byte("x"), "oauth", nil, now); err != nil {
			t.Fatal(err)
		}
	}
	if rep, _ := credMoveRun(t, hubPath, corePath, CredMoveOptions{}); !rep.OK() {
		t.Fatal(rep.Failed)
	}
	if _, err := hub.write.Exec(`DELETE FROM fleet_credentials WHERE principal_id = 'gh:9'`); err != nil {
		t.Fatal(err)
	}
	core := openMoveTarget(t, corePath)
	rep, out := credMoveRun(t, hubPath, corePath, CredMoveOptions{Prune: true})
	if x := credMoveTable(t, rep, "fleet_credentials"); !x.PruneRefused || rep.OK() {
		t.Fatalf("2 of 4 pruned: %+v\n%s", x, out)
	}
	if n := countRows(t, core, `SELECT COUNT(*) FROM fleet_credentials`); n != 4 {
		t.Fatalf("pruned anyway: %d", n)
	}

	// back into the hub from an empty core database: nothing pruned (both
	// ends on a key from the environment, so the data key check passes)
	if _, err := hub.write.Exec(`DELETE FROM fleet_cred_key`); err != nil {
		t.Fatal(err)
	}
	empty := filepath.Join(t.TempDir(), "empty.db")
	openMoveTarget(t, empty).Close()
	hubDst, err := OpenMoveEnd(hubPath, MoveTargetExisting)
	if err != nil {
		t.Fatal(err)
	}
	defer hubDst.Close()
	src, err := OpenMoveEnd(empty, MoveSource)
	if err != nil {
		t.Fatal(err)
	}
	defer src.Close()
	var buf bytes.Buffer
	rep, err = CredMove(context.Background(), src, hubDst, CredMoveOptions{Prune: true, Out: &buf})
	if err != nil {
		t.Fatal(err)
	}
	for _, tb := range []string{"fleet_credentials", "fleet_cred_revocations"} {
		if x := credMoveTable(t, rep, tb); !x.PruneRefused || !strings.Contains(buf.String(), "holds no source at all") {
			t.Fatalf("%s: %+v\n%s", tb, x, buf.String())
		}
	}
	if n := countRows(t, hubDst, `SELECT COUNT(*) FROM fleet_credentials`); n == 0 {
		t.Fatal("the hub's sources were pruned by an empty core")
	}
	if n := countRows(t, hubDst, `SELECT COUNT(*) FROM fleet_cred_revocations`); n == 0 {
		t.Fatal("the hub's revocations were pruned by an empty core")
	}
}

// TestCredMoveRefusesHubTarget (second review M4): a forward move's target
// that holds a hub's rows is refused before any schema pass; going back
// opens it as always.
func TestCredMoveRefusesHubTarget(t *testing.T) {
	hubPath, _, hub := credMoveRig(t)
	if err := hub.EnrollKind("ep-1", "m1", "hash-1", "agent"); err != nil {
		t.Fatal(err)
	}
	if _, err := OpenMoveEnd(hubPath, MoveTarget); !errors.Is(err, ErrMoveTargetIsHub) {
		t.Fatalf("a hub's database opened as a core's: %v", err)
	}
	st, err := OpenMoveEnd(hubPath, MoveTargetExisting)
	if err != nil {
		t.Fatal(err)
	}
	st.Close()
}

// TestCredMoveTargetLacksColumn: going back, a hub database without a column
// the core's rows carry is refused — nothing is written.
func TestCredMoveTargetLacksColumn(t *testing.T) {
	hubPath, corePath, hub := credMoveRig(t)
	if rep, _ := credMoveRun(t, hubPath, corePath, CredMoveOptions{}); !rep.OK() {
		t.Fatal(rep.Failed)
	}
	if _, err := hub.write.Exec(`ALTER TABLE fleet_credentials DROP COLUMN pool_id`); err != nil {
		t.Fatal(err)
	}
	src, err := OpenMoveEnd(corePath, MoveSource)
	if err != nil {
		t.Fatal(err)
	}
	defer src.Close()
	dst, err := OpenMoveEnd(hubPath, MoveTargetExisting)
	if err != nil {
		t.Fatal(err)
	}
	defer dst.Close()
	if _, err := CredMove(context.Background(), src, dst, CredMoveOptions{}); err == nil || !strings.Contains(err.Error(), "lacks column") {
		t.Fatalf("a missing column went unnoticed: %v", err)
	}
}

// TestMoveOtherSessions: on Postgres another session on the database is
// listed (a hub replica still up); the move's own are not. SQLite sees none.
func TestMoveOtherSessions(t *testing.T) {
	hubPath, _, _ := credMoveRig(t)
	st, err := OpenMoveEnd(hubPath, MoveTargetExisting)
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	ctx := context.Background()
	if !st.d.pg() {
		if got, err := st.MoveOtherSessions(ctx); err != nil || got.Others != nil || got.Hidden != nil {
			t.Fatalf("SQLite: %v %v", got, err)
		}
		return
	}
	got, err := st.MoveOtherSessions(ctx)
	if err != nil {
		t.Fatal(err)
	}
	for _, g := range got.Others {
		if strings.Contains(g, MoveAppName) {
			t.Fatalf("a move's own session listed: %s", g)
		}
	}
	other, err := sql.Open("pgx", withMoveAppName(dbURL(hubPath)))
	if err != nil {
		t.Fatal(err)
	}
	defer other.Close()
	other.SetMaxOpenConns(1)
	// the same database under another name: a hub replica
	if _, err := other.Exec(`SET application_name = 'hub-replica-probe'`); err != nil {
		t.Fatal(err)
	}
	got, err = st.MoveOtherSessions(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(strings.Join(got.Others, "\n"), "hub-replica-probe") {
		t.Fatalf("the other session was not listed: %v", got)
	}
}

// TestMoveOtherSessionsAnotherRole (final review N1): the move runs as a
// role that may not read another role's sessions — the hub's session shows
// up with backend_type, state and query hidden (its pid, role and
// application_name stay visible), and is listed Hidden by its own pid, not
// filtered out; with pg_read_all_stats it is listed in full. SQLite: nothing
// to test (no roles).
func TestMoveOtherSessionsAnotherRole(t *testing.T) {
	hubPath, _, _ := credMoveRig(t)
	if pgLegNow == nil {
		return
	}
	ctx := context.Background()
	base := dbURL(hubPath)
	admin, err := sql.Open("pgx", base)
	if err != nil {
		t.Fatal(err)
	}
	defer admin.Close()
	suffix := strconv.FormatInt(time.Now().UnixNano()%1e9, 10)
	hubRole, moveRole := "credmove_hub_"+suffix, "credmove_mv_"+suffix
	for _, r := range []string{hubRole, moveRole} {
		if _, err := admin.Exec(`CREATE ROLE ` + r + ` LOGIN PASSWORD 'ci-only'`); err != nil {
			t.Fatal(err)
		}
	}
	t.Cleanup(func() {
		for _, r := range []string{hubRole, moveRole} {
			_, _ = admin.Exec(`SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE usename = '` + r + `'`)
		}
		time.Sleep(200 * time.Millisecond)
		for _, r := range []string{hubRole, moveRole} {
			_, _ = admin.Exec(`DROP ROLE IF EXISTS ` + r)
		}
	})
	as := func(role string) *sql.DB {
		t.Helper()
		u, err := url.Parse(base)
		if err != nil {
			t.Fatal(err)
		}
		u.User = url.UserPassword(role, "ci-only")
		db, err := sql.Open("pgx", u.String())
		if err != nil {
			t.Fatal(err)
		}
		db.SetMaxOpenConns(1)
		t.Cleanup(func() { db.Close() })
		return db
	}
	hub := as(hubRole)
	if _, err := hub.Exec(`SET application_name = 'hub-other-role'`); err != nil {
		t.Fatal(err)
	}
	// The hub's own backend, exactly: the admin connection above is another
	// role's session too, so «some session hidden» would pass with the hub's
	// filtered out.
	var hubPid int64
	if err := hub.QueryRow(`SELECT pg_backend_pid()`).Scan(&hubPid); err != nil {
		t.Fatal(err)
	}
	hubLine := "pid " + strconv.FormatInt(hubPid, 10) + " "
	has := func(lines []string) string {
		for _, l := range lines {
			if strings.HasPrefix(l, hubLine) {
				return l
			}
		}
		return ""
	}
	mv := as(moveRole)
	got, err := moveOtherSessions(ctx, mv)
	if err != nil {
		t.Fatal(err)
	}
	l := has(got.Hidden)
	if l == "" || has(got.Others) != "" {
		t.Fatalf("another role's hub (pid %d): %+v — must be listed hidden, not filtered out", hubPid, got)
	}
	// Postgres shows any reader another role's usename and application_name:
	// the hidden line names both.
	if !strings.Contains(l, "role "+hubRole+" ") || !strings.Contains(l, "app hub-other-role ") {
		t.Fatalf("hidden line %q: role and application_name are visible and must be named", l)
	}
	for _, h := range got.Hidden {
		if strings.Contains(h, "role  ") {
			t.Fatalf("a server process (no role) counted hidden: %q", h)
		}
	}
	if _, err := admin.Exec(`GRANT pg_read_all_stats TO ` + moveRole); err != nil {
		t.Fatal(err)
	}
	mv2 := as(moveRole)
	got, err = moveOtherSessions(ctx, mv2)
	if err != nil {
		t.Fatal(err)
	}
	if l := has(got.Others); l == "" || !strings.Contains(l, "app hub-other-role ") || has(got.Hidden) != "" {
		t.Fatalf("with pg_read_all_stats the hub (pid %d) is not listed in full: %+v", hubPid, got)
	}
}
