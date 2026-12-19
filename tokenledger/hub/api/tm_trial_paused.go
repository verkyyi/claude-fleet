package api

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"html"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// A spent trial is said, not kept quiet.
//
// A trial that ran out (its date, its tokens) refuses its person's tasks at
// admission: no run row, no failure, no card — and the task still read as
// on. So the person heard nothing and saw nothing wrong, and the one notice
// there was (tmTrialNotice, on a run refused midway) never reached anyone
// whose trial ended between runs. Here the refusal itself speaks, once:
//
//   - the WeChat notice (tmTrialNotice: once per trial, the same notice the
//     midway refusal writes — one, never two);
//   - the task's result page gets a strip on top, over the last result it
//     holds (written again without it by the first run after they buy);
//   - the task's row says it is paused and why (scheduleView: the console
//     and schedules_list / schedule_get read the same row).
//
// The first two wait on fleet.tm_paused_notice (off by default: turning it on
// writes to everyone whose task is next refused); the row's truth does not.
const (
	TmPausedNoticeKey  = "fleet.tm_paused_notice"
	schedulePausedKind = "schedule_paused"
)

func init() {
	hubSettings[TmPausedNoticeKey] = hubSetting{def: "off",
		help: "a task refused on a spent trial tells its person once (WeChat notice + a strip on the result page): off | on (everyone) | principals comma-separated",
		check: func(_ *Server, v string) (string, string) {
			out, bad := checkScheduleArtifact(nil, v)
			return out, strings.ReplaceAll(bad, ScheduleArtifactKey, TmPausedNoticeKey)
		}}
}

func (s *Server) tmPausedOn(pid string) bool {
	v := strings.TrimSpace(s.setting(TmPausedNoticeKey))
	switch strings.ToLower(v) {
	case "", "off":
		return false
	case "on", "*":
		return true
	}
	for _, p := range strings.Split(v, ",") {
		if strings.TrimSpace(p) == pid {
			return true
		}
	}
	return false
}

// trialPauseMemo keeps what was just said or read, per hub: a refusal is
// asked again every pass, and a list reads the same person once per row.
type trialPauseMemo struct {
	mu      sync.Mutex
	refused map[string]int64 // schedule id + slot → when it was said
	paused  map[string]trialPauseRead
	viewed  map[string]int64 // principal → when the plan page was last counted
}

type trialPauseRead struct {
	at  int64
	why string
}

var trialPauseMemos sync.Map // *Server → *trialPauseMemo

func (s *Server) trialPauseMemo() *trialPauseMemo {
	m, _ := trialPauseMemos.LoadOrStore(s, &trialPauseMemo{refused: map[string]int64{}, paused: map[string]trialPauseRead{}, viewed: map[string]int64{}})
	return m.(*trialPauseMemo)
}

// trialRanOut says whether st is a trial that ran out (its date or its
// ceilings) — not a paid plan's month, not the 5h / week windows.
func trialRanOut(st PersonBudgetState) bool {
	return st.Over && strings.HasPrefix(st.Window, "trial")
}

// trialPauseWords is why pid's tasks are not running now, or "": read at most
// once in ten seconds a person (a list asks per row).
func (s *Server) trialPauseWords(pid string, now time.Time) string {
	if s.Store == nil || pid == "" {
		return ""
	}
	m := s.trialPauseMemo()
	m.mu.Lock()
	got, ok := m.paused[pid]
	m.mu.Unlock()
	if ok && now.Unix()-got.at < 10 && now.Unix() >= got.at {
		return got.why
	}
	why := ""
	if st, err := s.personBudgetState(pid, now); err == nil && trialRanOut(st) {
		why = "试用已用完"
		if s.tmTrialBuyLink() != "" {
			why += "，" + tmTrialBuyWords()
		}
	}
	m.mu.Lock()
	if len(m.paused) > 4096 {
		m.paused = map[string]trialPauseRead{}
	}
	m.paused[pid] = trialPauseRead{at: now.Unix(), why: why}
	m.mu.Unlock()
	return why
}

