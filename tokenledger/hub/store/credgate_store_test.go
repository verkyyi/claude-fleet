package store_test

// The credential gateway core's storage interface (docs/dev/CRED-GATEWAY.md
// P1 ②), table-driven, through credgate.StoreOf — the embedded core's store.
// It runs on SQLite, and on Postgres in the tokenledger-pg leg (CCQUOTA_DB_URL,
// this package's TestMain), so both databases answer every case the same.

import (
	"errors"
	"os"
	"reflect"
	"strings"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate/corestore"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store/storetest"
)

func openCoreStore(t *testing.T) credgate.Store {
	t.Helper()
	return credgate.StoreOf(storetest.OpenFleet(t))
}

func TestCredgateStoreInterface(t *testing.T) {
	t0 := time.Date(2026, 12, 6, 8, 0, 0, 0, time.UTC)
	cases := []struct {
		name string
		run  func(t *testing.T, s credgate.Store)
	}{
		{"credential lifecycle", func(t *testing.T, s credgate.Store) {
			if _, err := s.Credential("p1", "claude", "a@x"); !errors.Is(err, corestore.ErrNoCredential) {
				t.Fatalf("unknown credential: %v", err)
			}
			if err := s.PutCredential("p1", "claude", "a@x", []byte("sealed"), "", nil, t0); err != nil {
				t.Fatal(err)
			}
			c, err := s.Credential("p1", "claude", "a@x")
			if err != nil || c.Version != 1 || string(c.SecretSealed) != "sealed" || c.Source() != corestore.SourceBYO {
				t.Fatalf("got %+v, %v", c, err)
			}
			exp := t0.Add(time.Hour)
			if err := s.SaveRefresh("p1", "claude", "a@x", c.Version, []byte("s2"), []byte("acc"), &exp, t0); err != nil {
				t.Fatal(err)
			}
			if err := s.SaveRefresh("p1", "claude", "a@x", c.Version, []byte("s3"), nil, nil, t0); !errors.Is(err, corestore.ErrCredConflict) {
				t.Fatalf("stale version: %v", err)
			}
			if err := s.MarkReauthRequired("p1", "claude", "a@x", "invalid_grant", true, t0); err != nil {
				t.Fatal(err)
			}
			c, _ = s.Credential("p1", "claude", "a@x")
			if !c.ReauthRequired || c.AccessSealed != nil {
				t.Fatalf("reauth row: %+v", c)
			}
			if ok, err := s.ClearReauthRequired("p1", "claude", "a@x", t0); err != nil || !ok {
				t.Fatalf("clear: %v %v", ok, err)
			}
			rows, err := s.Credentials("p1")
			if err != nil || len(rows) != 1 {
				t.Fatalf("list: %v %v", rows, err)
			}
			if err := s.DeleteCredential("p1", "claude", "a@x"); err != nil {
				t.Fatal(err)
			}
			if rows, _ := s.Credentials("p1"); len(rows) != 0 {
				t.Fatalf("deleted row still listed: %v", rows)
			}
		}},
		{"pool rows and bedrock", func(t *testing.T, s credgate.Store) {
			if err := s.PutCredential(corestore.PoolPrincipal, "claude", "pool@x", []byte("s"), "", nil, t0); err != nil {
				t.Fatal(err)
			}
			if err := s.SetCredentialSource(corestore.PoolPrincipal, "claude", "pool@x", corestore.SourceAPI, t0); err != nil {
				t.Fatal(err)
			}
			if err := s.SetCredentialPool(corestore.PoolPrincipal, "claude", "pool@x", "pool-a"); err != nil {
				t.Fatal(err)
			}
			if n, err := s.PoolCredentials("pool-a"); err != nil || n != 1 {
				t.Fatalf("pool count %d %v", n, err)
			}
			if err := s.SetCredentialPool("nobody", "claude", "x", "pool-a"); !errors.Is(err, corestore.ErrNoCredential) {
				t.Fatalf("unknown row: %v", err)
			}
			c, _ := s.Credential(corestore.PoolPrincipal, "claude", "pool@x")
			if c.Source() != corestore.SourceAPI || c.PoolID != "pool-a" {
				t.Fatalf("pool row %+v", c)
			}
			if err := s.PutCredential(corestore.PoolPrincipal, "claude", "br", []byte("k"), corestore.KindBedrock, nil, t0); err != nil {
				t.Fatal(err)
			}
			br, err := s.BedrockCredentials()
			if err != nil || len(br) != 1 || br[0].Account != "br" {
				t.Fatalf("bedrock rows %v %v", br, err)
			}
			rows, _ := s.Credentials(corestore.PoolPrincipal)
			for _, r := range rows {
				if r.Kind == corestore.KindBedrock {
					t.Fatalf("a bedrock row in the subscription list: %+v", r)
				}
			}
		}},
		{"audit and revocations", func(t *testing.T, s credgate.Store) {
			if err := s.AddCredAudit(corestore.CredAudit{At: t0, Action: corestore.CredIssue, PrincipalID: "p1",
				Provider: "claude", Account: "a@x", EndpointID: "ep1"}); err != nil {
				t.Fatal(err)
			}
			if ok, err := s.CredIssuedTo("ep1", "claude", "a@x", t0.Add(-time.Minute)); err != nil || !ok {
				t.Fatalf("issued: %v %v", ok, err)
			}
			if ok, _ := s.CredIssuedTo("ep2", "claude", "a@x", t0.Add(-time.Minute)); ok {
				t.Fatal("issued to the wrong endpoint")
			}
			if log, err := s.CredAuditLog("p1", 10); err != nil || len(log) != 1 || log[0].Action != corestore.CredIssue {
				t.Fatalf("audit log %v %v", log, err)
			}
			if err := s.Revoke("host-a", "", "lost", t0); err != nil {
				t.Fatal(err)
			}
			if r, err := s.RevokedFor("host-a", "p1"); err != nil || r == nil || r.Reason != "lost" {
				t.Fatalf("revoked for %+v %v", r, err)
			}
			if list, _ := s.Revocations(); len(list) != 1 {
				t.Fatalf("revocations %v", list)
			}
			if ok, err := s.Unrevoke("host-a", ""); err != nil || !ok {
				t.Fatalf("unrevoke %v %v", ok, err)
			}
			if r, _ := s.RevokedFor("host-a", "p1"); r != nil {
				t.Fatalf("still revoked: %+v", r)
			}
		}},
		{"pool login spent once", func(t *testing.T, s credgate.Store) {
			if ok, err := s.SpendPoolLogin("n1", t0.Add(time.Hour), t0); err != nil || !ok {
				t.Fatalf("first spend %v %v", ok, err)
			}
			if ok, _ := s.SpendPoolLogin("n1", t0.Add(time.Hour), t0); ok {
				t.Fatal("a nonce spent twice")
			}
		}},
		{"vault key", func(t *testing.T, s credgate.Store) {
			if _, err := s.VaultKey(); !errors.Is(err, corestore.ErrNoVaultKey) {
				t.Fatalf("no key yet: %v", err)
			}
			if _, err := s.InstallVaultKey(corestore.VaultKey{KMSKeyID: "k1", Wrapped: "w1", CreatedAt: t0}, nil); err != nil {
				t.Fatal(err)
			}
			if err := s.RewrapVaultKey("k2", "w2", t0); err != nil {
				t.Fatal(err)
			}
			if k, err := s.VaultKey(); err != nil || k.KMSKeyID != "k2" || k.Wrapped != "w2" {
				t.Fatalf("key %+v %v", k, err)
			}
		}},
		{"quota read and codex affinity", func(t *testing.T, s credgate.Store) {
			if err := s.SaveCredentialQuotaRead("cid", t0, "refused"); err != nil {
				t.Fatal(err)
			}
			if r, err := s.CredentialQuotaRead("cid"); err != nil || r == nil || r.Error != "refused" {
				t.Fatalf("quota read %+v %v", r, err)
			}
			a := corestore.CodexAffinity{Owner: "p1", Account: "a", CredentialID: "c", AccountKey: "k"}
			if err := s.RecordCodexAffinity("w1", []string{"r1"}, a, t0); err != nil {
				t.Fatal(err)
			}
			if got, err := s.CodexAffinityFor("w1", []string{"r1"}, t0); err != nil || got != a {
				t.Fatalf("affinity %+v %v", got, err)
			}
		}},
		{"passes and binds", func(t *testing.T, s credgate.Store) {
			pass := corestore.SessionCred{ID: "sc1", PrincipalID: "p1", WorkerID: "f/w1", Machine: "<machine>",
				EndpointID: "ep1", Providers: []string{"claude", "codex"}, IssuedAt: t0, ExpiresAt: t0.Add(4 * time.Hour)}
			if err := s.AddSessionCred(pass); err != nil {
				t.Fatal(err)
			}
			if got, err := s.SessionCredByID("sc1"); err != nil || got.WorkerID != "f/w1" || !reflect.DeepEqual(got.Providers, pass.Providers) {
				t.Fatalf("pass %+v %v", got, err)
			}
			if _, err := s.SessionCredByID("nope"); !errors.Is(err, corestore.ErrNoSessionCred) {
				t.Fatalf("unknown pass: %v", err)
			}
			if ok, err := s.RenewSessionCred("sc1", t0.Add(8*time.Hour), t0.Add(time.Hour), t0); err != nil || !ok {
				t.Fatalf("renew %v %v", ok, err)
			}
			if live, _ := s.SessionCredsForWorker("f/w1", t0); len(live) != 1 {
				t.Fatalf("live passes %v", live)
			}
			if n, err := s.LiveEndpointSessionCreds("ep1", t0.Add(time.Second), t0); err != nil || n != 1 {
				t.Fatalf("endpoint live %d %v", n, err)
			}
			if _, err := s.SessionBindFor("f/w1", "codex"); !errors.Is(err, corestore.ErrNoSessionBind) {
				t.Fatalf("no bind yet: %v", err)
			}
			b, err := s.PickSessionBind(corestore.SessionBind{WorkerID: "f/w1", Provider: "codex", Owner: "p1", Account: "a"}, t0)
			if err != nil || b.Rev != 1 {
				t.Fatalf("pick %+v %v", b, err)
			}
			if loads, err := s.CodexLiveBindLoads("", t0); err != nil || loads["p1\x00a"] != 1 {
				t.Fatalf("loads %v %v", loads, err)
			}
			moved, err := s.CompareSessionBind(corestore.SessionBind{WorkerID: "f/w1", Provider: "codex", Owner: "p1", Account: "b"}, b.Rev, t0)
			if err != nil || moved.Account != "b" || moved.Rev != 2 {
				t.Fatalf("compare-and-swap %+v %v", moved, err)
			}
			if again, _ := s.CompareSessionBind(corestore.SessionBind{WorkerID: "f/w1", Provider: "codex", Owner: "p1", Account: "c"}, b.Rev, t0); again.Account != "b" {
				t.Fatalf("a stale revision moved the bind: %+v", again)
			}
			if binds, _ := s.SessionBinds("f/w1"); len(binds) != 1 {
				t.Fatalf("binds %v", binds)
			}
			if ok, err := s.RevokeSessionCred("sc1", "admin", "test", t0); err != nil || !ok {
				t.Fatalf("revoke %v %v", ok, err)
			}
			if live, _ := s.SessionCredsForWorker("f/w1", t0); len(live) != 0 {
				t.Fatalf("revoked pass still live %v", live)
			}
		}},
		{"capacity catalog", func(t *testing.T, s credgate.Store) {
			cat := corestore.PlanCapacityCatalog{Mode: "shadow", Profiles: []corestore.PlanCapacityProfile{{
				Plan: "pro", Pool: "codex", Unit: "u", Basis: "measured", Source: "operator", Version: "v1",
				Confidence: "provisional", EffectiveFrom: t0, Windows: []corestore.PlanCapacityWindow{{Minutes: 300, Units: 10}}}}}
			rev, err := s.SetPlanCapacities(cat, 0, "admin", t0)
			if err != nil || rev.Revision != 1 {
				t.Fatalf("set %+v %v", rev, err)
			}
			if _, err := s.SetPlanCapacities(cat, 0, "admin", t0); !errors.Is(err, corestore.ErrCapacityConflict) {
				t.Fatalf("stale revision: %v", err)
			}
			if head, err := s.PlanCapacities(); err != nil || head.Revision != 1 || head.Catalog.Mode != "shadow" {
				t.Fatalf("head %+v %v", head, err)
			}
			if h, _ := s.PlanCapacityHistory(); len(h) != 1 {
				t.Fatalf("history %v", h)
			}
		}},
		{"ledger", func(t *testing.T, s credgate.Store) {
			for _, u := range []corestore.PoolUsage{
				{Principal: "p1", WorkerID: "f/w1", Provider: "claude", Model: "m", In: 10, Out: 5, CacheRead: 100, Requests: 1, At: t0},
				{Principal: "p1", Provider: "claude", Model: "m", In: 1, Requests: 1, At: t0.Add(time.Minute), Source: "bedrock"},
				{Principal: "svc:x", Tenant: "t1", Provider: "codex", In: 7, Requests: 1, At: t0},
			} {
				if err := s.AddPoolUsage(u); err != nil {
					t.Fatal(err)
				}
			}
			if err := s.AddPoolUsage(corestore.PoolUsage{Provider: "claude", In: 1, At: t0}); err == nil {
				t.Fatal("a row with no principal was filed")
			}
			if rows, err := s.PoolUsageFor("p1", t0.Add(-time.Hour), time.Time{}); err != nil || len(rows) != 2 {
				t.Fatalf("rows %v %v", rows, err)
			}
			if first, ok, err := s.PoolUsageFirst(); err != nil || !ok || !first.Equal(t0) {
				t.Fatalf("first %v %v %v", first, ok, err)
			}
			if last, err := s.PoolUsageLastAt("p1", t0.Add(-time.Hour)); err != nil || !last.Equal(t0.Add(time.Minute)) {
				t.Fatalf("last %v %v", last, err)
			}
			if by, _ := s.PoolUsageByWorker(t0.Add(-time.Hour)); by["f/w1"] != 15 {
				t.Fatalf("by worker %v", by)
			}
			if src, _ := s.PoolUsageBySource(t0.Add(-time.Hour)); len(src) != 2 {
				t.Fatalf("by source %v", src)
			}
			if pr, _ := s.PersonUsageSince("p1", t0.Add(-time.Hour)); len(pr) != 1 || pr[0].Tokens != 16 {
				t.Fatalf("person buckets %v", pr)
			}
			if pm, _ := s.PersonModelUsageSince("p1", t0.Add(-time.Hour)); len(pm) != 1 || pm[0].CacheRead != 100 {
				t.Fatalf("person models %v", pm)
			}
			if sm, _ := s.SourceModelUsageSince("bedrock", t0.Add(-time.Hour)); len(sm) != 1 || sm[0].In != 1 {
				t.Fatalf("source models %v", sm)
			}
			if sv, _ := s.SvcUsageSince("svc:x", "t1", t0.Add(-time.Hour), time.Time{}); len(sv) != 1 || sv[0].Tokens() != 7 {
				t.Fatalf("service rows %v", sv)
			}
			if org, err := s.OrgUsageSince("no-such-org", t0.Add(-time.Hour)); err != nil || len(org) != 0 {
				t.Fatalf("org rows %v %v", org, err)
			}
			if err := s.AddPersonUsage("p2", "claude", 3, 1, t0); err != nil {
				t.Fatal(err)
			}
			if pr, _ := s.PersonUsageSince("p2", t0.Add(-time.Hour)); len(pr) != 1 || pr[0].Tokens != 3 {
				t.Fatalf("person usage via the old writer %v", pr)
			}
		}},
		{"callers and keys", func(t *testing.T, s credgate.Store) {
			if _, err := s.CredgateCaller("hub"); !errors.Is(err, corestore.ErrNoCaller) {
				t.Fatalf("unknown caller: %v", err)
			}
			if err := s.AddCredgateCallerKey(corestore.CallerKey{Prefix: "aaaaaaaa", CallerID: "hub", SHA256: "h0", CreatedAt: t0}); !errors.Is(err, corestore.ErrNoCaller) {
				t.Fatalf("key for no caller: %v", err)
			}
			c := corestore.Caller{ID: "hub", Name: "hub", Subjects: []string{"p:*", "org:*"}, Scopes: []string{"proxy", "lease"},
				Tenants: []string{"t1"}, Budgets: []string{"7d=1000"}, Enabled: true}
			if err := s.PutCredgateCaller(c, t0); err != nil {
				t.Fatal(err)
			}
			c.Name = "the hub"
			if err := s.PutCredgateCaller(c, t0.Add(time.Hour)); err != nil {
				t.Fatal(err)
			}
			got, err := s.CredgateCaller("hub")
			if err != nil || got.Name != "the hub" || !got.CreatedAt.Equal(t0) || !got.UpdatedAt.Equal(t0.Add(time.Hour)) ||
				!reflect.DeepEqual(got.Subjects, c.Subjects) || got.Sources != nil || !reflect.DeepEqual(got.Budgets, c.Budgets) || !got.Enabled {
				t.Fatalf("caller %+v %v", got, err)
			}
			if all, _ := s.CredgateCallers(); len(all) != 1 {
				t.Fatalf("callers %v", all)
			}
			// the fallback column stays (no migration) and is deliberately
			// dead (⑤a: Caller.Fallback is gone): a write puts "", an older
			// row's value is read past and the next write clears it
			db := s.(*store.Store).DB()
			var fb string
			if err := db.QueryRow(`SELECT fallback FROM credgate_callers WHERE id = ?`, "hub").Scan(&fb); err != nil || fb != "" {
				t.Fatalf("the fallback column after a write: %q %v", fb, err)
			}
			if _, err := db.Exec(`UPDATE credgate_callers SET fallback = ? WHERE id = ?`, `{"on":true}`, "hub"); err != nil {
				t.Fatal(err)
			}
			if old, err := s.CredgateCaller("hub"); err != nil || !reflect.DeepEqual(*old, *got) {
				t.Fatalf("an older row's fallback was read: %+v %v", old, err)
			}
			if err := s.PutCredgateCaller(*got, t0.Add(time.Hour)); err != nil {
				t.Fatal(err)
			}
			if err := db.QueryRow(`SELECT fallback FROM credgate_callers WHERE id = ?`, "hub").Scan(&fb); err != nil || fb != "" {
				t.Fatalf("the fallback column after a rewrite: %q %v", fb, err)
			}
			exp := t0.Add(time.Minute)
			for i, k := range []corestore.CallerKey{
				{Prefix: "k1", CallerID: "hub", SHA256: "h1", CreatedAt: t0, ExpiresAt: &exp},
				{Prefix: "k2", CallerID: "hub", SHA256: "h2", CreatedAt: t0},
			} {
				if err := s.AddCredgateCallerKey(k); err != nil {
					t.Fatalf("key %d: %v", i, err)
				}
			}
			if err := s.AddCredgateCallerKey(corestore.CallerKey{Prefix: "k3", CallerID: "hub", SHA256: "h3", CreatedAt: t0}); !errors.Is(err, corestore.ErrCallerKeyLimit) {
				t.Fatalf("a third live key: %v", err)
			}
			// k1 has expired by then: a third may be minted
			if err := s.AddCredgateCallerKey(corestore.CallerKey{Prefix: "k3", CallerID: "hub", SHA256: "h3", CreatedAt: t0.Add(2 * time.Minute)}); err != nil {
				t.Fatalf("after expiry: %v", err)
			}
			k, err := s.CredgateCallerKeyBySHA("h2")
			if err != nil || k.Prefix != "k2" || !k.Live(t0) {
				t.Fatalf("by sha %+v %v", k, err)
			}
			if _, err := s.CredgateCallerKeyBySHA("nope"); !errors.Is(err, corestore.ErrNoCallerKey) {
				t.Fatalf("unknown key: %v", err)
			}
			if ok, err := s.RevokeCredgateCallerKey("k2", t0); err != nil || !ok {
				t.Fatalf("revoke %v %v", ok, err)
			}
			if ok, _ := s.RevokeCredgateCallerKey("k2", t0); ok {
				t.Fatal("revoked twice")
			}
			if k, _ := s.CredgateCallerKeyBySHA("h2"); k.Live(t0) {
				t.Fatalf("a revoked key is live: %+v", k)
			}
			if keys, _ := s.CredgateCallerKeys("hub"); len(keys) != 3 || keys[0].Prefix != "k1" {
				t.Fatalf("keys %v", keys)
			}
		}},
		{"pushed policies and budgets", func(t *testing.T, s credgate.Store) {
			for _, kind := range []struct {
				put  func(corestore.Doc) (bool, error)
				get  func(string) (*corestore.Doc, error)
				list func(string) ([]corestore.Doc, error)
				del  func(string, int64) (bool, error)
			}{
				{s.PutCredgatePolicy, s.CredgatePolicy, s.CredgatePolicies, s.DeleteCredgatePolicy},
				{s.PutCredgateBudget, s.CredgateBudget, s.CredgateBudgets, s.DeleteCredgateBudget},
			} {
				if d, err := kind.get("p:1"); err != nil || d != nil {
					t.Fatalf("none yet: %+v %v", d, err)
				}
				for _, step := range []struct {
					d       corestore.Doc
					applied bool
					err     error
				}{
					{corestore.Doc{Key: "p:1", Body: `{"v":1}`, Version: 1, UpdatedAt: t0}, true, nil},
					{corestore.Doc{Key: "p:1", Body: `{"v":1}`, Version: 1, UpdatedAt: t0}, false, nil}, // a retry
					{corestore.Doc{Key: "p:1", Body: `{"v":"x"}`, Version: 1, UpdatedAt: t0}, false, corestore.ErrStaleDoc},
					{corestore.Doc{Key: "p:1", Body: `{"v":2}`, Version: 2, UpdatedAt: t0}, true, nil},
					{corestore.Doc{Key: "p:1", Body: `{"v":0}`, Version: 1, UpdatedAt: t0}, false, corestore.ErrStaleDoc},
					{corestore.Doc{Key: "p:2", Body: `{}`, Version: 1, UpdatedAt: t0}, true, nil},
					{corestore.Doc{Key: "m:<machine>", Body: `{}`, Version: 1, UpdatedAt: t0}, true, nil},
				} {
					applied, err := kind.put(step.d)
					if applied != step.applied || !errors.Is(err, step.err) {
						t.Fatalf("put %+v: applied %v err %v, want %v %v", step.d, applied, err, step.applied, step.err)
					}
				}
				if d, err := kind.get("p:1"); err != nil || d.Version != 2 || d.Body != `{"v":2}` {
					t.Fatalf("stored %+v %v", d, err)
				}
				if l, _ := kind.list("p:"); len(l) != 2 || l[0].Key != "p:1" {
					t.Fatalf("prefix list %v", l)
				}
				if l, _ := kind.list(""); len(l) != 3 {
					t.Fatalf("whole list %v", l)
				}
				if ok, err := kind.del("p:1", 1); err != nil || ok {
					t.Fatalf("a drop older than the document deleted it: %v %v", ok, err)
				}
				if ok, err := kind.del("p:2", 1); err != nil || ok {
					t.Fatalf("a drop at the document's own version deleted it: %v %v", ok, err)
				}
				if ok, err := kind.del("p:2", 2); err != nil || !ok {
					t.Fatalf("delete %v %v", ok, err)
				}
				if ok, _ := kind.del("p:2", 2); ok {
					t.Fatal("deleted twice")
				}
				// The tombstone: a push no newer than the drop (a pass that read
				// before it) does not bring the document back; a newer one does.
				for _, v := range []int64{1, 2} {
					if applied, err := kind.put(corestore.Doc{Key: "p:2", Body: `{}`, Version: v, UpdatedAt: t0}); applied || !errors.Is(err, corestore.ErrStaleDoc) {
						t.Fatalf("a late push (version %d) revived a dropped document: %v %v", v, applied, err)
					}
				}
				if d, err := kind.get("p:2"); err != nil || d != nil {
					t.Fatalf("a tombstone is read: %+v %v", d, err)
				}
				if l, _ := kind.list(""); len(l) != 2 {
					t.Fatalf("a tombstone is listed: %v", l)
				}
				if applied, err := kind.put(corestore.Doc{Key: "p:2", Body: `{}`, Version: 3, UpdatedAt: t0}); !applied || err != nil {
					t.Fatalf("a newer push after the drop: %v %v", applied, err)
				}
				if ok, err := kind.del("p:2", 4); err != nil || !ok {
					t.Fatalf("delete again %v %v", ok, err)
				}
			}
			pol, err := credgate.TablePolicies(s).Policies("p:")
			if err != nil || !reflect.DeepEqual(pol, map[string]string{"p:1": `{"v":2}`}) {
				t.Fatalf("table policies %v %v", pol, err)
			}
			if body, ok, err := credgate.TableBudgets(s).Budget("m:<machine>"); err != nil || !ok || body != `{}` {
				t.Fatalf("table budget %q %v %v", body, ok, err)
			}
		}},
		{"events", func(t *testing.T, s credgate.Store) {
			var ids []int64
			for i, k := range []string{"audit", "alert", "creds_changed"} {
				id, err := s.AddCredgateEvent(corestore.Event{At: t0.Add(time.Duration(i) * 24 * time.Hour), Kind: k, Body: `{}`})
				if err != nil {
					t.Fatal(err)
				}
				ids = append(ids, id)
			}
			if !(ids[0] < ids[1] && ids[1] < ids[2]) {
				t.Fatalf("ids do not grow: %v", ids)
			}
			if ev, err := s.CredgateEventsAfter(ids[0], 0); err != nil || len(ev) != 2 || ev[0].Kind != "alert" {
				t.Fatalf("after %v %v", ev, err)
			}
			if ev, _ := s.CredgateEventsAfter(0, 1); len(ev) != 1 || ev[0].ID != ids[0] {
				t.Fatalf("limit %v", ev)
			}
			if n, err := s.PruneCredgateEvents(t0.Add(36 * time.Hour)); err != nil || n != 2 {
				t.Fatalf("prune %d %v", n, err)
			}
			if ev, _ := s.CredgateEventsAfter(0, 0); len(ev) != 1 || ev[0].ID != ids[2] {
				t.Fatalf("after prune %v", ev)
			}
		}},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) { c.run(t, openCoreStore(t)) })
	}
}

