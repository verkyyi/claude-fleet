package api

import (
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"strings"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/schedule"
)

// Schedules on the shared task runner (docs/dev/TASK-RUNNER.md «Schedules»).
//
// A person routed to the runner (fleet.task_runner.<person>=on under
// fleet.task_runner=on) has their schedules bound to the runner's endpoint
// instead of their pod's: the hub is then the clock — each due occurrence is
// admitted through the same store call a node's daemon uses (the same daily
// starts, runs at once and hourly minimum) and becomes a runner task; the
// task's end finishes the run and queues the same WeChat / LivePage notices.
// Their pod is never woken for it (podSchedulesDue only wakes for a schedule
// bound to a pod), and a pod still holding the old definition is refused at
// admit. A person no longer routed has their schedules put back on their pod.

const (
	taskRunnerScheduleLogin = "runner"
	// taskRunnerScheduleLate is how far back the hub still starts an occurrence
	// it missed (a restart, a leader change); the admission window is DueSlot's.
	taskRunnerScheduleLate = 30 * time.Minute
	taskRunnerScheduleIdem = "schedule:"
)

// Keep revoked profiles pending on the cloud service. Never silently install
// them on a node, or mark them synced again just because routing is on.
func (s *Server) runnerProfileReady(row store.Schedule, routed bool) bool {
	if row.Spec.Profile == "" {
		return true
	}
	if !row.Spec.Enabled || row.Spec.Deleted {
		if !routed {
			_ = s.Store.ScheduleSynced(row, "synced", "", "{}")
		}
		return routed
	}
	if routed {
		if _, _, err := s.runtimeProfileFor(row.Owner, row.Spec.Profile); err == nil {
			return true
		}
	}
	_ = s.Store.ScheduleSynced(row, "pending", "cloud profile needs attention", "{}")
	return false
}

// runnerScheduleInstall takes the install of row when it belongs on the runner
// (bound there, or unbound and its owner routed): it binds and marks it
// synced, and says true. A runner-bound row whose owner is no longer routed is
// unbound and handed back (false) for the pod's install road.
func (s *Server) runnerScheduleInstall(row *store.Schedule) bool {
	routed := s.taskRunnerFor(row.Owner)
	if !s.runnerProfileReady(*row, routed) {
		return true
	}
	switch {
	case row.Endpoint == taskRunnerEndpoint && routed:
	case row.Endpoint == taskRunnerEndpoint:
		if s.Store.MoveSchedule(*row, taskRunnerEndpoint, "", "", "", "pending") == nil {
			row.Endpoint, row.Hostname, row.Login = "", "", ""
		}
		return false
	case row.Endpoint == "" && routed:
		if s.Store.MoveSchedule(*row, "", taskRunnerEndpoint, taskRunnerMachine, taskRunnerScheduleLogin, "pending") != nil {
			return true // moved or edited meanwhile: the next pass sees it
		}
		row.Endpoint, row.Hostname, row.Login = taskRunnerEndpoint, taskRunnerMachine, taskRunnerScheduleLogin
	default:
		return false
	}
	_ = s.Store.ScheduleSynced(*row, "synced", "", `{"runner":true}`)
	return true
}

