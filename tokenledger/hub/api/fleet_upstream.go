package api

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"os"
	"path/filepath"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/release"
)

// A self-hosted hub follows ANOTHER hub's releases, not GitHub
// (claude-fleet#4847, EPIC #4839 C8).
//
// Where a hub's stable comes from, first that answers:
//
//	release   pushed to its own release store by the train (fleet_publish.go)
//	upstream  CCQUOTA_FLEET_UPSTREAM_HUB: that hub's signed stable, taken with
//	          the same protocol a client uses (fleet-release-fetch.py,
//	          release.Fetcher) and kept whole in this store — its manifest,
//	          signature, tree and artifacts, byte for byte
//	github    only when CCQUOTA_FLEET_STABLE_REPO names a repo (set by hand)
//	image     none of them: the client packed into this build
//
// Trust: nothing the upstream says is taken on its word. The manifest must
// verify against this store's anchor — CCQUOTA_FLEET_RELEASE_ROOT, the
// upstream's /v1/fleet/release/key copied once by the operator — through the
// commit's key chain and every revocation, the tree and each artifact against
// the digests it signs. So a mirroring store holds no signing key of its own
// (TrainSigned): it serves the upstream's signature, never its own. A release
// only ever moves forward (a higher seq than this store's stable).
//
// When: lazily, like the GitHub lookup it replaces — a /version (or any
// stable read) past StableSource's TTL starts ONE look in the background; no
// new loop, no new service. A look that finds the upstream on this store's
// stable already does nothing more.

// /version's stable_source: where the stable this hub hands out comes from.
const (
	stableSrcRelease  = "release"
	stableSrcUpstream = "upstream"
	stableSrcGitHub   = "github"
	stableSrcImage    = "image"
)

// upstreamMirrorTime bounds one mirror (a release's artifacts are hundreds of MB).
const upstreamMirrorTime = releaseBuildTime

// errUpstreamBehind: the upstream's stable is not past this store's.
var errUpstreamBehind = errors.New("upstream is not ahead")

// MirrorStable takes hub's stable into this store and makes it stable here;
// it returns the sha this store's stable is on afterwards.
func (rs *ReleaseStore) MirrorStable(ctx context.Context, hub string) (string, error) {
	if !rs.TrainSigned() {
		return "", errors.New("a hub that signs its own releases does not mirror another's — unset CCQUOTA_FLEET_RELEASE_KEY")
	}
	anchor := rs.anchor()
	if anchor == nil {
		return "", errors.New("no CCQUOTA_FLEET_RELEASE_ROOT to check the upstream's releases against")
	}
	// artifacts land in one cache that outlives a failed attempt: the next one
	// resumes each from where it stopped, never from zero (claude-fleet#5882 ③)
	f := &release.Fetcher{Hub: hub, Key: anchor, Client: rs.Client, Cache: filepath.Join(rs.Dir, mirrorCache)}
	m, _, _, err := f.Manifest(ctx, "stable")
	if err != nil {
		return rs.stable().SHA, fmt.Errorf("upstream %s: %w", hub, err)
	}
	rs.promoteMu.Lock()
	defer rs.promoteMu.Unlock()
	cur := rs.stable()
	if cur.SHA == m.SHA && rs.Has(m.SHA) {
		return cur.SHA, rs.markPublished(m.SHA)
	}
	if cur.SHA != "" && m.Seq <= cur.Seq {
		return cur.SHA, fmt.Errorf("upstream %s: stable %s is #%d, this hub's %s is #%d: %w",
			hub, short(m.SHA), m.Seq, short(cur.SHA), cur.Seq, errUpstreamBehind)
	}
	shaDir := filepath.Join(rs.Dir, m.SHA)
	id := newBuildID(time.Now())
	if have := rs.manifest(m.SHA); !rs.Has(m.SHA) || have == nil || have.Seq != m.Seq {
		// room first, never a download that cannot land (claude-fleet#5882)
		rs.trimMirrorCache(m)
		if n := rs.seedMirrorCache(m); n > 0 {
			log.Printf("fleet: release %s: %d of %d artifacts shared with releases already here", short(m.SHA), n, len(m.Artifacts))
		}
		if err := rs.makeRoom(rs.mirrorNeed(m), m.SHA); err != nil {
			return cur.SHA, fmt.Errorf("upstream %s: release %s: %w", hub, short(m.SHA), err)
		}
		if err := os.MkdirAll(shaDir, 0o755); err != nil {
			return cur.SHA, err
		}
		if _, err := f.Mirror(ctx, m.SHA, filepath.Join(shaDir, id)); err != nil {
			_ = os.Remove(shaDir) // only when empty: no bare <sha>/ per failed attempt
			return cur.SHA, fmt.Errorf("upstream %s: release %s: %w", hub, short(m.SHA), err)
		}
		if err := replaceFile(filepath.Join(shaDir, releaseCurrent), ".current-"+id, []byte(id+"\n")); err != nil {
			return cur.SHA, err
		}
		// whole: the build holds every artifact (hard links), the cache is spent
		_ = os.RemoveAll(filepath.Join(rs.Dir, mirrorCache))
	}
	if err := rs.markPublished(m.SHA); err != nil {
		return cur.SHA, err
	}
	if err := rs.movePointer(m.SHA, m.Seq); err != nil {
		return cur.SHA, err
	}
	log.Printf("fleet: release %s (#%d) taken from upstream %s", short(m.SHA), m.Seq, hub)
	return m.SHA, nil
}