// The embedded policy and budget sources read fleet_settings exactly as the
// hub does today, keeping only their own keys.
func TestCredgateSettingsSources(t *testing.T) {
	st := storetest.OpenFleet(t)
	now := time.Date(2026, 12, 6, 8, 0, 0, 0, time.UTC)
	for k, v := range map[string]string{
		"fleet.cred_allow.node.<machine>": "a,b",
		"fleet.cred_policy.mode":          "strict",
		"pool.paused.acct":                "1",
		"fleet.svc.x.tenants":             "t1",
		"fleet.person_budget.p1":          "5h=1000",
		"fleet.org_budget.o1":             "week=9",
		"fleet.node_cap.<machine>":        "4", // neither
	} {
		if err := st.SetFleetSetting(k, v, now); err != nil {
			t.Fatal(err)
		}
	}
	pol, err := credgate.SettingsPolicies(st).Policies("")
	if err != nil {
		t.Fatal(err)
	}
	want := map[string]string{"fleet.cred_allow.node.<machine>": "a,b", "fleet.cred_policy.mode": "strict",
		"pool.paused.acct": "1", "fleet.svc.x.tenants": "t1"}
	if !reflect.DeepEqual(pol, want) {
		t.Fatalf("policies %v, want %v", pol, want)
	}
	if v, ok, _ := credgate.SettingsPolicies(st).Policy("fleet.node_cap.<machine>"); ok || v != "" {
		t.Fatalf("a non-policy key answered: %q", v)
	}
	b, err := credgate.SettingsBudgets(st).Budgets("fleet.person_budget.")
	if err != nil || !reflect.DeepEqual(b, map[string]string{"fleet.person_budget.p1": "5h=1000"}) {
		t.Fatalf("budgets %v %v", b, err)
	}
	if v, ok, _ := credgate.SettingsBudgets(st).Budget("fleet.org_budget.o1"); !ok || v != "week=9" {
		t.Fatalf("org budget %q %v", v, ok)
	}
}

