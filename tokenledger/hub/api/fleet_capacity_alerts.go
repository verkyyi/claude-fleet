package api

import (
	"encoding/json"
	"fmt"
	"log"
	"sync"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/control"
)

// Capacity the operator hears about (claude-fleet T1692). From 2026-12-04 to
// 12-06 one machine said ready=false (a stray fleet's repo had no checkout),
// auto placement passed it over every time, everything piled onto the other
// one, and when that filled up two tasks were refused NO_ELIGIBLE_NODE. Nobody
// heard any of it until a person asked. Two alerts join the table, both pushed through
// AlertNotifyTick like the rest:
//
//   - node_not_ready: a live login (fresh heartbeat, not in maintenance, not
//     a client) whose heartbeat has said ready=false for longer than
//     notReadyAfter. Subject its endpoint. The clock is this replica's
//     memory, so a hub restart starts it over, which only makes it later.
//   - no_eligible_node: an auto placement found no machine able to take the
//     start. Subject "hub"; cleared by the next auto placement that lands.

const (
	notReadyAfter       = 30 * time.Minute
	noEligibleSubject   = "hub"
	capacityDetailRunes = 300
)

type notReadyBook struct {
	mu    sync.Mutex
	since map[string]time.Time
}

// seen records endpoint's verdict at now and returns how long it has been
// not ready (0 = ready, or first seen not ready just now).
func (b *notReadyBook) seen(endpoint string, notReady bool, now time.Time) time.Duration {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.since == nil {
		b.since = map[string]time.Time{}
	}
	if !notReady {
		delete(b.since, endpoint)
		return 0
	}
	t, ok := b.since[endpoint]
	if !ok {
		b.since[endpoint] = now
		return 0
	}
	return now.Sub(t)
}

func (b *notReadyBook) forget(keep map[string]bool) {
	b.mu.Lock()
	defer b.mu.Unlock()
	for ep := range b.since {
		if !keep[ep] {
			delete(b.since, ep)
		}
	}
}

type nodeNotReadyDetail struct {
	Hostname  string    `json:"hostname"`
	OSUser    string    `json:"os_user"`
	Why       string    `json:"why"`
	Since     time.Time `json:"since"`
	AfterSecs int       `json:"after_secs"`
}

// NodeNotReadyTick raises node_not_ready for every live login (watched: the
// node sweep's fresh beats) out of placement longer than notReadyAfter, and
// clears it for every other one.
func (s *Server) NodeNotReadyTick(watched map[string]bool, now time.Time) {
	if s.Store == nil {
		return
	}
	nodes, err := s.Store.Nodes()
	if err != nil {
		log.Printf("fleet alerts: not ready: read nodes: %v", err)
		return
	}
	settings, _ := s.Store.FleetSettings()
	live := map[string]bool{}
	for _, n := range nodes {
		if !watched[n.EndpointID] || NodeStatus(n.LastHeartbeat, n.HeartbeatMS, now) == "lost" {
			continue
		}
		if _, ok := maintenanceOf(n.Hostname, settings); ok {
			continue
		}
		if s.endpointRole(n.EndpointID) == store.NodeRoleClient {
			continue
		}
		var hb control.Heartbeat
		_ = json.Unmarshal([]byte(n.StatusJSON), &hb)
		notReady := hb.Ready != nil && !*hb.Ready
		live[n.EndpointID] = notReady
		held := s.notReady.seen(n.EndpointID, notReady, now)
		if !notReady || held <= notReadyAfter {
			continue
		}
		d := nodeNotReadyDetail{Hostname: n.Hostname, OSUser: n.OSUser, Why: truncate(hb.NotReady, capacityDetailRunes),
			Since: now.Add(-held).UTC(), AfterSecs: int(notReadyAfter / time.Second)}
		b, _ := json.Marshal(d)
		if raised, err := s.Store.RaiseFleetAlert(store.AlertNodeNotReady, n.EndpointID, string(b), now); err != nil {
			log.Printf("fleet alerts: raise node_not_ready %s: %v", n.EndpointID, err)
		} else if raised {
			log.Printf("fleet alert: node_not_ready %s@%s — not ready for %s: %s",
				n.OSUser, nodeLabel(n.Hostname), held.Round(time.Minute), hb.NotReady)
		}
	}
	keep := map[string]bool{}
	for ep, nr := range live {
		if nr {
			keep[ep] = true
		}
	}
	s.notReady.forget(keep)
	open, err := s.Store.FleetAlerts(0)
	if err != nil {
		return
	}
	for _, a := range open {
		if a.Kind != store.AlertNodeNotReady || a.ClearedAt != nil || keep[a.Subject] {
			continue
		}
		if cleared, err := s.Store.ClearFleetAlert(store.AlertNodeNotReady, a.Subject, now); err == nil && cleared {
			log.Printf("fleet alert cleared: node_not_ready %s", a.Subject)
		}
	}
}

type noEligibleDetail struct {
	Repo string `json:"repo,omitempty"`
	Why  string `json:"why"`
}

// noEligibleAlert raises no_eligible_node: an auto placement had nowhere to go.
func (s *Server) noEligibleAlert(repo, why string, now time.Time) {
	if s.Store == nil {
		return
	}
	b, _ := json.Marshal(noEligibleDetail{Repo: repo, Why: truncate(why, capacityDetailRunes)})
	if raised, err := s.Store.RaiseFleetAlert(store.AlertNoEligibleNode, noEligibleSubject, string(b), now); err != nil {
		log.Printf("fleet alerts: raise no_eligible_node: %v", err)
	} else if raised {
		log.Printf("fleet alert: no_eligible_node — %s", why)
	}
}

// noEligibleClear clears it: an auto placement found a machine.
func (s *Server) noEligibleClear(now time.Time) {
	if s.Store == nil {
		return
	}
	if cleared, err := s.Store.ClearFleetAlert(store.AlertNoEligibleNode, noEligibleSubject, now); err == nil && cleared {
		log.Printf("fleet alert cleared: no_eligible_node — an auto placement landed")
	}
}

// capacityAlertLine is the pushed message's own line for the two.
func capacityAlertLine(a store.FleetAlert) string {
	switch a.Kind {
	case store.AlertNodeNotReady:
		var d nodeNotReadyDetail
		if json.Unmarshal([]byte(a.Detail), &d) != nil {
			return ""
		}
		mins := int(a.RaisedAt.Sub(d.Since) / time.Minute)
		return fmt.Sprintf("%s@%s 已 %d 分钟不接新会话（not ready: %s）· takes no new session for %d min — 在那台机器上跑 fleet doctor 看 placement 行",
			d.OSUser, nodeLabel(d.Hostname), mins, d.Why, mins)
	case store.AlertNoEligibleNode:
		var d noEligibleDetail
		if json.Unmarshal([]byte(a.Detail), &d) != nil {
			return ""
		}
		return "新会话无处可放 · nowhere to place a new session：" + truncate(oneLine(d.Why), alertNotifyDetailRunes)
	}
	return ""
}
