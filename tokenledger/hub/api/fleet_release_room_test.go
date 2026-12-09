package api

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net/http"
	"net/http/httptest"
	"net/http/httputil"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/release"
)

// roomRig is an upstream rig whose self-hosted store sits on a fake disk where
// every release dir costs unit bytes of total, and whose upstream is behind a
// proxy that counts artifact downloads.
type roomRig struct {
	*upstreamRig
	artifacts *atomic.Int64
}

const roomUnit = 1 << 30

func newRoomRig(t *testing.T, total uint64) *roomRig {
	t.Helper()
	u := newUpstreamRig(t)
	n := new(atomic.Int64)
	up, _ := url.Parse(u.up.hub.URL)
	px := httputil.NewSingleHostReverseProxy(up)
	proxy := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if strings.Contains(r.URL.Path, "/"+release.ArtifactDir+"/") {
			n.Add(1)
		}
		px.ServeHTTP(w, r)
	}))
	t.Cleanup(proxy.Close)
	u.src.Upstream = proxy.URL
	prev := releaseDiskStat
	releaseDiskStat = func(p string) (boxDiskUsage, error) {
		used := uint64(len(u.down.all())) * roomUnit
		if used > total {
			used = total
		}
		return boxDiskUsage{Total: total, Avail: total - used}, nil
	}
	t.Cleanup(func() { releaseDiskStat = prev })
	return &roomRig{upstreamRig: u, artifacts: n}
}

// oldReleases lays n release dirs in the store (no build: what prune sees of
// an old, empty or half-pruned release).
func (r *roomRig) oldReleases(t *testing.T, n int) []string {
	t.Helper()
	var shas []string
	for i := 0; i < n; i++ {
		sha := fmt.Sprintf("%040x", 0x5882<<8+i)
		must(t, os.MkdirAll(filepath.Join(r.down.Dir, sha), 0o755))
		shas = append(shas, sha)
	}
	return shas
}

// claude-fleet#5882 ①: a store with no room left for the next release makes
// room first — removing the oldest releases prune may remove, past Keep — and
// only then downloads.
func TestUpstreamMirrorMakesRoomFirst(t *testing.T) {
	r := newRoomRig(t, 10*roomUnit)
	r.down.Keep = 100 // prune alone would keep every one
	old := r.oldReleases(t, 10)
	must(t, r.src.Refresh(context.Background()))
	if sha, on := r.down.PublishedStable(); !on || sha != shaA {
		t.Fatalf("after making room: stable %q published %v", sha, on)
	}
	gone := 0
	for _, sha := range old {
		if _, err := os.Stat(filepath.Join(r.down.Dir, sha)); errors.Is(err, os.ErrNotExist) {
			gone++
		}
	}
	if gone != 1 {
		t.Fatalf("%d old releases removed, want exactly the one the new release needed", gone)
	}
	if r.artifacts.Load() == 0 {
		t.Fatal("the mirror downloaded no artifact")
	}
}

// claude-fleet#5882 ①: when nothing may go (every old release in use) the
// mirror downloads nothing, leaves nothing behind and says how much is missing.
func TestUpstreamMirrorNoRoomDownloadsNothing(t *testing.T) {
	r := newRoomRig(t, 10*roomUnit)
	old := r.oldReleases(t, 10)
	r.down.InUse = func() []string { return old }
	err := r.src.Refresh(context.Background())
	if !errors.Is(err, errNoRoom) {
		t.Fatalf("Refresh = %v, want errNoRoom", err)
	}
	if n := r.artifacts.Load(); n != 0 {
		t.Fatalf("%d artifact downloads with no room for them", n)
	}
	if _, err := os.Stat(filepath.Join(r.down.Dir, shaA)); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("a release dir was left behind: %v", err)
	}
	for _, sha := range old {
		if _, err := os.Stat(filepath.Join(r.down.Dir, sha)); err != nil {
			t.Fatalf("an in-use release was removed: %v", err)
		}
	}
	if p := r.src.Problem(); !strings.Contains(p, "not enough free space") || !strings.Contains(p, "GB") {
		t.Fatalf("stable_problem %q does not say the store is out of room", p)
	}
}

// A filesystem that cannot be read leaves the mirror as it was.
func TestUpstreamMirrorRoomUnreadGoesAhead(t *testing.T) {
	r := newRoomRig(t, 10*roomUnit)
	releaseDiskStat = func(string) (boxDiskUsage, error) { return boxDiskUsage{}, errors.New("no statfs") }
	must(t, r.src.Refresh(context.Background()))
	if !r.down.Has(shaA) {
		t.Fatal("an unread disk stopped the mirror")
	}
}