// taskRunnerSchedules is one pass of the hub's scheduler for runner-bound
// schedules (the leader's, every runner tick): bind, start what is due,
// finish what ended.
func (s *Server) taskRunnerSchedules(now time.Time) {
	if s.Store == nil {
		return
	}
	on := s.taskRunnerRouting()
	// a routed person's schedules still on a pod move to the runner
	if on {
		if settings, err := s.Store.FleetSettings(); err == nil {
			mode := s.taskRunnerMode()
			var rows []store.Schedule
			if mode == "all" {
				// everyone is routed but the people named =off: every
				// schedule on a person's pod is a candidate
				rows, _ = s.Store.PodSchedules()
			} else {
				for k, v := range settings {
					pid, ok := taskRunnerPersonKey(k)
					if !ok || !strings.EqualFold(strings.TrimSpace(v), "on") {
						continue
					}
					mine, err := s.Store.Schedules(pid)
					if err != nil {
						continue
					}
					rows = append(rows, mine...)
				}
			}
			for _, row := range rows {
				if row.Endpoint == taskRunnerEndpoint || row.Endpoint == "" || !taskRunnerRoutedBy(mode, row.Owner, settings) {
					continue // "" is the install loop's (runnerScheduleInstall)
				}
				if s.Store.MoveSchedule(row, row.Endpoint, taskRunnerEndpoint, taskRunnerMachine, taskRunnerScheduleLogin, "synced") == nil {
					_ = s.Store.FleetAudit("hub", "schedule.runner.bind", row.Spec.ID, row.Owner, row.Hostname, now)
				}
			}
		}
	}
	rows, err := s.Store.SchedulesOn(taskRunnerEndpoint)
	if err != nil {
		log.Printf("task runner: schedules: %v", err)
		return
	}
	if on {
		s.runnerSchedulesEngineBackfill(rows, now)
	}
	for _, row := range rows {
		routed := on && s.taskRunnerFor(row.Owner)
		if !routed || row.SyncState != "synced" {
			if !s.runnerProfileReady(row, routed) {
				continue
			}
		}
		if !routed {
			// back to their pod: the install loop binds and installs it there
			if s.Store.MoveSchedule(row, taskRunnerEndpoint, "", "", "", "pending") == nil {
				_ = s.Store.FleetAudit("hub", "schedule.runner.unbind", row.Spec.ID, row.Owner, "", now)
			}
			continue
		}
		if row.SyncState != "synced" {
			row.SyncState = "synced"
			_ = s.Store.ScheduleSynced(row, "synced", "", `{"runner":true}`)
		}
		if !row.Spec.Enabled || row.Spec.Deleted {
			continue
		}
		if slot := runnerScheduleSlot(row.Spec, now); slot != "" {
			_, _ = s.runnerScheduleStart(row, slot, 1, false, now)
		}
	}
	if on {
		s.runnerSchedulesSettle(now)
	}
}

// runnerScheduleSlot is the latest occurrence of spec at or before now within
// taskRunnerScheduleLate that admission would still take, as the node names a
// slot (its epoch); "" when there is none.
func runnerScheduleSlot(spec schedule.Spec, now time.Time) string {
	last := time.Time{}
	t, err := schedule.Preview(spec, now.Add(-taskRunnerScheduleLate))
	for i := 0; err == nil && !t.After(now) && i < 200; i++ {
		last = t
		t, err = schedule.Preview(spec, t)
	}
	if last.IsZero() {
		return ""
	}
	slot := fmt.Sprint(last.Unix())
	if !schedule.DueSlot(spec, slot, now) {
		return ""
	}
	return slot
}

// runnerScheduleStart admits one run of row (slot, attempt) and opens its
// runner task; both are idempotent, so a pass that died between them finishes
// the job on the next. The person's usage budget is held as a node's admit
// holds it: over ⇒ nothing now, asked again next pass.
func (s *Server) runnerScheduleStart(row store.Schedule, slot string, attempt int, manual bool, now time.Time) (store.ScheduleRun, error) {
	if row.Spec.Profile != "" {
		p, _, e := s.runtimeProfileFor(row.Owner, row.Spec.Profile)
		if e == nil {
			_, _, e = s.runtimePlacement(row.Owner, p, row.Spec.Prompt, now)
		}
		if e != nil {
			_ = s.Store.ScheduleSynced(row, "pending", "cloud profile needs attention", "{}")
			return store.ScheduleRun{}, e
		}
	}
	rid := fmt.Sprintf("%s-%s-%d", row.Spec.ID, slot, attempt)
	run, err := s.Store.ScheduleRun(row.Owner, rid)
	if errors.Is(err, sql.ErrNoRows) {
		budget, berr := s.personBudgetState(row.Owner, now)
		if berr != nil {
			return store.ScheduleRun{}, berr
		}
		if budget.Over {
			s.scheduleRefused(row, slot, budget, now) // said once, not kept quiet (tm_trial_paused.go)
			return store.ScheduleRun{}, fault("BUDGET", budget.Message)
		}
		run, err = s.Store.AdmitScheduleWithin(s.scheduleLimitsFor(row.Owner), row.Owner, taskRunnerEndpoint, row.Spec.ID, slot,
			row.Spec.Revision, attempt, manual, now)
		if err == nil {
			_ = s.Store.FleetAudit("hub", "schedule.runner.admit", run.ID, row.Owner, "", now)
		}
	}
	if err != nil {
		return store.ScheduleRun{}, err
	}
	if run.State != "running" || run.Endpoint != taskRunnerEndpoint {
		return run, nil
	}
	return s.runnerScheduleTask(row, run, now)
}

