package api

import (
	"encoding/json"
	"fmt"
	"log"
	"strconv"
	"strings"
	"time"
)

// A person's sessions WORKING at once (claude-fleet#5795): not how many are
// open — an idle session costs nothing once its pod sleeps — but how many
// have an agent turn running, counted across every machine of theirs (their
// pod and their peers) and held by the hub at every road that opens a session.
//
//	fleet.working_limits           = off (default) | trial=2,paid=4,member=0
//	fleet.working_limit.<principal> = <n>  (0 = no limit; "" = the class's)
//
// A person's class: admin (never held), paid (a live Tokenman plan), trial (a
// trial role, or fleet.member_limits naming an end), member (everyone else).
// 0 for a class holds nothing.
//
// Over the limit, an open is not refused outright: it takes its place in the
// person's line (store.AdmitWork) and is answered QUEUED (429)
// 「排队中（第 N 个）…」; the caller asks again with the same key and is let in
// when a slot frees and it is first. The hub keeps no refused write — what
// waits is the caller's ask. Off: nothing is read, nothing is written.
//
// How this sits beside the other limits (conf/fleet.conf.reference):
// FLEET_MACHINE_MAX_SESSIONS (a machine's OPEN sessions, the node's own),
// fleet.node_cap.<machine> (one login's OPEN sessions on one machine),
// fleet.member_limits.<pid> sessions= (a trial / paid person's OPEN sessions on
// the login a start lands on), schedule concurrent (a person's scheduled runs
// at once). This one is the only one counted across machines and the only one
// that counts work, not windows.

const (
	WorkingLimitsKey   = "fleet.working_limits"
	WorkingLimitPrefix = "fleet.working_limit."
	workingLimitMax    = 100
	codeQueued         = "QUEUED"
)

// WorkingLimits is the class table; Off holds nothing.
type WorkingLimits struct {
	Off                 bool
	Trial, Paid, Member int
}

func (l WorkingLimits) String() string {
	if l.Off {
		return "off"
	}
	return fmt.Sprintf("trial=%d,paid=%d,member=%d", l.Trial, l.Paid, l.Member)
}

// defaultWorkingLimits is what "on" without a number means: the operator's
// decision of 2026-12-03 (free / trial 2, paid 4; members as before).
var defaultWorkingLimits = WorkingLimits{Trial: 2, Paid: 4, Member: 0}

func parseWorkingCount(k, v string) (int, error) {
	n, err := strconv.Atoi(strings.TrimSpace(v))
	if err != nil || n < 0 || n > workingLimitMax {
		return 0, fmt.Errorf("%s is 0..%d (0 = no limit)", k, workingLimitMax)
	}
	return n, nil
}

// ParseWorkingLimits reads fleet.working_limits: off | on | trial=…,paid=…,member=…
// (a class left out keeps its default).
func ParseWorkingLimits(v string) (WorkingLimits, error) {
	v = strings.TrimSpace(v)
	switch strings.ToLower(v) {
	case "", "off", noneValue:
		return WorkingLimits{Off: true}, nil
	case "on":
		return defaultWorkingLimits, nil
	}
	l := defaultWorkingLimits
	fs, err := limitFields(v)
	if err != nil {
		return l, err
	}
	for _, f := range fs {
		n, err := parseWorkingCount(f[0], f[1])
		if err != nil {
			return l, err
		}
		switch f[0] {
		case "trial", "free":
			l.Trial = n
		case "paid":
			l.Paid = n
		case "member":
			l.Member = n
		default:
			return l, fmt.Errorf("%q: the classes are trial, paid, member", f[0])
		}
	}
	return l, nil
}

func init() {
	hubSettings[WorkingLimitsKey] = hubSetting{def: "off",
		help: "sessions a person may have WORKING at once, across all their machines (claude-fleet#5795): off, on (trial=2,paid=4,member=0), or trial=<n>,paid=<n>,member=<n> (0 = no limit); over it a new session waits in line (QUEUED). Per person: " + WorkingLimitPrefix + "<principal>",
		check: func(_ *Server, v string) (string, string) {
			l, err := ParseWorkingLimits(v)
			if err != nil {
				return "", WorkingLimitsKey + ": " + err.Error()
			}
			return l.String(), ""
		}}
}

// workingClass names pid's class for the limit table.
func (s *Server) workingClass(pid string, settings map[string]string, now time.Time) string {
	role, err := s.personRole(pid)
	if err != nil {
		log.Printf("fleet: working limit: role of %s: %v", pid, err)
	}
	if role == roleAdmin {
		return "admin"
	}
	if st, err := s.tmPlanState(pid, now); err == nil && st.PlanUntil != nil && st.PlanUntil.After(now) {
		return "paid"
	}
	if role == roleTrial {
		return "trial"
	}
	if l, ok := memberLimitsOf(settings, pid); ok && !l.Until.IsZero() {
		return "trial"
	}
	return "member"
}

// workingLimitOf is pid's limit: 0 = none (the switch off, an admin, a class
// or override of 0). class is what decided it ("override" for a person's own).
func (s *Server) workingLimitOf(pid string, settings map[string]string, now time.Time) (limit int, class string) {
	l, err := ParseWorkingLimits(settings[WorkingLimitsKey])
	if err != nil {
		log.Printf("fleet: %s: %v", WorkingLimitsKey, err)
		return 0, ""
	}
	if l.Off {
		return 0, ""
	}
	if v, ok := settings[WorkingLimitPrefix+pid]; ok && strings.TrimSpace(v) != "" {
		if n, err := parseWorkingCount(WorkingLimitPrefix+pid, v); err == nil {
			return n, "override"
		}
		log.Printf("fleet: %s%s: unreadable %q, the class's limit holds", WorkingLimitPrefix, pid, v)
	}
	switch class = s.workingClass(pid, settings, now); class {
	case "paid":
		return l.Paid, class
	case "trial":
		return l.Trial, class
	case "member":
		return l.Member, class
	}
	return 0, class
}

