package api

import (
	"encoding/json"
	"fmt"
	"log"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/control"
)

// A full cluster is said, never waited on in silence (claude-fleet#5793).
//
// On 2026-12-03 the AWS k3s box's one node had 96% of its CPU requested (22%
// used) and 17 people's pods sat Pending for up to five hours — «0/1 nodes are
// available: 1 Insufficient cpu» — while the hub, the people and the operator
// saw nothing: a pod that never starts never joins, and its person's page said
// «正在为你开家，通常一两分钟» the whole time. So:
//
//   - fleet-ops lists, beside its list of standing pods, every user pod the
//     scheduler left unplaced (ClusterReadings.Unschedulable: phase Pending,
//     PodScheduled False, reason Unschedulable — what ran out, "cpu" /
//     "memory" / "other", and since when).
//   - One waiting longer than clusterFullAfter raises cluster_full on that
//     cluster through the alerts every admin already hears (the notifier,
//     GET /v1/fleet/fleet_alerts); its detail names the pods, what ran out and
//     where the runbook is, and stays current while open; it clears once no pod
//     has waited that long.
//   - While it is open the hub makes nothing that would take the room a waiting
//     person needs: no new spare pod, and no automatic pod roll — a Recreate
//     roll gives its slot up and a waiting pod may take it (u-uhrd2v5y5s,
//     2026-12-03).
//   - A person whose pod waits is told so, on the page that would have said
//     «一两分钟» or «连不上»: their pod is queued for room, for how long, and
//     the operator has been told.
//
// An older fleet-ops sends no Unschedulable, so nothing is raised, held or
// said — byte for byte as before (TestClusterFullOffAddsNothing).

// clusterFullAfter is how long a pod may wait for a place before its cluster
// is full: a roll or a new pod finds room within seconds when there is room.
// A variable so tests can move it.
var clusterFullAfter = 5 * time.Minute

// clusterFullDetailPods bounds the pods one cluster_full detail names.
const clusterFullDetailPods = 50

// clusterFullRunbook is where the operator reads what to do.
const clusterFullRunbook = "deploy/aws/k3s-box/README.md «A full node»"

// clusterQueueBook is each cluster's last list of waiting pods, so a detail
// is rewritten only when the list changes. In memory only: the alert row is
// what every replica reads.
type clusterQueueBook struct {
	mu       sync.Mutex
	last     map[string]string // cluster → the detail last written
	rollHeld map[string]bool   // cluster → its rolls' hold was logged
}

// clusterFullDetail is cluster_full's detail.
type clusterFullDetail struct {
	Cluster     string              `json:"cluster"`
	Waiting     int                 `json:"waiting"`
	OldestSince time.Time           `json:"oldest_since"`
	Why         string              `json:"why"`
	Pods        []clusterFullPodRow `json:"pods"`
	AfterSecs   int                 `json:"after_secs"`
	Runbook     string              `json:"runbook"`
}

type clusterFullPodRow struct {
	Pod   string    `json:"pod"`
	Since time.Time `json:"since"`
	Why   string    `json:"why"`
}

// clusterPodsQueued takes one cluster's whole list of waiting pods (Listed
// was true) and raises, rewrites or clears its cluster_full.
func (s *Server) clusterPodsQueued(cluster string, queued []control.PodQueued, now time.Time) {
	if s.Store == nil {
		return
	}
	cluster = strings.ToLower(cluster)
	var rows []clusterFullPodRow
	whys := map[string]bool{}
	for _, q := range queued {
		pod := strings.ToLower(q.Pod)
		if !clusterReadingPodRE.MatchString(pod) || !q.Valid() {
			continue
		}
		since := time.Unix(q.Since, 0).UTC()
		if now.Sub(since) < clusterFullAfter {
			continue
		}
		rows = append(rows, clusterFullPodRow{Pod: pod, Since: since, Why: q.Why})
		for _, w := range strings.Split(q.Why, ",") {
			whys[w] = true
		}
	}
	b := &s.clusterQueue
	if len(rows) == 0 {
		b.mu.Lock()
		delete(b.last, cluster)
		delete(b.rollHeld, cluster)
		b.mu.Unlock()
		if cleared, err := s.Store.ClearFleetAlert(store.AlertClusterFull, cluster, now); err != nil {
			log.Printf("cluster %s: clear cluster_full: %v", cluster, err)
		} else if cleared {
			log.Printf("fleet alert cleared: cluster_full %s — no pod waits for a place", cluster)
		}
		return
	}
	sort.Slice(rows, func(i, j int) bool {
		if !rows[i].Since.Equal(rows[j].Since) {
			return rows[i].Since.Before(rows[j].Since)
		}
		return rows[i].Pod < rows[j].Pod
	})
	var ws []string
	for _, w := range []string{"cpu", "memory", "other"} {
		if whys[w] {
			ws = append(ws, w)
		}
	}
	d := clusterFullDetail{Cluster: cluster, Waiting: len(rows), OldestSince: rows[0].Since, Why: strings.Join(ws, ","),
		AfterSecs: int(clusterFullAfter / time.Second), Runbook: clusterFullRunbook}
	d.Pods = rows
	if len(d.Pods) > clusterFullDetailPods {
		d.Pods = d.Pods[:clusterFullDetailPods]
	}
	body, _ := json.Marshal(d)
	b.mu.Lock()
	same := b.last[cluster] == string(body)
	b.mu.Unlock()
	if same {
		return
	}
	raised, err := s.Store.RaiseFleetAlert(store.AlertClusterFull, cluster, string(body), now)
	if err != nil {
		log.Printf("cluster %s: raise cluster_full: %v", cluster, err)
		return
	}
	if raised {
		log.Printf("fleet alert: cluster_full %s — %d pod(s) waiting for a place (%s), the first since %s",
			cluster, d.Waiting, d.Why, d.OldestSince.Format(time.RFC3339))
	} else if _, err := s.Store.UpdateFleetAlertDetail(store.AlertClusterFull, cluster, string(body)); err != nil {
		log.Printf("cluster %s: update cluster_full: %v", cluster, err)
		return
	}
	b.mu.Lock()
	if b.last == nil {
		b.last = map[string]string{}
	}
	b.last[cluster] = string(body)
	b.mu.Unlock()
}