// runnerScheduleTask opens (or finds) run's runner task and names it the run's
// session.
func (s *Server) runnerScheduleTask(row store.Schedule, run store.ScheduleRun, now time.Time) (store.ScheduleRun, error) {
	var snapshot struct {
		Profile string `json:"profile"`
	}
	if e := json.Unmarshal(run.Delivery, &snapshot); (e != nil && row.Spec.Profile != "") || snapshot.Profile != row.Spec.Profile {
		_, _ = s.Store.FinishSchedule(run.Owner, taskRunnerEndpoint, run.ID, "failed", "", "cloud profile changed during admission", "", now)
		return run, fmt.Errorf("cloud profile changed during admission")
	}
	agent := row.Spec.Agent
	if agent == "" && row.Spec.Model == "" && s.runnerEngineFor(row.Owner) == store.RunnerEngineLight {
		agent = "codex" // none named, the light engine on: Codex, so it may run in either cluster
	}
	if agent != "codex" {
		agent = "claude"
	}
	title := run.SessionTitle()
	if title == "" {
		title = runnerTitle(row.Spec.Name)
	}
	prompt := row.Spec.Prompt
	if row.Spec.Repo != "" {
		prompt += "\n\n(Note: this scheduled task runs in a fresh, empty directory; the repository " + row.Spec.Repo + " is not checked out here.)"
	}
	site := row.Spec.Site
	if site == "" || (site == runnerSiteCN && agent != "codex") {
		site = runnerSiteAuto // (Validate refuses cn for Claude; the rule holds here too)
	}
	placed, engine, siteNote, engineNote := s.runnerPlaceTurn(row.Owner, agent, site, scheduleEngine(row.Spec), prompt, now)
	if row.Spec.Profile != "" {
		p, _, e := s.runtimeProfileFor(row.Owner, row.Spec.Profile)
		if e == nil {
			placed, engine, e = s.runtimePlacement(row.Owner, p, prompt, now)
		}
		if e != nil || run.Revision != row.Spec.Revision || p.Agent != agent || p.Model != row.Spec.Model {
			_, _ = s.Store.FinishSchedule(run.Owner, taskRunnerEndpoint, run.ID, "failed", "", "cloud profile changed or unavailable", "", now)
			return run, fmt.Errorf("cloud profile unavailable")
		}
		siteNote, engineNote = "", ""
	}
	// a standing task is shown its own state and the runs before, and ends with
	// the closing block (fleet_schedule_state.go)
	if row.Spec.Profile == "" && (row.Spec.Notify == "change" || s.scheduleArtifactOn(row.Owner)) {
		prompt += taskStatePrompt(s.scheduleState(row.Owner, row.Spec.ID), s.scheduleHistory(row.Owner, row.Spec.ID, run),
			row.Spec.Notify == "change", false, scheduleLoc(row.Spec.Timezone))
	}
	t, created, err := s.Store.CreateRunnerTask(store.RunnerTask{Runtime: row.Spec.Profile, Principal: row.Owner, Agent: agent, Model: row.Spec.Model,
		Title: title, IdemKey: taskRunnerScheduleIdem + run.ID, Prompt: prompt, Site: site, Placed: placed, Engine: engine}, now)
	if err != nil {
		return run, err
	}
	for _, n := range []string{siteNote, engineNote} {
		if created && n != "" {
			_ = s.Store.AddRunnerEvents([]store.RunnerEvent{{TaskID: t.ID, Turn: 1, Role: "system", Kind: "note", Text: n}}, now)
		}
	}
	if run.SessionID != t.Ref() {
		_ = s.Store.SetScheduleRunSession(row.Owner, run.ID, t.Ref())
		run.SessionID = t.Ref()
	}
	if created {
		s.sessionsChanged.fire()
		s.taskRunnerNudge()
	}
	return run, nil
}

