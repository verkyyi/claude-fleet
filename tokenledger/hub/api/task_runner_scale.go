package api

import (
	"context"
	"log"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/shared/control"
)

// Scale to zero (docs/dev/TASK-RUNNER.md «Scale to zero»): with
// fleet.task_runner.autoscale = on and fleet.task_runner.cluster naming the
// cluster, the hub keeps the shared runner's Deployment (tokenman-runner) at 1
// replica while turns are queued or running and puts it back to 0 once nothing
// has been queued or running for fleet.task_runner.idle_minutes. Both moves are
// cluster tickets (wake-task-runner / sleep-task-runner): the provisioner
// scales that one Deployment's scale subresource and nothing else. Off (the
// default), or no cluster: the operator's replicas, untouched.
//
// Only the aws pool sleeps: RunnerDemand counts turns not placed on ack, and
// the mainland runner (tokenman-runner-ack, its own namespace in the ACK
// cluster, which the provisioner there may not scale) keeps the operator's
// replicas — its spot node runs either way. While the aws runner sleeps its
// light engine still counts (runnerLightLive), so a light turn waits for the
// wake instead of being moved to full.
const (
	TaskRunnerAutoscaleKey = "fleet.task_runner.autoscale"
	TaskRunnerIdleMinsKey  = "fleet.task_runner.idle_minutes"
	// taskRunnerScaleResend: a ticket that failed, or a wake while turns
	// still wait (the runner restarting, an operator's scale), is sent again
	// after this long — never more often.
	taskRunnerScaleResend = 2 * time.Minute
	// runnerScaledLightLookback: how far back a light-capable aws runner
	// counts while the hub scales it to zero (runnerLightLive) — a runner
	// asleep for a night is still the one a wake brings back.
	runnerScaledLightLookback = 7 * 24 * time.Hour
)

func init() {
	taskRunnerSettingKeys[TaskRunnerAutoscaleKey] = true
	taskRunnerSettingKeys[TaskRunnerIdleMinsKey] = true
	hubSettings[TaskRunnerAutoscaleKey] = hubSetting{def: "off",
		help: "the hub scales the shared task runner (tokenman-runner in " + TaskRunnerClusterKey + ") to 1 while turns are queued or running and to 0 after " + TaskRunnerIdleMinsKey + " idle: off (default: the operator's replicas) · on",
		check: func(_ *Server, v string) (string, string) {
			switch v = strings.ToLower(strings.TrimSpace(v)); v {
			case "off", "on":
				return v, ""
			}
			return "", TaskRunnerAutoscaleKey + " is off or on"
		}}
	hubSettings[TaskRunnerIdleMinsKey] = hubSetting{def: "10",
		help:  "minutes with nothing queued or running before the hub puts the shared task runner to 0 replicas (1–240)",
		check: intSettingCheck(TaskRunnerIdleMinsKey, 1, 240)}
}

// runnerScaleBook is this replica's word on the runner's replicas: what it
// last made them (state "" = it does not know — after a start or a leader
// change), when it last saw work, and its last ticket.
type runnerScaleBook struct {
	mu       sync.Mutex
	state    string // "", "awake", "asleep"
	lastBusy time.Time
	asked    time.Time
	askedOp  string
}

// taskRunnerAutoscale is the cluster to scale in and the idle time before a
// sleep; ok false when the hub does not scale the runner.
func (s *Server) taskRunnerAutoscale() (cluster string, idle time.Duration, ok bool) {
	if s.taskRunnerMode() == "off" || strings.ToLower(strings.TrimSpace(s.setting(TaskRunnerAutoscaleKey))) != "on" {
		return "", 0, false
	}
	cluster = strings.TrimSpace(s.setting(TaskRunnerClusterKey))
	if cluster == "" || s.accountKey == nil || s.Store == nil {
		return "", 0, false
	}
	mins, err := strconv.Atoi(strings.TrimSpace(s.setting(TaskRunnerIdleMinsKey)))
	if err != nil || mins < 1 {
		mins = 10
	}
	return cluster, time.Duration(mins) * time.Minute, true
}

// taskRunnerScaleStep looks at the queue once and sends the one ticket it
// calls for, if any: a wake while turns are queued (any replica — a new turn
// is not kept waiting for the leader's tick), a sleep once idle long enough
// (the leader only). It returns the op sent ("" = none).
func (s *Server) taskRunnerScaleStep(now time.Time, leader bool) string {
	cluster, idle, ok := s.taskRunnerAutoscale()
	if !ok {
		return ""
	}
	queued, running, err := s.Store.RunnerDemand()
	if err != nil {
		log.Printf("task runner: scale: demand: %v", err)
		return ""
	}
	b := &s.runnerScale
	b.mu.Lock()
	if queued+running > 0 || b.lastBusy.IsZero() {
		// work now, or a fresh start: the idle clock runs from here
		b.lastBusy = now
	}
	op := ""
	switch {
	case queued > 0 && (b.state != "awake" || now.Sub(b.asked) >= taskRunnerScaleResend):
		op = control.ClusterWakeTaskRunner
	case leader && queued+running == 0 && b.state != "asleep" && now.Sub(b.lastBusy) >= idle:
		op = control.ClusterSleepTaskRunner
	}
	if op == "" || (op == b.askedOp && now.Sub(b.asked) < taskRunnerScaleResend) {
		b.mu.Unlock()
		return ""
	}
	b.asked, b.askedOp = now, op
	b.mu.Unlock()

	ctx, cancel := context.WithTimeout(context.Background(), time.Minute)
	defer cancel()
	res, err := s.clusterOp(ctx, cluster, control.ClusterTicket{Op: op})
	why := "ok"
	if err != nil || res.RC != 0 {
		why = clusterOpWhy(res, err)
		log.Printf("task runner: %s (%s): ticket: %s — sent again in %s", op, cluster, why, taskRunnerScaleResend)
	} else {
		log.Printf("task runner: %s (%s): %s (queued %d, running %d)", op, cluster, res.Line, queued, running)
		b.mu.Lock()
		if op == control.ClusterWakeTaskRunner {
			b.state = "awake"
		} else {
			b.state = "asleep"
		}
		b.mu.Unlock()
	}
	_ = s.Store.FleetAudit("hub", "task.runner.scale", cluster, why, op, now)
	return op
}

// taskRunnerNudge wakes the runner for a turn just queued, off the caller's path.
func (s *Server) taskRunnerNudge() {
	if _, _, ok := s.taskRunnerAutoscale(); ok {
		go s.taskRunnerScaleStep(time.Now(), false)
	}
}
