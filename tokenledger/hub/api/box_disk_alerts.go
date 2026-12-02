package api

import (
	"encoding/json"
	"fmt"
	"log"
	"os"
	"strings"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// The box's disk, before the kubelet evicts (BREAK-IT box-disk-near-eviction).
//
// On the AWS box (deploy/aws) the hub, the control services and every
// person's pod share ONE root filesystem: the hub's release store and each
// pod's home are local-path volumes on it, and so are the kubelet's nodefs and
// containerd's images (its imagefs). On 2026-11-26 the release store filled
// it, the kubelet set DiskPressure and evicted every pod, the hub with them.
// The kubelet's default hard thresholds are nodefs.available < 10% and
// imagefs.available < 15% — with one filesystem for both, eviction starts at
// 85% used. So the hub reads that filesystem through a path on it
// (CCQUOTA_BOX_DISK_PATH — /releases there, a local-path claim, so statfs
// answers for the box's disk) and raises, through the alerts every admin
// already hears:
//
//   - box_disk_high at boxDiskWarnPct (75%) used — 10 points of room left;
//   - box_disk_full at boxDiskPagePct (80%) used — 5 points, about one
//     release or two pods' homes, before the first eviction.
//
// One alert per episode: RaiseFleetAlert keeps the open row, and a row is
// cleared only once use is boxDiskClearGap (2 points) under its line, so a
// disk sitting on the line does not raise and clear every tick. The two are
// separate kinds so the quiet window of the first never mutes the second.
// Unset path ⇒ nothing read, nothing raised: every other hub as before.

const (
	boxDiskWarnPct  = 75.0
	boxDiskPagePct  = 80.0
	boxDiskClearGap = 2.0
	boxDiskSubject  = "box"
)

// boxDiskUsage is one statfs: bytes and inodes, total and available to an
// unprivileged writer (what the kubelet's *.available reads).
type boxDiskUsage struct {
	Total, Avail uint64
	Files, Ffree uint64
}

// boxDiskStat reads the filesystem path is on; a variable for the tests.
var boxDiskStat = statBoxDisk

// BoxDiskPathFromEnv reads CCQUOTA_BOX_DISK_PATH ("" = no box disk alarm).
func BoxDiskPathFromEnv() string { return strings.TrimSpace(os.Getenv("CCQUOTA_BOX_DISK_PATH")) }

// boxDiskDetail is box_disk_*'s detail.
type boxDiskDetail struct {
	Path       string  `json:"path"`
	UsedPct    float64 `json:"used_pct"`
	FreeGB     float64 `json:"free_gb"`
	TotalGB    float64 `json:"total_gb"`
	InodesUsed float64 `json:"inodes_used_pct,omitempty"`
	LinePct    float64 `json:"line_pct"`
	EvictPct   float64 `json:"evict_pct"`
}

// BoxDiskTick raises or clears box_disk_high / box_disk_full at now.
func (s *Server) BoxDiskTick(now time.Time) {
	if s.Store == nil || s.BoxDiskPath == "" {
		return
	}
	u, err := boxDiskStat(s.BoxDiskPath)
	if err != nil || u.Total == 0 {
		log.Printf("fleet alerts: box disk %s unread: %v", s.BoxDiskPath, err)
		return
	}
	used := 100 * float64(u.Total-u.Avail) / float64(u.Total)
	d := boxDiskDetail{Path: s.BoxDiskPath, UsedPct: round1(used),
		FreeGB: round1(float64(u.Avail) / 1e9), TotalGB: round1(float64(u.Total) / 1e9), EvictPct: 85}
	if u.Files > 0 {
		d.InodesUsed = round1(100 * float64(u.Files-u.Ffree) / float64(u.Files))
	}
	for _, l := range []struct {
		kind string
		pct  float64
	}{{store.AlertBoxDiskHigh, boxDiskWarnPct}, {store.AlertBoxDiskFull, boxDiskPagePct}} {
		switch {
		case used >= l.pct:
			d.LinePct = l.pct
			b, _ := json.Marshal(d)
			if raised, err := s.Store.RaiseFleetAlert(l.kind, boxDiskSubject, string(b), now); err != nil {
				log.Printf("fleet alerts: raise %s: %v", l.kind, err)
			} else if raised {
				log.Printf("fleet alert: %s — %s %.1f%% used (%.1f GB free), line %.0f%%, the kubelet evicts at 85%%",
					l.kind, s.BoxDiskPath, used, d.FreeGB, l.pct)
			}
		case used < l.pct-boxDiskClearGap:
			if cleared, err := s.Store.ClearFleetAlert(l.kind, boxDiskSubject, now); err == nil && cleared {
				log.Printf("fleet alert cleared: %s — %s %.1f%% used", l.kind, s.BoxDiskPath, used)
			}
		}
	}
}

func round1(f float64) float64 { return float64(int64(f*10+0.5)) / 10 }

// boxDiskLine is box_disk_*'s line in the pushed message.
func boxDiskLine(a store.FleetAlert) string {
	var d boxDiskDetail
	if json.Unmarshal([]byte(a.Detail), &d) != nil || d.TotalGB == 0 {
		return ""
	}
	return fmt.Sprintf("盒子根盘已用 %.1f%%，剩 %.1f GB；85%% 起 kubelet 驱逐 · box disk %.1f%% used, %.1f GB free; the kubelet evicts at 85%% — deploy/aws/README.md «Box disk»",
		d.UsedPct, d.FreeGB, d.UsedPct, d.FreeGB)
}