// claude-fleet#5882 ②: a failed mirror backs off — doubling from the TTL,
// capped at upstreamBackoffMax — logs each failure with its reason, and a
// stable read inside the wait starts no new look; a success starts over.
func TestUpstreamMirrorBacksOff(t *testing.T) {
	for n, want := range map[int]time.Duration{1: 5 * time.Minute, 2: 10 * time.Minute, 3: 20 * time.Minute,
		5: 80 * time.Minute, 6: 2 * time.Hour, 40: 2 * time.Hour} {
		if got := upstreamBackoff(n, 5*time.Minute); got != want {
			t.Errorf("upstreamBackoff(%d) = %s, want %s", n, got, want)
		}
	}
	r := newRoomRig(t, 10*roomUnit)
	old := r.oldReleases(t, 10)
	r.down.InUse = func() []string { return old }
	r.down.Source = nil // the store's prune reads Commit, which would start a look of its own beside these
	var buf bytes.Buffer
	prev := log.Writer()
	log.SetOutput(&buf)
	t.Cleanup(func() { log.SetOutput(prev) })
	for i := 0; i < 3; i++ {
		if err := r.src.Refresh(context.Background()); err == nil {
			t.Fatal("a mirror with no room succeeded")
		}
	}
	r.src.mu.Lock()
	fails, wait := r.src.upFails, time.Until(r.src.upNext)
	r.src.at = time.Time{} // past the TTL: only the backoff holds the next look
	r.src.mu.Unlock()
	if fails != 3 || wait < 19*time.Minute || wait > 20*time.Minute {
		t.Fatalf("after 3 failures: %d in a row, next look in %s, want 3 and 20m", fails, wait)
	}
	if out := buf.String(); strings.Count(out, "upstream mirror failed") != 3 ||
		!strings.Contains(out, "3 in a row") || !strings.Contains(out, "not enough free space") {
		t.Fatalf("the log does not carry each failure and its reason:\n%s", out)
	}
	if p := r.src.Problem(); !strings.Contains(p, "3 failed in a row") || !strings.Contains(p, "next try in 20m") {
		t.Fatalf("stable_problem %q does not say how long it has failed", p)
	}
	r.src.Commit()
	r.src.mu.Lock()
	started := r.src.refreshing
	r.src.mu.Unlock()
	if started {
		t.Fatal("a stable read inside the backoff started a new mirror")
	}
	// room again: the next look lands and the count starts over
	r.down.InUse = nil
	must(t, r.src.Refresh(context.Background()))
	r.src.mu.Lock()
	fails, next := r.src.upFails, r.src.upNext
	r.src.mu.Unlock()
	if fails != 0 || !next.IsZero() || r.src.Problem() != "" || !strings.Contains(buf.String(), "works again after 3 failures") {
		t.Fatalf("after a success: %d failures, next %v, problem %q", fails, next, r.src.Problem())
	}
}