// workerWorking: a session with an agent turn running — the same word the pod
// roll reads as live work (podBusy), less a question waiting on its person
// (asking costs nothing until it is answered).
func workerWorking(w podWorker) bool {
	if w.AgentExited {
		return false
	}
	return w.State == "working" || w.State == "waiting" || w.State == "blocked"
}

// workingByPerson counts every person's working sessions off the fleets the
// hub last heard, skipping a machine that is lost. ok false: the roster could
// not be read.
func (s *Server) workingByPerson(now time.Time) (map[string]int, bool) {
	fleets, err := s.Store.Fleets()
	if err != nil {
		log.Printf("fleet: working limit: fleets: %v", err)
		return nil, false
	}
	nodes, err := s.Store.Nodes()
	if err != nil {
		log.Printf("fleet: working limit: nodes: %v", err)
		return nil, false
	}
	lost := map[string]bool{}
	for _, n := range nodes {
		if NodeStatus(n.LastHeartbeat, n.HeartbeatMS, now) == "lost" {
			lost[n.EndpointID] = true
		}
	}
	whose := map[[2]string]string{}
	out := map[string]int{}
	for _, f := range fleets {
		if !f.Present || lost[f.EndpointID] {
			continue
		}
		key := [2]string{f.Hostname, f.OSUser}
		pid, seen := whose[key]
		if !seen {
			pid, _ = s.Store.PrincipalForLogin(f.Hostname, f.OSUser)
			whose[key] = pid
		}
		if pid == "" {
			continue
		}
		var ws []podWorker
		_ = json.Unmarshal([]byte(f.WorkersJSON), &ws)
		for _, w := range ws {
			// a direct session is not one of the person's fleet sessions: a
			// start of theirs is never queued behind what they run at a shell
			if w.Kind != directSessionKind && workerWorking(w) {
				out[pid]++
			}
		}
	}
	return out, true
}

// workGate holds one session open for pid: nil lets it in; a QUEUED fault
// gives its place in the line. ref is the caller's own key — the same ref
// asked again keeps its place. Anything unreadable lets it in (logged): a
// gate that cannot see must not hold everyone.
func (s *Server) workGate(pid, ref, road, label string, now time.Time) error {
	if pid == "" || ref == "" {
		return nil
	}
	settings, err := s.Store.FleetSettings()
	if err != nil {
		log.Printf("fleet: working limit: settings: %v", err)
		return nil
	}
	if l, _ := ParseWorkingLimits(settings[WorkingLimitsKey]); l.Off {
		return nil
	}
	limit, _ := s.workingLimitOf(pid, settings, now)
	if limit <= 0 {
		return nil
	}
	counts, ok := s.workingByPerson(now)
	if !ok {
		return nil
	}
	working := counts[pid]
	if len(label) > 120 {
		label = label[:120]
	}
	t, err := s.Store.AdmitWork(pid, ref, road, label, limit, working, now)
	if err != nil {
		log.Printf("fleet: working limit: line of %s: %v", pid, err)
		return nil
	}
	if t.Admitted {
		return nil
	}
	return fault(codeQueued, queuedMessage(t.Position, limit, working))
}

func queuedMessage(position, limit, working int) string {
	return fmt.Sprintf("排队中（第 %d 个）：同时在干活的会话已到上限 %d 个（现在 %d 个在干活），空出一个就开始——用同一个请求再问一次即保住位置",
		position, limit, working)
}

// workGateLogin is workGate for a session opening on (host, login): its person
// is the login's.
func (s *Server) workGateLogin(host, login, ref, road, label string, now time.Time) error {
	pid, err := s.Store.PrincipalForLogin(host, login)
	if err != nil || pid == "" {
		return nil
	}
	return s.workGate(pid, ref, road, label, now)
}

// WorkingView is one person's working count for the operator's roster.
type WorkingView struct {
	Now    int    `json:"working_now"`
	Limit  int    `json:"working_limit"` // 0 = none
	Class  string `json:"working_class,omitempty"`
	Queued int    `json:"working_queued"`
}

// workingViews is every listed person's working count, limit and waiters;
// nil when the switch is off and nobody works (nothing to show).
func (s *Server) workingViews(pids []string, now time.Time) map[string]WorkingView {
	settings, err := s.Store.FleetSettings()
	if err != nil {
		return nil
	}
	counts, _ := s.workingByPerson(now)
	queued := map[string]int{}
	if lines, err := s.Store.WorkLine(now); err == nil {
		for _, e := range lines {
			if e.Admitted.IsZero() {
				queued[e.Principal]++
			}
		}
	}
	out := map[string]WorkingView{}
	for _, pid := range pids {
		limit, class := s.workingLimitOf(pid, settings, now)
		out[pid] = WorkingView{Now: counts[pid], Limit: limit, Class: class, Queued: queued[pid]}
	}
	return out
}

// workLineRef is a stable ref for an ask that carries no key of its own.
func workLineRef(parts ...string) string {
	return strings.Join(parts, "\x1f")
}