// runnerSchedulesSettle finishes every runner-bound run whose task's turn has
// ended — succeeded with its final answer, else failed with why — and queues
// its notices as a node's finish does; a failed attempt below the third is
// tried again at once, as the node's runner retries.
func (s *Server) runnerSchedulesSettle(now time.Time) {
	runs, err := s.Store.ScheduleRunsRunningOn(taskRunnerEndpoint)
	if err != nil {
		log.Printf("task runner: schedule runs: %v", err)
		return
	}
	for _, run := range runs {
		t, err := s.Store.RunnerTaskByIdem(run.Owner, taskRunnerScheduleIdem+run.ID)
		if errors.Is(err, sql.ErrNoRows) {
			if row, rerr := s.Store.Schedule(run.Owner, run.ScheduleID); rerr == nil {
				_, _ = s.runnerScheduleTask(row, run, now)
			}
			continue
		}
		if err != nil || t.State == store.RunnerQueued || t.State == store.RunnerRunning {
			continue
		}
		state, summary, why := "succeeded", redactLogLine(t.Final), ""
		switch {
		case t.State == store.RunnerFailed:
			state, summary, why = "failed", "", redactLogLine(strings.TrimSpace(t.ErrorCode+": "+t.Error))
		case t.State == store.RunnerCancelled || t.ErrorCode == "stopped":
			state, summary, why = "failed", "", "stopped"
		}
		// a turn that ended on its own with nothing to say is a silent run, not a
		// failure: a watch whose condition did not trip, its own words often asking
		// for silence then (fleet_schedule_push.go runSilent) — it is neither tried
		// again nor told to anyone
		// the result keeps its lines (clip flattens them): the task's result page
		// draws its Markdown and the card its first line (fleet_schedule_artifact.go)
		// an on-change task's run ends with its verdict: taken off, kept on the run
		// (and, before the closing block, with a verdict line alone)
		var tr runTrailer
		judged, changed := false, false
		if state == "succeeded" {
			summary, tr, judged, changed = runSaid(summary)
		}
		ended, err := s.Store.FinishSchedule(run.Owner, taskRunnerEndpoint, run.ID, state, clipRunes(summary, 40000), clip(why, 2000), t.Ref(), now)
		if err != nil {
			log.Printf("task runner: finish %s: %v", run.ID, err)
			continue
		}
		if state == "succeeded" {
			s.runSettleState(&ended, tr, judged, changed)
		}
		_ = s.Store.FleetAudit("hub", "schedule.runner.finish", run.ID, run.Owner, state, now)
		s.scheduleNotify(ended)
		if state == "failed" && run.Attempt < 3 && t.Runtime == "" {
			if row, rerr := s.Store.Schedule(run.Owner, run.ScheduleID); rerr == nil && row.Endpoint == taskRunnerEndpoint && !row.Spec.Deleted {
				manual := !scheduleEpochSlot(run.Slot)
				if _, err := s.runnerScheduleStart(row, run.Slot, run.Attempt+1, manual, now); err != nil {
					log.Printf("task runner: retry %s: %v", run.ID, err)
				}
			}
		}
	}
}

// scheduleEpochSlot says whether slot is a timed occurrence (its epoch) rather
// than a run-now's id.
func scheduleEpochSlot(slot string) bool {
	if slot == "" {
		return false
	}
	for _, c := range slot {
		if c < '0' || c > '9' {
			return false
		}
	}
	return true
}

// runnerScheduleRunNow is run-now for a runner-bound schedule: the manual
// record, then the same admit + task a timed occurrence gets.
func (s *Server) runnerScheduleRunNow(row store.Schedule, run string, now time.Time) (map[string]any, error) {
	if err := s.Store.ScheduleManual(row.Owner, row.Spec.ID, run, now); err != nil {
		return nil, err
	}
	r, err := s.runnerScheduleStart(row, run, 1, true, now)
	if err != nil {
		return nil, err
	}
	return map[string]any{"status": "succeeded", "run": r, "session_id": r.SessionID}, nil
}

// runnerSchedulesBound says whether any schedule is bound to the runner (with
// the runner off, the only work left is handing those back).
func (s *Server) runnerSchedulesBound() bool {
	rows, err := s.Store.SchedulesOn(taskRunnerEndpoint)
	return err == nil && len(rows) > 0
}

// runSaid reads a succeeded run's answer: the result as shown (its closing
// block and verdict line taken off), what the block said, and whether and how
// the run judged «changed». A run with nothing left to show is a silent one.
func runSaid(answer string) (shown string, tr runTrailer, judged, changed bool) {
	shown, tr = runTrailerOf(answer)
	said := shown
	shown, changed = pushVerdict(shown)
	judged = shown != said || tr.Changed != nil
	if tr.Changed != nil {
		changed = *tr.Changed
	}
	if runSilent(shown) {
		judged, changed = true, false
		if strings.TrimSpace(shown) == "" {
			shown = silentWords // (a succeeded run keeps words: the store's rule)
		}
	}
	return shown, tr, judged, changed
}
