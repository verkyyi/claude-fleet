// Package schedule defines the self-service contract. The node supervisor alone
// evaluates due slots; this package only validates policy and wire data.
package schedule

import (
	"errors"
	"fmt"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"
	_ "time/tzdata"
)

const MaxTasks = 10
const MaxDailySlots = 24
const MaxDailyStarts = 30
const Capability = "schedule_v1"
const AgentCapability = "schedule_agent_v1"

// ModelCapability: the login's runtime starts each run on the spec's model
// (Spec.Model). An older one drops the field, so the hub sends a spec with a
// model only to a link saying this.
const ModelCapability = "schedule_model_v1"

// MCPCapability: the login's runtime starts each run with only the MCP servers
// the spec names (Spec.MCP). An older one refuses the field, so the hub sends a
// spec with a list only to a link saying this.
const MCPCapability = "schedule_mcp_v1"

// MaxMCP is how many servers one schedule may name.
const MaxMCP = 32

// MCPName is an MCP server's name as an agent's configuration spells it; it
// rides a command line comma-separated, so nothing else may be in it.
var MCPName = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$`)

// Models a schedule's run may start on: Claude Code's own aliases. A DeepSeek
// profile is never a schedule's (it needs its region's placement).
var Models = map[string]bool{"opus": true, "sonnet": true, "haiku": true}

type Delivery struct {
	WeChat   bool `json:"wechat"`
	LivePage bool `json:"livepage"`
}
type Spec struct {
	ID       string   `json:"id"`
	Revision int64    `json:"revision"`
	Name     string   `json:"name"`
	Prompt   string   `json:"prompt"`
	Agent    string   `json:"agent,omitempty"`
	Model    string   `json:"model,omitempty"`
	// MCP names the MCP servers each run starts, out of what the login it runs
	// on has configured; the fleet's own two are always there. nil = every
	// server (absent on the wire), an empty list = only the fleet's own.
	MCP      []string `json:"mcp,omitzero"`
	At       string   `json:"at,omitempty"`
	Cron     string   `json:"cron,omitempty"`
	Timezone string   `json:"timezone"`
	Enabled  bool     `json:"enabled"`
	Deleted  bool     `json:"deleted"`
	Delivery Delivery `json:"delivery"`
	Repo     string   `json:"repo,omitempty"`
	Entry    string   `json:"entry,omitempty"`
	// Site is where a run on the hub's task runner goes: "" (auto) · cn
	// (mainland runners, Codex only) · global. A pod runs it where it is.
	Site string `json:"site,omitempty"`
	// Engine is how a run on the task runner runs: light (the agent's SDK
	// in-process — search, fetch, write; no shell) or full (a shell in a
	// sandbox); "" = full. The hub classifies it from the prompt at create and
	// update; EngineSet says the person named it (then a new prompt keeps it).
	Engine    string `json:"engine,omitempty"`
	EngineSet bool   `json:"engine_set,omitempty"`
	Profile   string `json:"profile,omitempty"`
	// Notify is when a run's WeChat card goes: "" every run · change (only
	// when the run says its result changed — the hub's task runner asks the
	// agent; a run that does not say is a change). The result page is
	// written every run either way; no card at all is Delivery.WeChat false.
	Notify string `json:"notify,omitempty"`
}

// RunnerOnly are the Spec's json fields only the hub's task runner reads (where
// a run goes, how it runs). A login's runtime (bin/fleet_schedule.py) refuses a
// spec carrying a field it does not know — the WHOLE schedule — so the hub never
// sends these to it (ForNode): a field one runtime alone uses must not make the
// other refuse the task. Every Spec field is either in the node's FIELDS or here
// (TestSpecFieldsNodeOrRunnerOnly, bin/fleet-schedule-selftest.py).
var RunnerOnly = []string{"site", "engine", "engine_set", "profile", "notify"}

// ForNode is the spec as a login's runtime is sent it: the RunnerOnly fields
// cleared (all omitempty, so absent on the wire). An older runtime needs no
// upgrade for it; the run-now check compares this same form.
func ForNode(s Spec) Spec {
	s.Site, s.Engine, s.EngineSet = "", "", false
	s.Profile, s.Notify = "", ""
	return s
}

var profileRef = regexp.MustCompile(`^[a-z][a-z0-9_-]{0,30}@[1-9][0-9]{0,6}$`)
var ID = regexp.MustCompile(`^schedule-[a-z0-9-]{1,38}$`)
var Entry = regexp.MustCompile(`^[a-z0-9][a-z0-9._-]{0,47}$`)
var Repo = regexp.MustCompile(`^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$`)

func field(s string, lo, hi int) ([]int, error) {
	values := map[int]bool{}
	for _, part := range strings.Split(s, ",") {
		step := 1
		base, raw, has := strings.Cut(part, "/")
		if has {
			n, e := strconv.Atoi(raw)
			if e != nil || n < 1 || n > hi-lo+1 {
				return nil, errors.New("invalid cron step")
			}
			step = n
		}
		a, b := lo, hi
		if base != "*" {
			first, last, ranged := strings.Cut(base, "-")
			n, e := strconv.Atoi(first)
			if e != nil {
				return nil, e
			}
			a = n
			b = n
			if has && step > 1 {
				b = hi
			}
			if ranged {
				n, e = strconv.Atoi(last)
				if e != nil {
					return nil, e
				}
				b = n
			}
		}
		if a < lo || b > hi || a > b {
			return nil, errors.New("cron field outside range")
		}
		for n := a; n <= b; n += step {
			values[n] = true
		}
	}
	out := make([]int, 0, len(values))
	for n := range values {
		out = append(out, n)
	}
	sort.Ints(out)
	return out, nil
}

// Validate returns a conservative per-day slot reservation. Calendar restrictions
// do not buy extra burst capacity; all tasks together reserve at most 24/day.
func Validate(s Spec) (int, error) {
	if s.Agent != "" && s.Agent != "claude" && s.Agent != "codex" {
		return 0, errors.New("agent must be claude or codex (empty uses fleet default)")
	}
	// A cloud profile's model is taken from its revision. The hub validates
	// it against the live per-agent allowlist at save, admission and claim.
	if s.Profile != "" && (!profileRef.MatchString(s.Profile) || s.Repo != "" || s.Entry != "" || s.Agent == "") {
		return 0, errors.New("invalid cloud profile or incompatible node options")
	}
	if s.Profile == "" && s.Model != "" && (!Models[s.Model] || s.Agent == "codex") {
		return 0, errors.New("model must be opus, sonnet or haiku for a claude schedule (empty uses the machine's default)")
	}
	if s.MCP != nil {
		if s.Profile != "" {
			return 0, errors.New("mcp is for a schedule on your own machine (a cloud profile names its own tools)")
		}
		if len(s.MCP) > MaxMCP {
			return 0, fmt.Errorf("mcp names at most %d servers", MaxMCP)
		}
		seen := map[string]bool{}
		for _, n := range s.MCP {
			if !MCPName.MatchString(n) || n == "none" || seen[n] {
				return 0, fmt.Errorf("mcp: %q is not a server name, or is named twice", n)
			}
			seen[n] = true
		}
	}
	switch s.Site {
	case "", "global":
	case "cn":
		if s.Agent != "codex" {
			return 0, errors.New("site cn runs Codex only (Claude never runs in the mainland cluster); use agent codex")
		}
	default:
		return 0, errors.New("site must be auto, cn or global")
	}
	if s.Notify != "" && s.Notify != "change" {
		return 0, errors.New("notify must be every or change")
	}
	switch s.Engine {
	case "", "light", "full":
	default:
		return 0, errors.New("engine must be auto, light or full")
	}
	if !ID.MatchString(s.ID) || s.Revision < 1 {
		return 0, errors.New("invalid id or revision")
	}
	if strings.TrimSpace(s.Name) == "" || len([]rune(s.Name)) > 120 || strings.ContainsAny(s.Name, "\x00\r\n") {
		return 0, errors.New("name must be 1–120 characters")
	}
	if strings.TrimSpace(s.Prompt) == "" || len([]rune(s.Prompt)) > 16000 || strings.ContainsRune(s.Prompt, 0) {
		return 0, errors.New("prompt must be 1–16000 characters")
	}
	if len(s.Cron) > 256 || len(s.Timezone) > 100 || len(s.Repo) > 256 {
		return 0, errors.New("schedule field too long")
	}
	if s.Entry != "" && !Entry.MatchString(s.Entry) {
		return 0, errors.New("invalid existing task name")
	}
	if s.Repo != "" && !Repo.MatchString(s.Repo) {
		return 0, errors.New("invalid repository")
	}
	if s.Timezone == "" {
		return 0, errors.New("timezone is required")
	}
	if _, e := time.LoadLocation(s.Timezone); e != nil {
		return 0, errors.New("unknown timezone")
	}
	if (s.At == "") == (s.Cron == "") {
		return 0, errors.New("provide at or cron, not both")
	}
	expr := s.Cron
	if s.At != "" {
		t, e := time.Parse("15:04", s.At)
		if e != nil {
			return 0, errors.New("at must be HH:MM")
		}
		expr = fmt.Sprintf("%d %d * * *", t.Minute(), t.Hour())
	}
	fields := strings.Fields(expr)
	if len(fields) != 5 {
		return 0, errors.New("cron must have five fields")
	}
	limits := [][2]int{{0, 59}, {0, 23}, {1, 31}, {1, 12}, {0, 7}}
	sets := make([][]int, 5)
	for i, f := range fields {
		v, e := field(f, limits[i][0], limits[i][1])
		if e != nil {
			return 0, e
		}
		sets[i] = v
	}
	times := []int{}
	for _, h := range sets[1] {
		for _, m := range sets[0] {
			times = append(times, h*60+m)
		}
	}
	sort.Ints(times)
	if len(times) == 0 {
		return 0, errors.New("no matching time")
	}
	for i, a := range times {
		b := times[(i+1)%len(times)]
		if i == len(times)-1 {
			b += 1440
		}
		if b-a < 60 {
			return 0, errors.New("minimum interval is one hour")
		}
	}
	return len(times), nil
}

// DueSlot validates a daemon's claimed occurrence for admission. It never
// selects or triggers a future run; only the node's task_slot owns that clock.
func DueSlot(s Spec, slot string, now time.Time) bool {
	epoch, err := strconv.ParseInt(slot, 10, 64)
	if err != nil || epoch > now.Unix() || now.Unix()-epoch > 6*3600 {
		return false
	}
	loc, err := time.LoadLocation(s.Timezone)
	if err != nil {
		return false
	}
	t := time.Unix(epoch, 0).In(loc)
	if t.Second() != 0 {
		return false
	}
	if s.At != "" {
		return t.Format("15:04") == s.At
	}
	f := strings.Fields(s.Cron)
	if len(f) != 5 {
		return false
	}
	limits := [][2]int{{0, 59}, {0, 23}, {1, 31}, {1, 12}, {0, 7}}
	values := []int{t.Minute(), t.Hour(), t.Day(), int(t.Month()), int(t.Weekday())}
	matched := make([]bool, 5)
	for i, expr := range f {
		set, e := field(expr, limits[i][0], limits[i][1])
		if e != nil {
			return false
		}
		for _, v := range set {
			if i == 4 {
				v %= 7
			}
			if v == values[i] {
				matched[i] = true
			}
		}
	}
	day := matched[2] && matched[4]
	if f[2] != "*" && f[4] != "*" {
		day = matched[2] || matched[4]
	}
	return matched[0] && matched[1] && matched[3] && day
}

// Preview is a read-only calendar projection for the edit form. It does not
// persist a due time or participate in dispatch; the node daemon remains the
// only clock. Keep the calendar/DST cases pinned against task_slot fixtures.
func Preview(s Spec, after time.Time) (time.Time, error) {
	if _, e := Validate(s); e != nil {
		return time.Time{}, e
	}
	loc, _ := time.LoadLocation(s.Timezone)
	expr := s.Cron
	if s.At != "" {
		t, _ := time.Parse("15:04", s.At)
		expr = fmt.Sprintf("%d %d * * *", t.Minute(), t.Hour())
	}
	f := strings.Fields(expr)
	limits := [][2]int{{0, 59}, {0, 23}, {1, 31}, {1, 12}, {0, 7}}
	sets := make([][]int, 5)
	for i := range f {
		sets[i], _ = field(f[i], limits[i][0], limits[i][1])
	}
	contains := func(set []int, n int, dow bool) bool {
		for _, v := range set {
			if dow {
				v %= 7
			}
			if v == n {
				return true
			}
		}
		return false
	}
	local := after.In(loc)
	// Noon avoids midnight transitions while enumerating calendar dates.
	start := time.Date(local.Year(), local.Month(), local.Day(), 12, 0, 0, 0, loc)
	for day := 0; day < 400; day++ {
		d := start.AddDate(0, 0, day)
		if !contains(sets[3], int(d.Month()), false) {
			continue
		}
		dm, dw := contains(sets[2], d.Day(), false), contains(sets[4], int(d.Weekday()), true)
		match := dm && dw
		if f[2] != "*" && f[4] != "*" {
			match = dm || dw
		}
		if !match {
			continue
		}
		for _, h := range sets[1] {
			for _, m := range sets[0] {
				t := time.Date(d.Year(), d.Month(), d.Day(), h, m, 0, 0, loc)
				same := func(v time.Time) bool {
					return v.Year() == d.Year() && v.Month() == d.Month() && v.Day() == d.Day() && v.Hour() == h && v.Minute() == m
				}
				if !same(t) {
					continue
				}
				_, oldOffset := t.Add(-24 * time.Hour).Zone()
				_, offset := t.Zone()
				if oldOffset > offset {
					early := t.Add(time.Duration(offset-oldOffset) * time.Second)
					if same(early) {
						t = early
					}
				}
				if t.After(after) {
					return t, nil
				}
			}
		}
	}
	return time.Time{}, errors.New("no occurrence within 400 days")
}
