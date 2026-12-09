package api

import (
	"errors"
	"fmt"
	"log"
	"os"
	"path/filepath"
	"strings"

	"github.com/verkyyi/claude-fleet/tokenledger/shared/release"
)

// Room for a release before it is taken (claude-fleet#5882, BREAK-IT
// hub-mirror-disk-full-loop).
//
// The store prunes old releases only after a new one has landed, so a store
// that cannot fit one more release can never free space by itself: on
// 2026-12-08 the home hub's mirror pulled the same ~6 GB from its upstream
// every ~7 minutes for 21 hours, each attempt dying on ENOSPC — 1.24 TB in a
// day. So before a mirror downloads anything it asks the filesystem the store
// is on: a release that does not fit makes room first — the oldest releases
// prune may remove, Keep or not (never the stable, one being built, one in use,
// one inside the rollback window) — and when even that is not enough nothing
// is downloaded and the error says how much is missing.

// releaseRoomSlack is kept free beyond the release itself (the manifest, the
// signature, the filesystem's own reserve rounding).
const releaseRoomSlack = 64 << 20

// releaseDiskStat reads the filesystem a path is on; a variable for the tests.
var releaseDiskStat = statBoxDisk

// errNoRoom: the release does not fit, even after pruning what may go.
var errNoRoom = errors.New("not enough free space in the release store")

// mirrorCache is where a mirror's artifacts download (release.Fetcher.Cache),
// inside the store so a finished one is hard-linked into its build; not a sha,
// so prune and every route pass it by. It holds only what the release being
// taken needs, and goes once that release is whole (claude-fleet#5882 ③).
const mirrorCache = ".mirror-cache"

// mirrorNeed is the bytes a mirror of m still writes: its tree and every
// artifact, less what the cache already holds of them (whole or in part).
func (rs *ReleaseStore) mirrorNeed(m *release.Manifest) int64 {
	cache := filepath.Join(rs.Dir, mirrorCache)
	n := m.Tree.Size
	for _, a := range m.Artifacts {
		have := int64(0)
		if st, err := os.Stat(filepath.Join(cache, a.SHA256)); err == nil && st.Size() == a.Size {
			have = a.Size
		} else if st, err := os.Stat(filepath.Join(cache, a.SHA256+".part")); err == nil && st.Size() <= a.Size {
			have = st.Size()
		}
		n += a.Size - have
	}
	return n
}

// trimMirrorCache removes from the cache everything m does not name — what an
// earlier release's attempt left — so the room it holds is the store's again.
func (rs *ReleaseStore) trimMirrorCache(m *release.Manifest) {
	cache := filepath.Join(rs.Dir, mirrorCache)
	ents, err := os.ReadDir(cache)
	if err != nil {
		return
	}
	want := map[string]bool{}
	for _, a := range m.Artifacts {
		want[a.SHA256], want[a.SHA256+".part"] = true, true
	}
	for _, e := range ents {
		if !want[e.Name()] {
			_ = os.RemoveAll(filepath.Join(cache, e.Name()))
		}
	}
}

// seedMirrorCache hard-links into the cache every artifact of m that a release
// already in the store carries (the same sha256, signed in that release's
// manifest): a release then costs its tree and its NEW artifacts, not every
// pinned installer again — the same Claude Code build is ~400 MB in each of
// several releases (claude-fleet#5882 ④). The fetcher still checks each digest
// before it places the file (a hard link again, so all builds share one
// inode). A filesystem without hard links (an object store) seeds nothing and
// the artifact downloads as before.
func (rs *ReleaseStore) seedMirrorCache(m *release.Manifest) int {
	cache := filepath.Join(rs.Dir, mirrorCache)
	want := map[string]release.Blob{}
	for _, a := range m.Artifacts {
		if _, err := os.Stat(filepath.Join(cache, a.SHA256)); err != nil {
			want[a.SHA256] = a
		}
	}
	n := 0
	for _, sha := range rs.all() {
		if len(want) == 0 {
			break
		}
		base, have := rs.dir(sha), rs.manifest(sha)
		if base == "" || have == nil {
			continue
		}
		for _, b := range have.Artifacts {
			a, ok := want[b.SHA256]
			if !ok || b.Size != a.Size || !release.ValidArtifact(b.Name) {
				continue
			}
			src := filepath.Join(base, release.ArtifactDir, b.Name)
			if st, err := os.Stat(src); err != nil || !st.Mode().IsRegular() || st.Size() != a.Size {
				continue
			}
			if err := os.MkdirAll(cache, 0o755); err != nil {
				return n
			}
			_ = os.Remove(filepath.Join(cache, a.SHA256+".part"))
			if os.Link(src, filepath.Join(cache, a.SHA256)) == nil {
				delete(want, a.SHA256)
				n++
			}
		}
	}
	return n
}

// makeRoom frees the store until need bytes (+ releaseRoomSlack) fit, removing
// the releases prune would remove first, oldest first, but past Keep; target
// is the release about to be taken (never removed). A store whose filesystem
// cannot be read is left alone and the mirror goes ahead (as before).
func (rs *ReleaseStore) makeRoom(need int64, target string) error {
	want := uint64(need) + releaseRoomSlack
	u, err := releaseDiskStat(rs.Dir)
	if err != nil || u.Total == 0 {
		return nil
	}
	if u.Avail >= want {
		return nil
	}
	order, keep := rs.pruneOrder()
	var freed []string
	for i := len(order) - 1; i >= 0 && u.Avail < want; i-- {
		sha := order[i]
		if keep[sha] || sha == target {
			continue
		}
		if err := os.RemoveAll(filepath.Join(rs.Dir, sha)); err != nil {
			log.Printf("fleet: release store: make room: remove %s: %v", short(sha), err)
			continue
		}
		freed = append(freed, short(sha))
		if u2, err := releaseDiskStat(rs.Dir); err == nil {
			u = u2
		}
	}
	if len(freed) > 0 {
		log.Printf("fleet: release store: removed %s to make room for %s (%s needed, %s free now)",
			strings.Join(freed, " "), short(target), gb(int64(want)), gb(int64(u.Avail)))
	}
	if u.Avail < want {
		return fmt.Errorf("%w: release %s needs %s, %s free on %s after pruning everything that may go — free the disk or raise it",
			errNoRoom, short(target), gb(int64(want)), gb(int64(u.Avail)), rs.Dir)
	}
	return nil
}

func gb(n int64) string { return fmt.Sprintf("%.1f GB", float64(n)/1e9) }