// claude-fleet#5882 ③: an attempt that dies half way keeps what it downloaded;
// the next one takes every finished artifact from the cache and resumes a
// half one with a Range request — and once the release is whole the cache goes.
func TestUpstreamMirrorResumesFromCache(t *testing.T) {
	u := newUpstreamRig(t)
	f := &release.Fetcher{Hub: u.up.hub.URL, Key: u.up.pub}
	m, _, _, err := f.Manifest(context.Background(), "stable")
	must(t, err)
	if len(m.Artifacts) < 2 {
		t.Fatalf("the rig's release has %d artifacts, want 2+", len(m.Artifacts))
	}
	last := m.Artifacts[len(m.Artifacts)-1]
	_, body := getBody(t, u.up.hub.URL+release.Path+shaA+"/"+release.ArtifactDir+"/"+last.Name)
	if int64(len(body)) != last.Size || last.Size < 2 {
		t.Fatalf("artifact %s: %d bytes, manifest says %d", last.Name, len(body), last.Size)
	}
	up, _ := url.Parse(u.up.hub.URL)
	px := httputil.NewSingleHostReverseProxy(up)
	var mu sync.Mutex
	fail := true
	got := map[string]int{}
	ranges := map[string]string{}
	proxy := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if i := strings.Index(r.URL.Path, "/"+release.ArtifactDir+"/"); i >= 0 {
			name := r.URL.Path[i+len(release.ArtifactDir)+2:]
			mu.Lock()
			got[name]++
			ranges[name] = r.Header.Get("Range")
			cut := fail && name == last.Name
			mu.Unlock()
			if cut {
				http.Error(w, "upstream hiccup", http.StatusServiceUnavailable)
				return
			}
		}
		px.ServeHTTP(w, r)
	}))
	t.Cleanup(proxy.Close)
	u.src.Upstream = proxy.URL
	u.down.Source = nil
	cache := filepath.Join(u.down.Dir, mirrorCache)
	// what an older release's attempt left in the cache
	must(t, os.MkdirAll(cache, 0o755))
	must(t, os.WriteFile(filepath.Join(cache, strings.Repeat("e", 64)+".part"), []byte("stale"), 0o644))

	if err := u.src.Refresh(context.Background()); err == nil {
		t.Fatal("the first attempt succeeded with the last artifact refused")
	}
	if _, err := os.Stat(filepath.Join(cache, strings.Repeat("e", 64)+".part")); !errors.Is(err, os.ErrNotExist) {
		t.Fatal("an older release's leftover stayed in the cache")
	}
	for _, a := range m.Artifacts[:len(m.Artifacts)-1] {
		if _, err := os.Stat(filepath.Join(cache, a.SHA256)); err != nil {
			t.Fatalf("finished artifact %s was not kept for the next attempt: %v", a.Name, err)
		}
	}
	// half of the last one is here (a cut connection)
	must(t, os.WriteFile(filepath.Join(cache, last.SHA256+".part"), []byte(body[:last.Size/2]), 0o644))
	mu.Lock()
	fail = false
	for k := range got {
		delete(got, k)
	}
	mu.Unlock()
	if need := u.down.mirrorNeed(m); need != m.Tree.Size+last.Size-last.Size/2 {
		t.Fatalf("mirrorNeed = %d, want the tree + the half not here (%d)", need, m.Tree.Size+last.Size-last.Size/2)
	}
	must(t, u.src.Refresh(context.Background()))
	if !u.down.Has(shaA) {
		t.Fatal("the second attempt did not land the release")
	}
	mu.Lock()
	defer mu.Unlock()
	for _, a := range m.Artifacts[:len(m.Artifacts)-1] {
		if got[a.Name] != 0 {
			t.Errorf("artifact %s downloaded again (%d) though it was in the cache", a.Name, got[a.Name])
		}
	}
	if want := fmt.Sprintf("bytes=%d-", last.Size/2); got[last.Name] != 1 || ranges[last.Name] != want {
		t.Errorf("artifact %s: %d requests, Range %q, want 1 resumed at %q", last.Name, got[last.Name], ranges[last.Name], want)
	}
	if _, err := os.Stat(cache); !errors.Is(err, os.ErrNotExist) {
		t.Errorf("the cache stayed after the release was whole: %v", err)
	}
}

// claude-fleet#5882 ③: a mirror build's .partial / .dl that a killed run left
// ages out with prune like a dead build; a fresh one (a mirror still running) stays.
func TestReleasePruneDropsStaleMirrorLeftovers(t *testing.T) {
	rs := &ReleaseStore{Dir: t.TempDir()}
	sha := fmt.Sprintf("%040x", 0x5882)
	old := fmt.Sprintf("b%d-%s", time.Now().Add(-time.Hour).Unix(), "0123456789ab")
	fresh := fmt.Sprintf("b%d-%s", time.Now().Unix(), "ba9876543210")
	for _, n := range []string{old + ".partial", old + ".dl", fresh + ".partial", fresh + ".dl"} {
		must(t, os.MkdirAll(filepath.Join(rs.Dir, sha, n, "artifacts"), 0o755))
	}
	rs.prune()
	for n, want := range map[string]bool{old + ".partial": false, old + ".dl": false, fresh + ".partial": true, fresh + ".dl": true} {
		_, err := os.Stat(filepath.Join(rs.Dir, sha, n))
		if (err == nil) != want {
			t.Errorf("%s kept=%v, want %v", n, err == nil, want)
		}
	}
}

