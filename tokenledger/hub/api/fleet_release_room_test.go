package api

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"net/http/httputil"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"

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