// clusterFull says cluster has an open cluster_full: a pod there waits for a
// place. False on any read error — the hub then behaves as before.
func (s *Server) clusterFull(cluster string) bool {
	if s.Store == nil {
		return false
	}
	_, _, ok, err := s.Store.OpenFleetAlert(store.AlertClusterFull, strings.ToLower(cluster))
	return err == nil && ok
}

// podQueuedWhy is what a person whose pod host waits for a place is told, or
// "" when it does not (or nothing says so).
func (s *Server) podQueuedWhy(host string, now time.Time) string {
	if s.Store == nil {
		return ""
	}
	pod := podKey(host)
	if !clusterReadingPodRE.MatchString(pod) {
		return ""
	}
	p, err := s.Store.ClusterPodOf(pod)
	if err != nil {
		return ""
	}
	raw, _, ok, err := s.Store.OpenFleetAlert(store.AlertClusterFull, strings.ToLower(p.Cluster))
	if err != nil || !ok {
		return ""
	}
	var d clusterFullDetail
	if json.Unmarshal([]byte(raw), &d) != nil {
		return ""
	}
	for _, r := range d.Pods {
		if r.Pod == pod {
			return fmt.Sprintf("你的机器 %s 在排队：集群资源不够了（%s），已经等了 %s；管理员已收到告警，腾出位置后会自动开起来",
				pod, clusterWhyWords(r.Why), waitWords(now.Sub(r.Since)))
		}
	}
	return ""
}

func clusterWhyWords(why string) string {
	switch why {
	case "cpu":
		return "CPU"
	case "memory":
		return "内存"
	case "cpu,memory":
		return "CPU 和内存"
	}
	return "没有可放的节点"
}

func waitWords(d time.Duration) string {
	if d < time.Hour {
		return fmt.Sprintf("%d 分钟", int(d/time.Minute))
	}
	return fmt.Sprintf("%d 小时 %d 分钟", int(d/time.Hour), int(d%time.Hour/time.Minute))
}

// clusterFullLine is the one line cluster_full says to the notifier.
func clusterFullLine(a store.FleetAlert) string {
	var d clusterFullDetail
	if json.Unmarshal([]byte(a.Detail), &d) != nil || d.Waiting == 0 {
		return ""
	}
	var names []string
	for i, r := range d.Pods {
		if i == 5 {
			names = append(names, "…")
			break
		}
		names = append(names, r.Pod)
	}
	mins := int(time.Since(d.OldestSince) / time.Minute)
	return fmt.Sprintf("集群 %s 满了：%d 个用户 pod 排不上（%s 不够），最早的已等 %d 分钟：%s。新备用 pod 与自动滚动先停；看 %s"+
		" · cluster %s is full: %d user pod(s) unschedulable (insufficient %s), the first for %d min — spares and automatic rolls held; see %s",
		d.Cluster, d.Waiting, d.Why, mins, strings.Join(names, " "), d.Runbook,
		d.Cluster, d.Waiting, d.Why, mins, d.Runbook)
}

// homeDownWhy is what a person whose home host is not connected is told: that
// its pod waits for a place, when it does, else the plain «连不上».
func (s *Server) homeDownWhy(host string) string {
	if why := s.podQueuedWhy(host, time.Now()); why != "" {
		return why
	}
	return "这台机器现在连不上"
}

// podRollHeldFull logs, once per episode, that cluster's rolls wait for room.
func (s *Server) podRollHeldFull(cluster string) {
	b := &s.clusterQueue
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.rollHeld == nil {
		b.rollHeld = map[string]bool{}
	}
	if !b.rollHeld[cluster] {
		b.rollHeld[cluster] = true
		log.Printf("fleet: pod roll: %s is full (cluster_full open) — rolls wait until no pod waits for a place", cluster)
	}
}