// claude-fleet#5882 ⑤: the mirror failing in a row is said where people look —
// /version's stable_mirror at once, release_mirror_failing (pushed to the
// admins) from the third failure, its detail current while open — and cleared
// by the mirror that lands.
func TestUpstreamMirrorFailingAlert(t *testing.T) {
	h := newFleetHarness(t)
	s := h.srv
	var got notified
	s.Notify = got.take
	r := newRoomRig(t, 10*roomUnit)
	old := r.oldReleases(t, 10)
	r.down.InUse = func() []string { return old }
	r.down.Source = nil
	s.Stable = r.src
	now := time.Now()
	open := func() (string, bool) {
		raw, _, ok, err := s.Store.OpenFleetAlert(store.AlertReleaseMirrorFailing, r.src.Upstream)
		must(t, err)
		return raw, ok
	}
	fail := func() {
		if err := r.src.Refresh(context.Background()); err == nil {
			t.Fatal("a mirror with no room succeeded")
		}
		now = now.Add(nodeAlertTick)
		s.ReleaseMirrorTick(now)
	}
	fail()
	fail()
	if _, ok := open(); ok {
		t.Fatal("release_mirror_failing raised after two failures")
	}
	var v map[string]any
	_, body := getBody(t, h.http.URL+"/version")
	must(t, json.Unmarshal([]byte(body), &v))
	if m, _ := v["stable_mirror"].(map[string]any); m == nil || m["failures"] != float64(2) ||
		!strings.Contains(fmt.Sprint(m["reason"]), "not enough free space") {
		t.Fatalf("/version stable_mirror = %v, want 2 failures and the reason", v["stable_mirror"])
	}
	fail()
	raw, ok := open()
	if !ok || !strings.Contains(raw, `"failures":3`) || !strings.Contains(raw, "not enough free space") {
		t.Fatalf("after 3 failures: open %v detail %s", ok, raw)
	}
	fail()
	if raw, _ := open(); !strings.Contains(raw, `"failures":4`) {
		t.Fatalf("the open row's detail is not current: %s", raw)
	}
	s.AlertNotifyTick(now.Add(-time.Hour), now)
	if got.with(store.AlertReleaseMirrorFailing) != 1 || !strings.Contains(got.msgs[0], "not enough free space") {
		t.Fatalf("pushed %v; want one release_mirror_failing with the reason", got.msgs)
	}
	r.down.InUse = nil
	must(t, r.src.Refresh(context.Background()))
	s.ReleaseMirrorTick(now.Add(nodeAlertTick))
	if _, ok := open(); ok {
		t.Fatal("release_mirror_failing still open after a mirror landed")
	}
	_, body = getBody(t, h.http.URL+"/version")
	v = nil
	must(t, json.Unmarshal([]byte(body), &v))
	if _, ok := v["stable_mirror"]; ok {
		t.Fatalf("/version still says stable_mirror after a success: %v", v["stable_mirror"])
	}
}

// A hub that follows no upstream raises nothing and says no stable_mirror.
func TestUpstreamMirrorAlertOffAddsNothing(t *testing.T) {
	h := newFleetHarness(t)
	h.srv.ReleaseMirrorTick(time.Now())
	all, err := h.srv.Store.FleetAlerts(100)
	must(t, err)
	for _, a := range all {
		if a.Kind == store.AlertReleaseMirrorFailing {
			t.Fatal("release_mirror_failing raised with no upstream")
		}
	}
	_, body := getBody(t, h.http.URL+"/version")
	if strings.Contains(body, "stable_mirror") {
		t.Fatalf("/version carries stable_mirror with no upstream: %s", body)
	}
}

// claude-fleet#5882 ④: the next release's artifacts that a release already in
// the store carries are hard-linked, not downloaded again — two builds, one
// inode — so a release costs its tree and its new artifacts.
func TestUpstreamMirrorSharesArtifacts(t *testing.T) {
	r := newRoomRig(t, 100*roomUnit)
	r.down.Source = nil
	must(t, r.src.Refresh(context.Background()))
	first := r.artifacts.Load()
	if first == 0 || !r.down.Has(shaA) {
		t.Fatal("the first mirror took nothing")
	}
	r.up.g.mu.Lock()
	r.up.g.files[shaB+"/tokenledger/hub/go.mod"] = "module x\n"
	r.up.g.mu.Unlock()
	must(t, r.up.rs.promote(context.Background(), shaB))
	must(t, r.src.Refresh(context.Background()))
	if p := r.down.stable(); p.SHA != shaB {
		t.Fatalf("the second mirror did not land: %+v", p)
	}
	ma, mb := r.down.manifest(shaA), r.down.manifest(shaB)
	shared := 0
	for _, b := range mb.Artifacts {
		for _, a := range ma.Artifacts {
			if a.SHA256 != b.SHA256 {
				continue
			}
			sa, err1 := os.Stat(filepath.Join(r.down.dir(shaA), release.ArtifactDir, a.Name))
			sb, err2 := os.Stat(filepath.Join(r.down.dir(shaB), release.ArtifactDir, b.Name))
			if err1 != nil || err2 != nil || !os.SameFile(sa, sb) {
				t.Errorf("artifact %s is not one file in both builds (%v %v)", b.Name, err1, err2)
			}
			shared++
		}
	}
	if shared == 0 {
		t.Fatal("the rig's two releases share no artifact: the test proves nothing")
	}
	if got := r.artifacts.Load() - first; got != int64(len(mb.Artifacts)-shared) {
		t.Fatalf("the second mirror downloaded %d artifacts, want only the %d new ones", got, len(mb.Artifacts)-shared)
	}
	if _, err := os.Stat(filepath.Join(r.down.Dir, mirrorCache)); !errors.Is(err, os.ErrNotExist) {
		t.Fatal("the cache stayed after the release was whole")
	}
}
