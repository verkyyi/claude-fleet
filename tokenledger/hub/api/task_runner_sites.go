package api

import (
	"fmt"
	"log"
	"strings"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// Runner sites (docs/dev/TASK-RUNNER.md «Sites»): runners in two pools — aws
// (the AWS k3s cluster: Claude and Codex) and ack (the Shenzhen ACK cluster:
// Codex ONLY). A task names where it wants to run — site auto · cn · global on
// session_new and schedules — and the hub places each queued turn in one pool;
// a runner takes only its own pool's turns.
//
// The hard rule — Claude never runs inside ACK — is the hub's, not the
// runner's or a manifest's: a runner is ack when it says so OR its service
// principal is listed in fleet.task_runner.ack_runners (a lying ack token
// still gets no Claude); a Claude turn is never placed on ack (refused at the
// argument, at the store's insert and follow-up, and in the claim's own
// UPDATE); and a turn an ack claim returned that is not Codex is put back,
// never handed out.
//
//	fleet.task_runner.sites            aws (default) · aws,ack — ack off ⇒ every turn waits in aws
//	fleet.task_runner.cn_wait_seconds  how long a cn turn waits for a live ack runner before aws (default 60)
//	fleet.task_runner.ack_live_minutes an ack runner that claimed within this is live (default 5; auto uses it)
//	fleet.task_runner.ack_runners      svc principals that are ack whatever they say (comma-separated)

const (
	TaskRunnerSitesKey      = "fleet.task_runner.sites"
	TaskRunnerCNWaitKey     = "fleet.task_runner.cn_wait_seconds"
	TaskRunnerAckLiveKey    = "fleet.task_runner.ack_live_minutes"
	TaskRunnerAckRunnersKey = "fleet.task_runner.ack_runners"

	runnerSiteAuto   = "auto"
	runnerSiteCN     = "cn"
	runnerSiteGlobal = "global"
)

func init() {
	for _, k := range []string{TaskRunnerSitesKey, TaskRunnerCNWaitKey, TaskRunnerAckLiveKey, TaskRunnerAckRunnersKey} {
		taskRunnerSettingKeys[k] = true
	}
	hubSettings[TaskRunnerSitesKey] = hubSetting{def: "aws",
		help: "the task runner's pools: aws (default; every turn runs in the AWS cluster) · aws,ack (Codex turns may run on the Shenzhen ACK runners; Claude never does)",
		check: func(_ *Server, v string) (string, string) {
			switch v = strings.ReplaceAll(strings.ToLower(strings.TrimSpace(v)), " ", ""); v {
			case "aws":
				return v, ""
			case "aws,ack", "ack,aws":
				return "aws,ack", ""
			}
			return "", TaskRunnerSitesKey + " is aws or aws,ack"
		}}
	hubSettings[TaskRunnerCNWaitKey] = hubSetting{def: "60",
		help:  "seconds a site=cn task waits for a live ack runner before it runs in aws instead (10–3600)",
		check: intSettingCheck(TaskRunnerCNWaitKey, 10, 3600)}
	hubSettings[TaskRunnerAckLiveKey] = hubSetting{def: "5",
		help:  "an ack runner that claimed within this many minutes is live: site=auto Codex tasks go to ack only then (1–60)",
		check: intSettingCheck(TaskRunnerAckLiveKey, 1, 60)}
	hubSettings[TaskRunnerAckRunnersKey] = hubSetting{def: "",
		help: "service principals (svc:<name>, comma-separated) whose runners are ack whatever they report — never handed a Claude task",
		check: func(_ *Server, v string) (string, string) {
			var out []string
			for _, p := range strings.Split(v, ",") {
				if p = strings.TrimSpace(p); p == "" {
					continue
				}
				if !strings.HasPrefix(p, "svc:") || !runnerIDRE.MatchString(strings.TrimPrefix(p, "svc:")) {
					return "", TaskRunnerAckRunnersKey + " is a comma-separated list of svc:<name>"
				}
				out = append(out, p)
			}
			return strings.Join(out, ","), ""
		}}
}

// parseRunnerSite reads a task's site argument for agent: auto (default) ·
// cn · global. cn is Codex only — Claude never runs in the mainland pool.
func parseRunnerSite(v any, agent string) (string, error) {
	if v == nil {
		return runnerSiteAuto, nil
	}
	sv, ok := v.(string)
	if !ok {
		return "", fault("INVALID_ARGUMENT", "site is auto, cn or global")
	}
	switch sv = strings.ToLower(strings.TrimSpace(sv)); sv {
	case "", runnerSiteAuto:
		return runnerSiteAuto, nil
	case runnerSiteGlobal:
		return sv, nil
	case runnerSiteCN:
		if agent != "codex" {
			return "", fault("INVALID_ARGUMENT", "site cn runs Codex only (Claude never runs in the mainland cluster); use agent codex, or site auto / global")
		}
		return sv, nil
	}
	return "", fault("INVALID_ARGUMENT", "site is auto, cn or global")
}

// runnerACKOn says whether the ack pool is on (fleet.task_runner.sites).
func (s *Server) runnerACKOn() bool {
	return strings.Contains(s.setting(TaskRunnerSitesKey), store.RunnerSiteACK)
}

// runnerPlace is the pool a new turn of agent asked for site waits in, and a
// note for the task when the answer is not what was asked.
func (s *Server) runnerPlace(agent, site string, now time.Time) (string, string) {
	if agent != "codex" {
		return store.RunnerSiteAWS, "" // the hard rule: Claude only in aws
	}
	switch site {
	case runnerSiteGlobal:
		return store.RunnerSiteAWS, ""
	case runnerSiteCN:
		if !s.runnerACKOn() {
			return store.RunnerSiteAWS, "site cn: the mainland runners are not on here; this task runs in the global cluster"
		}
		return store.RunnerSiteACK, ""
	}
	if !s.runnerACKOn() {
		return store.RunnerSiteAWS, ""
	}
	live := time.Duration(s.taskRunnerInt(TaskRunnerAckLiveKey, 5)) * time.Minute
	if ok, err := s.Store.RunnerSiteLive(store.RunnerSiteACK, agent, now.Add(-live)); err == nil && ok {
		return store.RunnerSiteACK, ""
	}
	return store.RunnerSiteAWS, ""
}

// runnerSiteOf is a claiming runner's pool: ack when it says ack or its
// principal is listed in fleet.task_runner.ack_runners; else aws.
func (s *Server) runnerSiteOf(principal, said string) string {
	if said == store.RunnerSiteACK {
		return store.RunnerSiteACK
	}
	for _, p := range strings.Split(s.setting(TaskRunnerAckRunnersKey), ",") {
		if strings.TrimSpace(p) == principal {
			return store.RunnerSiteACK
		}
	}
	return store.RunnerSiteAWS
}

// runnerClaimAgents is what a runner of site may be handed out of what it
// said it runs (nil = both): an ack runner Codex only, whatever it says.
func runnerClaimAgents(site string, said []string) ([]string, error) {
	var out []string
	for _, a := range said {
		switch a = strings.ToLower(strings.TrimSpace(a)); a {
		case "claude", "codex":
			if site == store.RunnerSiteACK && a != "codex" {
				continue
			}
			out = append(out, a)
		default:
			return nil, fmt.Errorf("agents is a list of claude, codex")
		}
	}
	if len(said) == 0 {
		if site == store.RunnerSiteACK {
			return []string{"codex"}, nil
		}
		return nil, nil
	}
	return out, nil
}

// runnerSitesSweep moves a queued turn out of ack when no ack runner can take
// it: the pool switched off (at once), or none live for cn_wait_seconds since
// it was placed there — it runs in aws, and the task's events say so.
func (s *Server) runnerSitesSweep(now time.Time) bool {
	queued, err := s.Store.RunnerTasksIn(store.RunnerQueued)
	if err != nil {
		log.Printf("task runner: sites sweep: %v", err)
		return false
	}
	on := s.runnerACKOn()
	wait := time.Duration(s.taskRunnerInt(TaskRunnerCNWaitKey, 60)) * time.Second
	live := false
	if on {
		live, _ = s.Store.RunnerSiteLive(store.RunnerSiteACK, "codex", now.Add(-wait))
	}
	changed := false
	for _, t := range queued {
		if t.Pool() != store.RunnerSiteACK {
			continue
		}
		var why string
		switch {
		case !on:
			why = "the mainland runners were switched off"
		case live:
			continue
		case t.PlacedAt != nil && now.Sub(*t.PlacedAt) < wait:
			continue
		default:
			why = fmt.Sprintf("no mainland runner answered within %d s", int(wait.Seconds()))
		}
		if ok, err := s.Store.PlaceRunnerTask(t.ID, store.RunnerSiteACK, store.RunnerSiteAWS, now); err != nil || !ok {
			continue
		}
		_ = s.Store.AddRunnerEvents([]store.RunnerEvent{{TaskID: t.ID, Turn: t.Turn, Role: "system", Kind: "note",
			Text: why + "; this turn runs in the global cluster instead"}}, now)
		_ = s.Store.FleetAudit("hub", "task.runner.site.fallback", t.Ref(), "aws", why, now)
		changed = true
	}
	return changed
}

// runnerSiteWord is a pool as a person reads it: cn (the mainland runners) or global.
func runnerSiteWord(pool string) string {
	if pool == store.RunnerSiteACK {
		return runnerSiteCN
	}
	return runnerSiteGlobal
}
