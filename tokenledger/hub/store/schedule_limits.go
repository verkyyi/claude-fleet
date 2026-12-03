package store

import (
	"bytes"
	"encoding/json"
	"fmt"
	"strings"

	"github.com/verkyyi/claude-fleet/tokenledger/shared/schedule"
)

// ScheduleLimits is one owner's schedule budget, counted across all their logins.
// Concurrent is how many of the owner's runs may be running at once (one by
// default); one schedule never has two runs at once whatever it says. The
// minimum hourly interval is not part of it: that stays the same for everyone.
type ScheduleLimits struct {
	Tasks       int `json:"tasks"`
	DailySlots  int `json:"daily_slots"`
	DailyStarts int `json:"daily_starts"`
	Concurrent  int `json:"concurrent"`
	// RunMinutes is the ceiling one run may reach while it keeps making progress
	// (issue #5800): past the first hour a run goes on only while its transcript
	// grew within IdleMinutes, and never past RunMinutes. Zero = the default.
	RunMinutes  int `json:"run_minutes"`
	IdleMinutes int `json:"idle_minutes"`
}

// MaxRunning is the runs the owner may have running at once: Concurrent, and
// one when a caller built the limits without it.
func (l ScheduleLimits) MaxRunning() int {
	if l.Concurrent < 1 {
		return 1
	}
	return l.Concurrent
}

// The run-length defaults (issue #5800): the first hour is every run's, as before;
// past it a run that is still making progress may go on to four hours, and one
// whose transcript has not grown for twenty minutes ends.
const (
	ScheduleBaseRunMinutes     = 60
	ScheduleDefaultRunMinutes  = 240
	ScheduleDefaultIdleMinutes = 20
)

// RunCeiling is the most minutes one of the owner's runs may take.
func (l ScheduleLimits) RunCeiling() int {
	if l.RunMinutes < 1 {
		return ScheduleDefaultRunMinutes
	}
	return l.RunMinutes
}

// RunIdle is how many minutes without progress end a run past its first hour.
func (l ScheduleLimits) RunIdle() int {
	if l.IdleMinutes < 1 {
		return ScheduleDefaultIdleMinutes
	}
	return l.IdleMinutes
}

// DefaultScheduleLimits is the documented policy every owner gets unless the hub's
// operator raised theirs (CCQUOTA_FLEET_SCHEDULE_LIMITS, task PVG9).
var DefaultScheduleLimits = ScheduleLimits{Tasks: schedule.MaxTasks, DailySlots: schedule.MaxDailySlots, DailyStarts: schedule.MaxDailyStarts, Concurrent: 1}

// The highest an override may go: a typo must not hand anyone an unbounded
// budget. One hourly task is 24 slots a day, so 20 of them is 480. Each
// running run is a working session on the owner's machines and subscription,
// so the concurrency cap is small.
const (
	ScheduleCapTasks       = 100
	ScheduleCapDailySlots  = 480
	ScheduleCapDailyStarts = 500
	ScheduleCapConcurrent  = 8
	ScheduleCapRunMinutes  = 720
	ScheduleCapIdleMinutes = 120
)

// ScheduleOverrides maps an owner principal (gh:<id> · p:<uuid>) to its limits.
type ScheduleOverrides map[string]ScheduleLimits

// For is the limits that apply to owner: its override, else Defaults.
func (o ScheduleOverrides) For(owner string) ScheduleLimits {
	if l, ok := o[owner]; ok && owner != "" {
		return l
	}
	return DefaultScheduleLimits
}

// ParseScheduleOverrides reads {"<owner>":{"tasks":N,"daily_slots":N,"daily_starts":N,"concurrent":N,"run_minutes":N,"idle_minutes":N}}.
// A field left out keeps its default. Empty input is no overrides. Any bad
// entry (unknown field, a non-positive or over-cap number, an empty owner)
// rejects the whole value, so a half-applied config never ships.
func ParseScheduleOverrides(raw string) (ScheduleOverrides, error) {
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return nil, nil
	}
	var in map[string]json.RawMessage
	if e := json.Unmarshal([]byte(raw), &in); e != nil {
		return nil, fmt.Errorf("not a JSON object: %w", e)
	}
	out := ScheduleOverrides{}
	for owner, body := range in {
		key := strings.TrimSpace(owner)
		if key == "" || key != owner {
			return nil, fmt.Errorf("owner %q: must be a principal without spaces", owner)
		}
		var f struct {
			Tasks       *int `json:"tasks"`
			DailySlots  *int `json:"daily_slots"`
			DailyStarts *int `json:"daily_starts"`
			Concurrent  *int `json:"concurrent"`
			RunMinutes  *int `json:"run_minutes"`
			IdleMinutes *int `json:"idle_minutes"`
		}
		dec := json.NewDecoder(bytes.NewReader(body))
		dec.DisallowUnknownFields()
		if e := dec.Decode(&f); e != nil {
			return nil, fmt.Errorf("owner %q: %w", owner, e)
		}
		l := DefaultScheduleLimits
		for _, x := range []struct {
			name string
			v    *int
			cap  int
			dst  *int
		}{{"tasks", f.Tasks, ScheduleCapTasks, &l.Tasks}, {"daily_slots", f.DailySlots, ScheduleCapDailySlots, &l.DailySlots}, {"daily_starts", f.DailyStarts, ScheduleCapDailyStarts, &l.DailyStarts}, {"concurrent", f.Concurrent, ScheduleCapConcurrent, &l.Concurrent},
			{"run_minutes", f.RunMinutes, ScheduleCapRunMinutes, &l.RunMinutes}, {"idle_minutes", f.IdleMinutes, ScheduleCapIdleMinutes, &l.IdleMinutes}} {
			if x.v == nil {
				continue
			}
			if *x.v < 1 || *x.v > x.cap {
				return nil, fmt.Errorf("owner %q: %s must be 1..%d, got %d", owner, x.name, x.cap, *x.v)
			}
			*x.dst = *x.v
		}
		if l.RunMinutes != 0 && l.RunMinutes < ScheduleBaseRunMinutes {
			return nil, fmt.Errorf("owner %q: run_minutes must be at least %d (every run has its first hour), got %d", owner, ScheduleBaseRunMinutes, l.RunMinutes)
		}
		out[owner] = l
	}
	return out, nil
}
