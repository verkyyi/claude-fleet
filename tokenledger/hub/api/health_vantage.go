package api

import (
	"crypto/subtle"
	"encoding/json"
	"net/http"
	"os"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// Vantage probes (status page «从各地访问»): every check above runs inside
// the hub, so it cannot see what a person in Shanghai sees — the GA, the
// cross-border hop, a resolver there. A vantage is a small machine somewhere
// else (bin/fleet-vantage-probe.py) that asks the public entries once a minute
// the way a person there would and reports here:
//
//	POST /v1/health/vantage  Bearer <the vantage's agent key>
//	{"vantage":"cn","results":[{"at":…,"target":"mcp","ok":true,"ms":412,…}]}
//
// A vantage proves itself with an ordinary read-only agent key (tm_…, minted
// for a probe person); CCQUOTA_HEALTH_VANTAGES maps each vantage id to the
// grant id allowed to speak for it — ids only, never a secret. A minute the
// probe could not deliver is resent later with its own time (≤ 2 h back), so
// an outage on the probe's own road is recorded as failures, not as silence.
// Silence is «探测点离线» (the machine slept), never an outage.
const HealthVantagePath = "/v1/health/vantage"

// vantageNames are the vantages the page knows, in its order. Labels only:
// no city finer than this, no address, no machine.
var vantageNames = map[string][2]string{
	"cn": {"国内访问（上海）", "Mainland China (Shanghai)"},
	"us": {"美国访问（加州）", "United States (California)"},
}
var vantageOrder = []string{"cn", "us"}

// vantageTargets are the fixed things a vantage asks, in the page's order.
var vantageTargets = []string{"site", "ready", "signin", "mcp", "claudefleet"}

func vantageTargetKnown(t string) bool {
	for _, x := range vantageTargets {
		if x == t {
			return true
		}
	}
	return false
}

// vantageComponent is the health component a vantage's minutes are kept
// under (fleet_health_probes / _events): incidents come from the same rule.
func vantageComponent(id string) string { return "vantage-" + id }

// healthEventKnown is what an incident may be about on the public page.
func healthEventKnown(k string) bool {
	if healthKnown(k) {
		return true
	}
	_, ok := vantageNames[strings.TrimPrefix(k, "vantage-")]
	return strings.HasPrefix(k, "vantage-") && ok
}

const (
	vantageBackfill   = 2 * time.Hour   // how far back a resent minute is taken
	vantageOffline    = 5 * time.Minute // silence longer than this = 探测点离线
	vantageMinSamples = 20              // fewer ⇒ a dash, as reach_stats
	vantageMaxBody    = 64 << 10
)

// vantageGrants reads CCQUOTA_HEALTH_VANTAGES: {"cn":"<grant id>",…}.
func vantageGrants() map[string]string {
	out := map[string]string{}
	in := map[string]string{}
	if json.Unmarshal([]byte(os.Getenv("CCQUOTA_HEALTH_VANTAGES")), &in) != nil {
		return out
	}
	for k, v := range in {
		if _, ok := vantageNames[k]; ok && v != "" {
			out[k] = v
		}
	}
	return out
}

type vantageResult struct {
	At        int64  `json:"at"` // unix seconds
	Target    string `json:"target"`
	OK        bool   `json:"ok"`
	MS        int64  `json:"ms"`
	DNSMS     int64  `json:"dns_ms"`
	ConnectMS int64  `json:"connect_ms"`
	TLSMS     int64  `json:"tls_ms"`
	TTFBMS    int64  `json:"ttfb_ms"`
}

func (s *Server) handleHealthVantage(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	if r.Method != http.MethodPost {
		w.Header().Set("Allow", "POST")
		httpError(w, http.StatusMethodNotAllowed, "POST only")
		return
	}
	now := time.Now()
	g, err := s.agentGrantFor(bearer(r), now)
	if err != nil {
		httpError(w, http.StatusUnauthorized, "a vantage key is required")
		return
	}
	var in struct {
		Vantage string          `json:"vantage"`
		Results []vantageResult `json:"results"`
	}
	if json.NewDecoder(http.MaxBytesReader(w, r.Body, vantageMaxBody)).Decode(&in) != nil {
		httpError(w, http.StatusBadRequest, "invalid report")
		return
	}
	want := vantageGrants()[in.Vantage]
	if want == "" || subtle.ConstantTimeCompare([]byte(want), []byte(g.ID)) != 1 {
		httpError(w, http.StatusForbidden, "this key does not speak for that vantage")
		return
	}
	_ = s.Store.TouchAgentGrant(g.ID, now)
	// One minute = every target the probe asked in it; the minute's state is
	// failed when any target failed. Unknown targets and minutes out of range
	// are dropped, not refused: an older probe keeps reporting what it can.
	byMinute := map[int64][]store.VantageSample{}
	for _, x := range in.Results {
		at := time.Unix(x.At, 0).Truncate(time.Minute)
		if !vantageTargetKnown(x.Target) || at.Before(now.Add(-vantageBackfill)) || at.After(now.Add(2*time.Minute)) {
			continue
		}
		clamp := func(v int64) int64 {
			if v < 0 {
				return 0
			}
			if v > 120000 {
				return 120000
			}
			return v
		}
		byMinute[at.UnixMilli()] = append(byMinute[at.UnixMilli()], store.VantageSample{Vantage: in.Vantage, Target: x.Target, At: at.UnixMilli(), OK: x.OK,
			MS: clamp(x.MS), DNSMS: clamp(x.DNSMS), ConnectMS: clamp(x.ConnectMS), TLSMS: clamp(x.TLSMS), TTFBMS: clamp(x.TTFBMS)})
	}
	minutes := make([]int64, 0, len(byMinute))
	for m := range byMinute {
		minutes = append(minutes, m)
	}
	sort.Slice(minutes, func(i, j int) bool { return minutes[i] < minutes[j] })
	kept := 0
	for _, m := range minutes {
		xs := byMinute[m]
		if err := s.Store.RecordVantage(xs); err != nil {
			httpError(w, http.StatusServiceUnavailable, "could not record")
			return
		}
		state, worst := "ok", int64(0)
		for _, x := range xs {
			if !x.OK {
				state = "failed"
			}
			if x.MS > worst {
				worst = x.MS
			}
		}
		created, e := s.Store.RecordHealthProbe(store.HealthProbe{Component: vantageComponent(in.Vantage), At: m, State: state, MS: worst}, 3)
		if e == nil && created {
			s.notify("Service health: the " + in.Vantage + " vantage failed 3 consecutive minutes. /status")
		}
		kept += len(xs)
	}
	writeJSON(w, http.StatusOK, map[string]int{"kept": kept})
}

// --- the public half ---------------------------------------------------------

type vantageStat struct {
	SuccessRate *float64 `json:"success_rate"`
	P50MS       *int64   `json:"p50_ms"`
	P95MS       *int64   `json:"p95_ms"`
}
type vantageTargetView struct {
	Target string      `json:"target"`
	D24    vantageStat `json:"d24"`
	D7     vantageStat `json:"d7"`
}
type publicVantage struct {
	ID      string              `json:"id"`
	NameZH  string              `json:"name_zh"`
	NameEN  string              `json:"name_en"`
	State   string              `json:"state"` // ok · failed · offline
	At      int64               `json:"at"`    // the last minute heard, unix ms
	Targets []vantageTargetView `json:"targets"`
}

// vantageCache keeps the 7-day aggregate for a few minutes: it reads every
// minute of every target, which the 30-second status snapshot should not.
type vantageCache struct {
	mu    sync.Mutex
	until time.Time
	out   []publicVantage
}

const vantageCacheTTL = 2 * time.Minute

func vantageStatOf(xs []store.VantageSample) vantageStat {
	var st vantageStat
	if len(xs) < vantageMinSamples {
		return st
	}
	ok := []int64{}
	for _, x := range xs {
		if x.OK {
			ok = append(ok, x.MS)
		}
	}
	rate := float64(len(ok)) / float64(len(xs))
	st.SuccessRate = &rate
	if len(ok) >= vantageMinSamples {
		sort.Slice(ok, func(i, j int) bool { return ok[i] < ok[j] })
		p := func(q float64) *int64 {
			i := int(q*float64(len(ok))+0.5) - 1
			if i < 0 {
				i = 0
			}
			if i >= len(ok) {
				i = len(ok) - 1
			}
			v := ok[i]
			return &v
		}
		st.P50MS, st.P95MS = p(0.50), p(0.95)
	}
	return st
}

// vantagesOf builds the page's vantages from samples (oldest first). Only
// vantages configured here, or heard in the window, are shown.
func vantagesOf(xs []store.VantageSample, configured map[string]string, now time.Time) []publicVantage {
	type key struct{ v, t string }
	d7 := map[key][]store.VantageSample{}
	d24 := map[key][]store.VantageSample{}
	last := map[string]int64{}
	lastState := map[string]map[int64]bool{} // vantage → minute → all ok
	dayAgo := now.Add(-24 * time.Hour).UnixMilli()
	for _, x := range xs {
		k := key{x.Vantage, x.Target}
		d7[k] = append(d7[k], x)
		if x.At >= dayAgo {
			d24[k] = append(d24[k], x)
		}
		if x.At > last[x.Vantage] {
			last[x.Vantage] = x.At
		}
		if lastState[x.Vantage] == nil {
			lastState[x.Vantage] = map[int64]bool{}
		}
		if prev, seen := lastState[x.Vantage][x.At]; !seen || prev {
			lastState[x.Vantage][x.At] = x.OK
		}
	}
	out := []publicVantage{}
	for _, id := range vantageOrder {
		_, conf := configured[id]
		if !conf && last[id] == 0 {
			continue
		}
		names := vantageNames[id]
		v := publicVantage{ID: id, NameZH: names[0], NameEN: names[1], At: last[id], State: "offline"}
		if last[id] > 0 && now.UnixMilli()-last[id] <= vantageOffline.Milliseconds() {
			v.State = "ok"
			if !lastState[id][last[id]] {
				v.State = "failed"
			}
		}
		for _, t := range vantageTargets {
			k := key{id, t}
			if len(d7[k]) == 0 {
				continue
			}
			v.Targets = append(v.Targets, vantageTargetView{Target: t, D24: vantageStatOf(d24[k]), D7: vantageStatOf(d7[k])})
		}
		out = append(out, v)
	}
	return out
}

func (s *Server) publicVantages(now time.Time) ([]publicVantage, error) {
	c := &s.vantages
	c.mu.Lock()
	defer c.mu.Unlock()
	if now.Before(c.until) && c.out != nil {
		return c.out, nil // the state is re-read per snapshot: vantageStates
	}
	xs, err := s.Store.VantageSamples(now.Add(-7 * 24 * time.Hour))
	if err != nil {
		return nil, err
	}
	c.out = vantagesOf(xs, vantageGrants(), now)
	c.until = now.Add(vantageCacheTTL)
	return c.out, nil
}

// vantageStates re-reads each vantage's state from the minute rows the
// ingest writes (fleet_health_probes, last 15 minutes), so the cached
// aggregate never shows a stale ok / failed / offline.
func vantageStates(vs []publicVantage, probes []store.HealthProbe, now time.Time) []publicVantage {
	out := make([]publicVantage, len(vs))
	copy(out, vs)
	for i := range out {
		out[i].State = "offline"
		for _, p := range probes { // newest first
			if p.Component != vantageComponent(out[i].ID) {
				continue
			}
			if p.At > out[i].At {
				out[i].At = p.At
			}
			if now.UnixMilli()-p.At <= vantageOffline.Milliseconds() {
				out[i].State = p.State
			}
			break
		}
	}
	return out
}

// --- the scheduled-task road, end to end --------------------------------------

// scheduleHealthProbe is the «定时任务» component: the road a scheduled task
// takes after it runs — the run ends, its result is handed on, the WeChat
// notice goes out. Failed when anything has waited past its grace in the last
// day; it judges real runs (no probe schedule spends a machine or tokens).
func (s *Server) scheduleHealthProbe(now time.Time) (string, error) {
	h, err := s.Store.ScheduleRoadHealth(now.Add(-24*time.Hour), now, 15*time.Minute, 3*time.Hour)
	if err != nil {
		return "failed", err
	}
	if h.Stuck > 0 {
		return "failed", nil
	}
	return "ok", nil
}

type publicSchedules struct {
	SuccessRate *float64 `json:"success_rate"`
	NoticeRate  *float64 `json:"notice_rate"`
}

func scheduleStatOf(h store.ScheduleDeliveryHealth) publicSchedules {
	var out publicSchedules
	if h.Runs >= vantageMinSamples {
		r := float64(h.Succeeded) / float64(h.Runs)
		out.SuccessRate = &r
	}
	if h.Notices >= vantageMinSamples {
		r := float64(h.NoticesSent) / float64(h.Notices)
		out.NoticeRate = &r
	}
	return out
}