// upstreamBackoffMax caps the wait between two failed mirrors
// (claude-fleet#5882): doubling from the TTL — 5, 10, 20, 40, 80 minutes, then
// every two hours — so a mirror that cannot land costs a few attempts a day, not
// one every TTL. A success, or a hub restart, starts over.
const upstreamBackoffMax = 2 * time.Hour

// upstreamBackoff is the wait after the n-th failure in a row (n ≥ 1).
func upstreamBackoff(n int, base time.Duration) time.Duration {
	d := base
	for i := 1; i < n && d < upstreamBackoffMax; i++ {
		d *= 2
	}
	return min(d, upstreamBackoffMax)
}

// refreshUpstream is Refresh for a source that follows an upstream hub. Every
// failure is logged with its reason, how many in a row and when the next look
// is; the next look waits upstreamBackoff (claude-fleet#5882 ②).
func (s *StableSource) refreshUpstream(ctx context.Context) error {
	mr, ok := s.Local.(stableMirror)
	if !ok {
		return errors.New("CCQUOTA_FLEET_UPSTREAM_HUB needs a release store")
	}
	_, err := mr.MirrorStable(ctx, s.Upstream)
	now := time.Now()
	s.mu.Lock()
	s.at, s.problem = now, ""
	if err != nil && !errors.Is(err, errUpstreamBehind) {
		s.upFails++
		if s.upFails == 1 {
			s.upSince = now
		}
		wait := upstreamBackoff(s.upFails, s.ttl())
		s.upNext = now.Add(wait)
		s.upWhy = err.Error()
		s.problem = fmt.Sprintf("cannot take stable from the upstream hub (%d failed in a row since %s, next try in %s): %s",
			s.upFails, s.upSince.UTC().Format(time.RFC3339), wait, err.Error())
		log.Printf("fleet: upstream mirror failed (%d in a row since %s, next try in %s): %v",
			s.upFails, s.upSince.UTC().Format(time.RFC3339), wait, err)
	} else {
		if s.upFails > 0 {
			log.Printf("fleet: upstream mirror works again after %d failures since %s", s.upFails, s.upSince.UTC().Format(time.RFC3339))
		}
		s.upFails, s.upSince, s.upNext, s.upWhy = 0, time.Time{}, time.Time{}, ""
	}
	s.mu.Unlock()
	if errors.Is(err, errUpstreamBehind) {
		return nil
	}
	return err
}

// MirrorFailing: the upstream mirror's failures in a row (0 = the last look
// worked, or none failed yet), since when, when the next look is, and why the
// last one failed (claude-fleet#5882 ⑤).
func (s *StableSource) MirrorFailing() (n int, since, next time.Time, why string) {
	if s == nil || s.Upstream == "" {
		return 0, time.Time{}, time.Time{}, ""
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.upFails, s.upSince, s.upNext, s.upWhy
}

// releaseMirrorAlertAfter: failures in a row before release_mirror_failing is
// raised — one or two are a hiccup the backoff absorbs; three (~35 minutes in)
// are a store or a link someone must look at.
const releaseMirrorAlertAfter = 3

// releaseMirrorDetail is release_mirror_failing's detail.
type releaseMirrorDetail struct {
	Upstream string    `json:"upstream"`
	Failures int       `json:"failures"`
	Since    time.Time `json:"since"`
	NextTry  time.Time `json:"next_try"`
	Reason   string    `json:"reason"`
}

// ReleaseMirrorTick raises release_mirror_failing once the upstream mirror has
// failed releaseMirrorAlertAfter times in a row (its detail kept current while
// open) and clears it once a mirror lands. No upstream ⇒ nothing.
func (s *Server) ReleaseMirrorTick(now time.Time) {
	if s.Store == nil || s.Stable == nil || s.Stable.Upstream == "" {
		return
	}
	up := s.Stable.Upstream
	n, since, next, why := s.Stable.MirrorFailing()
	if n < releaseMirrorAlertAfter {
		if n == 0 {
			if cleared, err := s.Store.ClearFleetAlert(store.AlertReleaseMirrorFailing, up, now); err == nil && cleared {
				log.Printf("fleet alert cleared: %s — %s", store.AlertReleaseMirrorFailing, up)
			}
		}
		return
	}
	b, _ := json.Marshal(releaseMirrorDetail{Upstream: up, Failures: n, Since: since.UTC(), NextTry: next.UTC(), Reason: why})
	raised, err := s.Store.RaiseFleetAlert(store.AlertReleaseMirrorFailing, up, string(b), now)
	switch {
	case err != nil:
		log.Printf("fleet alerts: raise %s: %v", store.AlertReleaseMirrorFailing, err)
	case raised:
		log.Printf("fleet alert: %s — %d in a row since %s: %s", store.AlertReleaseMirrorFailing, n, since.UTC().Format(time.RFC3339), why)
	default:
		_, _ = s.Store.UpdateFleetAlertDetail(store.AlertReleaseMirrorFailing, up, string(b))
	}
}

// releaseMirrorLine is release_mirror_failing's line in the pushed message.
func releaseMirrorLine(a store.FleetAlert) string {
	var d releaseMirrorDetail
	if json.Unmarshal([]byte(a.Detail), &d) != nil || d.Failures == 0 {
		return ""
	}
	return fmt.Sprintf("从 %s 拿 stable 连续失败 %d 次（自 %s 起）· mirror from %s failed %d in a row since %s: %s",
		d.Upstream, d.Failures, d.Since.Format(time.RFC3339), d.Upstream, d.Failures, d.Since.Format(time.RFC3339), d.Reason)
}

// stableMirror is the release store, for a source that follows an upstream.
type stableMirror interface {
	MirrorStable(ctx context.Context, hub string) (string, error)
}