// TestCredgateTombstonePrune (#5881 review round 5, F6): the core's Prune
// deletes tombstones dropped before its cut-off, in both document tables,
// and never a live document or a younger tombstone.
func TestCredgateTombstonePrune(t *testing.T) {
	s := storetest.OpenFleet(t)
	{
		t0 := time.Now()
		for _, d := range []corestore.Doc{{Key: "p:old", Body: `{}`, Version: 1, UpdatedAt: t0}, {Key: "p:live", Body: `{}`, Version: 1, UpdatedAt: t0}} {
			if _, err := s.PutCredgatePolicy(d); err != nil {
				t.Fatal(err)
			}
			if _, err := s.PutCredgateBudget(d); err != nil {
				t.Fatal(err)
			}
		}
		if _, err := s.DeleteCredgatePolicy("p:old", 2); err != nil {
			t.Fatal(err)
		}
		if _, err := s.DeleteCredgateBudget("p:old", 2); err != nil {
			t.Fatal(err)
		}
		if n, err := s.PruneCredgateTombstones(t0.Add(-time.Hour)); err != nil || n != 0 {
			t.Fatalf("a young tombstone pruned: %d %v", n, err)
		}
		if n, err := s.PruneCredgateTombstones(time.Now().Add(time.Second)); err != nil || n != 2 {
			t.Fatalf("pruned %d %v; want the two tombstones", n, err)
		}
		// the tombstone gone, a push at the old version lands again
		if applied, err := s.PutCredgatePolicy(corestore.Doc{Key: "p:old", Body: `{}`, Version: 1, UpdatedAt: t0}); !applied || err != nil {
			t.Fatalf("the tombstone is still there: %v %v", applied, err)
		}
		if d, _ := s.CredgatePolicy("p:live"); d == nil {
			t.Fatal("a live document was pruned")
		}
		if d, _ := s.CredgateBudget("p:live"); d == nil {
			t.Fatal("a live budget was pruned")
		}
	}
}