// schedulePausedView marks an enabled task whose person's trial ran out:
// observed.paused = "trial", observed.paused_reason = the words.
func (s *Server) schedulePausedView(row store.Schedule) store.Schedule {
	if !row.Spec.Enabled || row.Spec.Deleted {
		return row
	}
	why := s.trialPauseWords(row.Owner, time.Now())
	if why == "" {
		return row
	}
	var o map[string]any
	_ = json.Unmarshal(row.Observed, &o)
	if o == nil {
		o = map[string]any{}
	}
	o["paused"], o["paused_reason"] = "trial", why
	row.Observed, _ = json.Marshal(o)
	return row
}

// scheduleRefused is a task's occurrence refused on its person's budget: when
// the budget is a spent trial it is audited (once an occurrence) and, where
// fleet.tm_paused_notice covers the person, said.
func (s *Server) scheduleRefused(row store.Schedule, slot string, st PersonBudgetState, now time.Time) {
	if s.Store == nil || !trialRanOut(st) {
		return
	}
	m, key := s.trialPauseMemo(), row.Spec.ID+"|"+slot
	m.mu.Lock()
	_, said := m.refused[key]
	if !said {
		for k, at := range m.refused {
			if now.Unix()-at > 48*3600 {
				delete(m.refused, k)
			}
		}
		m.refused[key] = now.Unix()
	}
	m.mu.Unlock()
	if said {
		return
	}
	_ = s.Store.HubAudit("hub", "schedule.refused.trial", row.Owner, "ok", row.Spec.ID+" · "+st.Window, now)
	if !s.tmPausedOn(row.Owner) {
		return
	}
	s.tmTrialNotice(row.Owner, now)
	settings, err := s.Store.FleetSettings()
	if err != nil {
		return
	}
	l, ok := memberLimitsOf(settings, row.Owner)
	if !ok {
		return
	}
	sum := sha256.Sum256([]byte(l.String()))
	trial := hex.EncodeToString(sum[:6])
	// once a task a trial: the strip is one page write, not one per refusal
	n := store.Notice{ID: "np-paused-" + row.Spec.ID + "-" + trial, Kind: schedulePausedKind, Owner: row.Owner, Refs: []string{row.Spec.ID, trial}}
	if s.Store.EnqueueNotice(n, now) == nil {
		s.notifyKick()
	}
}

// schedulePausedStrip puts the paused strip on top of a result page: its own
// element with its own style, ahead of everything the page lays out.
func schedulePausedStrip(page, words, link string) string {
	const at = `<body>`
	i := strings.Index(page, at)
	if i < 0 {
		return page
	}
	strip := `<div id="tm-paused" style="flex:none;background:#fff7e6;border-bottom:1px solid #ffd591;color:#874d00;font-size:14px;line-height:1.5;padding:10px 18px;display:flex;gap:10px;align-items:center;justify-content:center;flex-wrap:wrap"><span>` +
		html.EscapeString(words) + `</span>`
	if link != "" {
		strip += `<a href="` + html.EscapeString(link) + `" style="flex:none;background:#fa8c16;color:#fff;border-radius:999px;padding:3px 14px;text-decoration:none;font-weight:600">继续使用</a>`
	}
	strip += `</div>`
	return page[:i+len(at)] + strip + page[i+len(at):]
}

