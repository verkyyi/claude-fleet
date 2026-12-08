package credgate

import (
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/model"
)

// P1 ③b's readings methods, directly on the embedded core.

func TestEmbedFileReadingsAndReadBookkeeping(t *testing.T) {
	// the column's words are the store's
	if ReadingByHub != store.LimitsSourceHub || ReadingByCore != store.LimitsSourceCore {
		t.Fatal("limit_snapshots.source words differ between the core and the store")
	}
	f := newFixture(t)
	at := time.Now().UTC().Truncate(time.Second)
	snap := &model.LimitsSnapshot{AccountUUID: "cid-1", EndpointID: "hub", ObservedAt: at, SevenDay: model.Window{Utilization: 42}}
	if err := f.core.FileLimits(snap, ReadingByCore); err != nil {
		t.Fatal(err)
	}
	if snap.Source != "" {
		t.Fatalf("the caller's snapshot was changed: %q", snap.Source)
	}
	got, err := f.st.LatestLimitsFrom("cid-1", "")
	if err != nil || got == nil || got.Source != ReadingByCore || got.SevenDay.Utilization != 42 {
		t.Fatal(got, err)
	}
	if err := f.core.FileLimits(&model.LimitsSnapshot{AccountUUID: "cid-2", ObservedAt: at}, ReadingByHub); err != nil {
		t.Fatal(err)
	}
	if got, _ := f.st.LatestLimitsFrom("cid-2", ""); got == nil || got.Source != ReadingByHub {
		t.Fatal(got)
	}
	q := model.QuotaSnapshot{Source: model.SourceCodex, AccountUUID: "cid-3", EndpointID: "hub", ProfileID: "hub", ObservedAt: at,
		Windows: []model.QuotaWindow{{ID: "codex:secondary", Minutes: 10080, UsedPercent: 9}}}
	if err := f.core.FileQuota(q); err != nil {
		t.Fatal(err)
	}
	// the Codex chooser reads the core's own rows now (no Hub.LatestQuota)
	if lq, err := f.st.LatestQuota("cid-3"); err != nil || lq == nil || lq.Windows[0].UsedPercent != 9 {
		t.Fatal(lq, err)
	}

	if r, err := f.core.QuotaRead("cid-1"); err != nil || r != nil {
		t.Fatal(r, err)
	}
	if err := f.core.NoteQuotaRead("cid-1", at, "upstream said no"); err != nil {
		t.Fatal(err)
	}
	if r, err := f.core.QuotaRead("cid-1"); err != nil || r == nil || !r.At.Equal(at) || r.Error != "upstream said no" {
		t.Fatal(r, err)
	}

	if cat, err := f.core.CapacityCatalog(); err != nil {
		t.Fatal(cat, err)
	}

	// no readings store: nothing filed, nothing read — never a panic
	bare := EmbedWith(Deps{Vault: f.core.(embedded).d.Vault, Store: f.core.(embedded).d.Store})
	if err := bare.FileLimits(snap, ReadingByCore); err == nil {
		t.Fatal("filed without a readings store")
	}
	if err := bare.FileQuota(q); err == nil {
		t.Fatal("filed without a readings store")
	}
}

func TestEmbedAcceptNodeReading(t *testing.T) {
	f := newFixture(t)
	now := time.Now().UTC().Truncate(time.Second)
	since := now.Add(-24 * time.Hour)
	f.put(t, PoolPrincipal, Claude, "p1")
	f.put(t, alice, Claude, "mine")
	f.put(t, PoolPrincipal, Claude, "mine")
	accept := func(person, account string, at time.Time) bool {
		t.Helper()
		_, _, ok := f.core.AcceptNodeReading(epA, person, Claude, account, at, since)
		return ok
	}
	// never leased to this endpoint: nothing filed
	if accept(alice, "p1", now) {
		t.Fatal("accepted a reading of an account never leased here")
	}
	for _, a := range []string{"p1", "mine"} {
		if err := f.core.Audit(CredAudit{At: now.Add(-time.Hour), Action: CredIssue, PrincipalID: alice, Provider: Claude, Account: a, EndpointID: epA}); err != nil {
			t.Fatal(err)
		}
	}
	c, id, ok := f.core.AcceptNodeReading(epA, alice, Claude, "p1", now, since)
	if !ok || c.Account != "p1" || c.PrincipalID != PoolPrincipal || id == "" || id != f.core.CredentialID(c) {
		t.Fatal(c, id, ok)
	}
	// the person's own source of the same name is not the pool's to read
	if accept(alice, "mine", now) || !accept("", "mine", now) {
		t.Fatal("own source shadowing")
	}
	// leased on another endpoint, or before since: nothing
	if _, _, ok := f.core.AcceptNodeReading("ep_other", alice, Claude, "p1", now, since); ok {
		t.Fatal("another endpoint")
	}
	if _, _, ok := f.core.AcceptNodeReading(epA, alice, Claude, "p1", now, now); ok {
		t.Fatal("a lease older than since")
	}
	// not a pool account, or an unknown one
	if accept(alice, "nope", now) {
		t.Fatal("unknown account")
	}
	// only a reading newer than the last one filed
	if err := f.core.NoteQuotaRead(id, now, ""); err != nil {
		t.Fatal(err)
	}
	if accept(alice, "p1", now) || accept(alice, "p1", now.Add(-time.Second)) || !accept(alice, "p1", now.Add(time.Second)) {
		t.Fatal("ordering against the last read")
	}
}