// TestCredgateDocTopIndexed (#5918 second review G-a): the highest version
// of a document table — read on every floor raise — has an index to come
// from, on both databases; on SQLite the plan is checked to use it.
func TestCredgateDocTopIndexed(t *testing.T) {
	st := storetest.OpenFleet(t)
	pg := os.Getenv("CCQUOTA_DB_URL") != ""
	for _, table := range []string{"credgate_policies", "credgate_budgets"} {
		idx := table + "_version"
		var n int
		q := `SELECT COUNT(*) FROM sqlite_master WHERE type = 'index' AND name = '` + idx + `'`
		if pg {
			q = `SELECT COUNT(*) FROM pg_indexes WHERE tablename = '` + table + `' AND indexname = '` + idx + `'`
		}
		if err := st.DB().QueryRow(q).Scan(&n); err != nil {
			t.Fatal(err)
		}
		if n != 1 {
			t.Fatalf("%s: no index %s", table, idx)
		}
		if pg {
			continue
		}
		rows, err := st.DB().Query(`EXPLAIN QUERY PLAN SELECT MAX(version) FROM ` + table)
		if err != nil {
			t.Fatal(err)
		}
		var plan []string
		for rows.Next() {
			var id, parent, notused int
			var detail string
			if err := rows.Scan(&id, &parent, &notused, &detail); err != nil {
				t.Fatal(err)
			}
			plan = append(plan, detail)
		}
		rows.Close()
		if p := strings.Join(plan, "; "); !strings.Contains(p, idx) {
			t.Fatalf("%s: MAX(version) plan %q uses no version index", table, p)
		}
	}
}

// TestCredgateDocFloorOffTheWriter (#5919 review): the floor read — on the
// hub's hot path — never queues behind the writer: with the write
// connection held, it still answers.
func TestCredgateDocFloorOffTheWriter(t *testing.T) {
	st := storetest.OpenFleet(t) // one writer connection on both databases
	if _, err := st.SetCredgateDocFloor("credgate_budgets", 7); err != nil {
		t.Fatal(err)
	}
	tx, err := st.DB().Begin() // the writer, held
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = tx.Rollback() }()
	got := make(chan int64, 1)
	go func() {
		f, _ := st.CredgateDocFloor("credgate_budgets")
		got <- f
	}()
	select {
	case f := <-got:
		if f != 7 {
			t.Fatalf("floor %d, want 7", f)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("the floor read queued behind the writer")
	}
}