// schedulePausedDelivery writes the strip onto a refused task's result page,
// over the last result it has; a task with no page yet has nothing to mark.
func (s *Server) schedulePausedDelivery(ctx context.Context, n store.Notice, now time.Time) {
	finish := func(state string) { _ = s.Store.FinishNotice(n.ID, state, "livepage", now) }
	if len(n.Refs) != 2 {
		finish(store.NoticeUndelivered)
		return
	}
	key := n.Refs[0]
	row, e := s.Store.Schedule(n.Owner, key)
	st, berr := s.personBudgetState(n.Owner, now)
	page, perr := s.Store.RuntimePage(n.Owner, key)
	op := key + "/paused-" + n.Refs[1] + "/1"
	mine := perr == nil && page.Operation == op
	if e != nil || row.Spec.Deleted || berr != nil || !trialRanOut(st) || !s.scheduleArtifactOn(n.Owner) ||
		perr != nil || (!mine && page.State != "published") {
		finish(store.NoticeUndelivered) // bought since, gone, or never had a page
		return
	}
	var last *store.ScheduleRun
	runs, _ := s.Store.ScheduleRuns(n.Owner, key)
	for i := range runs {
		if runs[i].State == "succeeded" && strings.TrimSpace(runs[i].Summary) != "" {
			last = &runs[i]
			break
		}
	}
	if last == nil {
		finish(store.NoticeUndelivered)
		return
	}
	link := s.tmTrialBuyLink()
	url, state, err := s.scheduleArtifactWrite(ctx, *last, row, op, func(doc string) string {
		return schedulePausedStrip(doc, "任务已暂停：试用已用完", link)
	}, now)
	switch {
	case err == nil && state == "published" && url != "":
		_ = s.Store.HubAudit(notifyActor, "schedule.paused.page", n.Owner, "ok", key, now)
		finish(store.NoticeSent)
	case n.Attempts >= notifyRetries:
		why := "page not confirmed"
		if err != nil {
			why = err.Error()
		}
		_ = s.Store.HubAudit(notifyActor, "notify.undelivered", n.Owner, "ok", "schedule paused strip · "+why, now)
		finish(store.NoticeUndelivered)
	default:
		why := state
		if err != nil {
			why = err.Error()
		}
		s.retryNotice(n, now, "schedule paused strip", []string{why})
	}
}

// tmPlanViewed counts an open of the plan page (at most one a minute a
// person: the page reads again while a payment is awaited) — the step
// between the paused notice and an order, which nothing else records.
func (s *Server) tmPlanViewed(pid string, st TmPlanState, now time.Time) {
	m := s.trialPauseMemo()
	m.mu.Lock()
	last := m.viewed[pid]
	if len(m.viewed) > 4096 {
		m.viewed = map[string]int64{}
	}
	fresh := now.Unix()-last >= 60
	if fresh {
		m.viewed[pid] = now.Unix()
	}
	m.mu.Unlock()
	if !fresh {
		return
	}
	who := "trial"
	switch {
	case st.Customer:
		who = "customer"
	case s.trialPauseWords(pid, now) != "":
		who = "trial_spent"
	}
	_ = s.Store.HubAudit(pid, "tm.plan.view", pid, "ok", who, now)
}

// trialEndingWords is what a trial about to stop its tasks is told ahead of
// it — a day or less left, or four fifths of a ceiling used — or "": said on
// the result the person is reading anyway (its page, its card), never as a
// message of its own. Behind fleet.tm_paused_notice, like the rest.
func (s *Server) trialEndingWords(pid string, now time.Time) string {
	if s.Store == nil || !s.tmPausedOn(pid) || s.tmTrialBuyLink() == "" {
		return ""
	}
	st, err := s.personBudgetState(pid, now)
	if err != nil || st.Over {
		return ""
	}
	if st.TrialUntil != nil {
		if left := st.TrialUntil.Sub(now); left > 0 && left <= 24*time.Hour {
			if left < time.Hour {
				return "试用不到 1 小时后到期，到期后任务暂停"
			}
			return "试用还剩 " + strconv.Itoa(int(left/time.Hour)) + " 小时，到期后任务暂停"
		}
	}
	pct := 0
	if st.TrialTokens > 0 {
		pct = int(st.TrialUsedTokens * 100 / st.TrialTokens)
	}
	if st.TrialUSD > 0 {
		if p := int(st.TrialSpentUSD * 100 / st.TrialUSD); p > pct {
			pct = p
		}
	}
	if pct >= 80 {
		return "试用额度已用 " + strconv.Itoa(pct) + "%，用完后任务暂停"
	}
	return ""
}
